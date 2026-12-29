// SPDX-License-Identifier: GPL-3.0-or-later
//! Game mode's screen source: owns the `kwe-capture-worker` child, a small
//! helper that asks KWin for a downscaled PipeWire feed of the whole
//! workspace and publishes it as a frame file (frame protocol v1). While it
//! runs, the supervisor hands its file to the LED worker in place of the
//! paused renderer's, so the lights follow the fullscreen application with
//! the same canvas layout.
//!
//! Driven synchronously from the supervisor tick, like the detectors in
//! `occlusion.rs`, and bounded the same way: at most `MAX_RESTARTS`
//! restarts within `RESTART_WINDOW`, then unavailable until it is wanted
//! afresh; SIGTERM with a grace period, then SIGKILL of the child's process
//! group. While it is not running there is no capture frame and the lights
//! do what a covered desktop always did — never a frozen picture.

use std::{
    collections::VecDeque,
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result};
use serde::Serialize;

const MAX_RESTARTS: usize = 3;
const RESTART_WINDOW: Duration = Duration::from_secs(600);
const RESTART_DELAY: Duration = Duration::from_millis(500);
const STOP_GRACE: Duration = Duration::from_secs(1);
/// The capture is a little wider than the LED worker's 64-cell grid needs;
/// the compositor does the scaling.
const CAPTURE_WIDTH: u32 = 256;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ScreenCaptureStatus {
    /// Game mode wants the screen right now (setting on, desktop covered).
    pub wanted: bool,
    pub pid: Option<u32>,
    pub restarts: u64,
    /// Present once the restart budget is exhausted or no worker binary is
    /// available; cleared the next time the capture is wanted afresh.
    pub disabled_reason: Option<String>,
}

pub struct ScreenCapture {
    worker_path: Option<PathBuf>,
    runtime_dir: PathBuf,
    wanted: bool,
    rate_hz: u8,
    child: Option<Child>,
    /// The running child's frame file.
    frame: Option<PathBuf>,
    serial: u64,
    restart_history: VecDeque<Instant>,
    restarts: u64,
    next_spawn_at: Option<Instant>,
    disabled_reason: Option<String>,
}

impl ScreenCapture {
    /// `worker_path == None`: no helper is available (tests,
    /// `--no-capture-worker`); game mode then changes nothing.
    pub fn new(worker_path: Option<PathBuf>, runtime_dir: PathBuf) -> Self {
        Self {
            worker_path,
            runtime_dir,
            wanted: false,
            rate_hz: 20,
            child: None,
            frame: None,
            serial: 0,
            restart_history: VecDeque::new(),
            restarts: 0,
            next_spawn_at: None,
            disabled_reason: None,
        }
    }

    pub fn status(&self) -> ScreenCaptureStatus {
        ScreenCaptureStatus {
            wanted: self.wanted,
            pid: self.child.as_ref().map(Child::id),
            restarts: self.restarts,
            disabled_reason: self.disabled_reason.clone(),
        }
    }

    /// The frame file of the running helper. It may not exist for the first
    /// moments after a spawn; the LED worker holds its colours meanwhile.
    pub fn frame(&self) -> Option<&Path> {
        self.child.as_ref()?;
        self.frame.as_deref()
    }

    /// Level-triggered. Wanting it afresh resets the restart budget; not
    /// wanting it stops the helper and removes its file. `rate_hz` is the
    /// LED update rate: capturing faster than the lights update is waste.
    pub fn set_wanted(&mut self, wanted: bool, rate_hz: u8) {
        self.rate_hz = rate_hz.clamp(1, 30);
        if self.wanted == wanted {
            return;
        }
        self.wanted = wanted;
        if wanted {
            self.restart_history.clear();
            self.disabled_reason = None;
            self.next_spawn_at = Some(Instant::now());
        } else {
            self.next_spawn_at = None;
            self.stop_child();
        }
    }

    /// One supervisor tick: reap an exited child (scheduling a bounded
    /// restart) and spawn when due.
    pub fn tick(&mut self) {
        if let Some(child) = self.child.as_mut() {
            let gone = match child.try_wait() {
                Ok(Some(status)) => {
                    eprintln!("event=capture.worker.exited status={status}");
                    true
                }
                Ok(None) => false,
                Err(error) => {
                    eprintln!("event=capture.worker.wait_error detail={error}");
                    true
                }
            };
            if gone {
                self.child = None;
                self.remove_frame();
                self.schedule_restart();
            }
        }
        if self.wanted
            && self.child.is_none()
            && self.disabled_reason.is_none()
            && self.next_spawn_at.is_some_and(|at| Instant::now() >= at)
        {
            self.next_spawn_at = None;
            if let Err(error) = self.spawn() {
                eprintln!("event=capture.worker.spawn_failed detail={error:#}");
                self.schedule_restart();
            }
        }
    }

    pub fn shutdown(&mut self) {
        self.wanted = false;
        self.next_spawn_at = None;
        self.stop_child();
    }

    fn schedule_restart(&mut self) {
        if !self.wanted {
            return;
        }
        let now = Instant::now();
        let cutoff = now.checked_sub(RESTART_WINDOW).unwrap_or(now);
        while self
            .restart_history
            .front()
            .is_some_and(|front| *front < cutoff)
        {
            self.restart_history.pop_front();
        }
        if self.restart_history.len() >= MAX_RESTARTS {
            let reason = format!(
                "restart budget exhausted ({MAX_RESTARTS} within {}s)",
                RESTART_WINDOW.as_secs()
            );
            eprintln!("event=capture.worker.disabled detail={reason}");
            self.disabled_reason = Some(reason);
            self.next_spawn_at = None;
            return;
        }
        self.restart_history.push_back(now);
        self.restarts = self.restarts.saturating_add(1);
        self.next_spawn_at = Some(now + RESTART_DELAY);
    }

    fn spawn(&mut self) -> Result<()> {
        let Some(worker_path) = self.worker_path.clone() else {
            self.disabled_reason = Some("no capture worker binary configured".to_owned());
            eprintln!("event=capture.worker.disabled detail=no worker binary configured");
            return Ok(());
        };
        if !worker_path.is_file() {
            self.disabled_reason = Some("capture worker is not installed".to_owned());
            eprintln!(
                "event=capture.worker.disabled detail=not installed path={}",
                worker_path.display()
            );
            return Ok(());
        }
        self.serial = self.serial.wrapping_add(1);
        let frame = self.runtime_dir.join(format!(
            "capture-{}-{}.bin",
            std::process::id(),
            self.serial
        ));
        // The helper creates its file exclusively; a leftover of the same
        // name can only be ours.
        let _ = std::fs::remove_file(&frame);
        let mut command = Command::new(&worker_path);
        command
            .arg("--output")
            .arg(&frame)
            .arg("--width")
            .arg(CAPTURE_WIDTH.to_string())
            .arg("--rate-hz")
            .arg(self.rate_hz.to_string())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::inherit());
        let expected_parent = i32::try_from(std::process::id()).context("daemon pid overflow")?;
        // SAFETY: runs in the child between fork and exec; only
        // async-signal-safe libc calls, no allocation (same posture as the
        // detector helpers). Own process group + parent-death SIGTERM so a
        // crashed daemon never leaves a screen capture running.
        unsafe {
            command.pre_exec(move || {
                if libc::setpgid(0, 0) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM, 0, 0, 0) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::getppid() != expected_parent {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::Interrupted,
                        "daemon exited before capture worker exec",
                    ));
                }
                if libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let child = command
            .spawn()
            .with_context(|| format!("launch {}", worker_path.display()))?;
        eprintln!("event=capture.worker.spawned pid={}", child.id());
        self.child = Some(child);
        self.frame = Some(frame);
        Ok(())
    }

    fn remove_frame(&mut self) {
        if let Some(frame) = self.frame.take() {
            let _ = std::fs::remove_file(frame);
        }
    }

    fn stop_child(&mut self) {
        let Some(mut child) = self.child.take() else {
            self.remove_frame();
            return;
        };
        let pid = child.id();
        if child.try_wait().ok().flatten().is_none() {
            signal_process_group(pid, libc::SIGTERM);
            let deadline = Instant::now() + STOP_GRACE;
            let mut exited = false;
            while Instant::now() < deadline {
                if child.try_wait().ok().flatten().is_some() {
                    exited = true;
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            if !exited {
                signal_process_group(pid, libc::SIGKILL);
                let _ = child.kill();
                let _ = child.wait();
                eprintln!("event=capture.worker.forced_kill pid={pid}");
            }
        }
        eprintln!("event=capture.worker.stopped pid={pid}");
        self.remove_frame();
    }
}

impl Drop for ScreenCapture {
    fn drop(&mut self) {
        self.stop_child();
    }
}

fn signal_process_group(pid: u32, signal: libc::c_int) {
    let Ok(pid) = libc::pid_t::try_from(pid) else {
        return;
    };
    // SAFETY: plain kill(2) on the process group the child created for
    // itself in `pre_exec`.
    unsafe {
        libc::kill(-pid, signal);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt};

    fn temporary_directory(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "kwe-capture-{label}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn fake_worker(root: &Path, body: &str) -> PathBuf {
        let path = root.join("fake-capture-worker");
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    fn settle(capture: &mut ScreenCapture, until: impl Fn(&ScreenCapture) -> bool) -> bool {
        for _ in 0..400 {
            capture.tick();
            if until(capture) {
                return true;
            }
            thread::sleep(Duration::from_millis(10));
        }
        false
    }

    #[test]
    fn unwanted_never_spawns_and_wanted_runs_with_a_frame_path() {
        let root = temporary_directory("wanted");
        // `$2` is the `--output` path.
        let worker = fake_worker(&root, "touch \"$2\"; exec sleep 30");
        let mut capture = ScreenCapture::new(Some(worker), root.clone());
        capture.tick();
        assert!(capture.frame().is_none());
        assert!(capture.status().pid.is_none());

        capture.set_wanted(true, 20);
        assert!(settle(&mut capture, |c| c
            .frame()
            .is_some_and(Path::exists)));
        let frame = capture.frame().unwrap().to_path_buf();
        assert!(frame.starts_with(&root));

        capture.set_wanted(false, 20);
        assert!(capture.frame().is_none());
        assert!(capture.status().pid.is_none());
        assert!(!frame.exists(), "the frame file is removed with the helper");
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn crash_loop_exhausts_the_budget_until_wanted_afresh() {
        let root = temporary_directory("crash");
        let worker = fake_worker(&root, "exit 4");
        let mut capture = ScreenCapture::new(Some(worker), root.clone());
        capture.set_wanted(true, 20);
        assert!(settle(&mut capture, |c| c
            .status()
            .disabled_reason
            .is_some()));
        assert_eq!(capture.status().restarts, MAX_RESTARTS as u64);
        assert!(capture.frame().is_none());

        capture.set_wanted(false, 20);
        capture.set_wanted(true, 20);
        assert!(capture.status().disabled_reason.is_none(), "fresh budget");
        capture.shutdown();
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn missing_binary_disables_without_crashing() {
        let root = temporary_directory("missing");
        let mut capture = ScreenCapture::new(Some(root.join("nope")), root.clone());
        capture.set_wanted(true, 20);
        capture.tick();
        assert!(capture.status().disabled_reason.is_some());
        assert!(capture.frame().is_none());
        let mut none = ScreenCapture::new(None, root.clone());
        none.set_wanted(true, 20);
        none.tick();
        assert!(none.status().disabled_reason.is_some());
        fs::remove_dir_all(root).unwrap();
    }
}
