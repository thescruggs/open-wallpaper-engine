// SPDX-License-Identifier: GPL-3.0-or-later
use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    os::unix::process::CommandExt,
    path::PathBuf,
    time::Duration,
};

mod bake;

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use kwe_core::{
    ScanLimits, default_steam_roots, default_wallpaper_engine_assets_dir, preflight_scene,
    preflight_video, preflight_web, probe_mpris, probe_pipewire, sandbox_root, scan_installed,
    web_renderer_command,
};

#[derive(Debug, Parser)]
#[command(name = "kwe", version, about = "Safe KDE Wallpaper Engine alpha tools")]
struct Arguments {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Discover Steam libraries and index installed Wallpaper Engine projects.
    Scan {
        /// Override Steam root discovery. May be specified more than once.
        #[arg(long = "steam-root")]
        steam_roots: Vec<PathBuf>,
        /// Write the catalog atomically to this path instead of stdout.
        #[arg(long)]
        output: Option<PathBuf>,
        #[arg(long)]
        compact: bool,
    },
    /// Print a concise, payload-free environment and library report.
    Diagnose {
        #[arg(long = "steam-root")]
        steam_roots: Vec<PathBuf>,
    },
    /// Statically validate a scene, video, or web entry without launching a
    /// renderer.
    Preflight {
        /// Scene entry to validate.
        #[arg(long)]
        path: Option<PathBuf>,
        /// Video file to validate.
        #[arg(long)]
        video: Option<PathBuf>,
        /// Web wallpaper directory to validate.
        #[arg(long)]
        web: Option<PathBuf>,
        /// Wallpaper Engine assets root (S1), used to resolve a scene
        /// model layer's material texture. Defaults to the first existing
        /// `<steam root>/steamapps/common/wallpaper_engine/assets` over
        /// the discovered Steam roots when omitted.
        #[arg(long = "assets-dir")]
        assets_dir: Option<PathBuf>,
    },
    /// Statically validate a web wallpaper directory without launching a browser.
    WebPreflight {
        #[arg(long)]
        path: PathBuf,
        #[arg(long = "permission")]
        permissions: Vec<String>,
    },
    /// Probe PipeWire availability without opening an audio stream.
    AudioStatus,
    /// Print the sandboxed Chromium command for a web wallpaper. This is
    /// the M2b web-renderer bwrap command (ro-binds for /usr /etc /lib
    /// /lib64 /bin /sbin, content at /wallpaper, tmpfs profile, unshared
    /// network unless --allow-network, chromium
    /// --headless=new --remote-debugging-pipe), NOT the M2a chromium
    /// command — a renderer spawned from the M2a form would lack the
    /// system ro-binds and fail to exec inside the empty root.
    WebSandbox {
        #[arg(long)]
        path: PathBuf,
        #[arg(long)]
        allow_network: bool,
        /// Frame width in pixels (matches the worker's --width default).
        #[arg(long, default_value_t = 960, value_parser = clap::value_parser!(u32).range(1..=8192))]
        width: u32,
        /// Frame height in pixels (matches the worker's --height default).
        #[arg(long, default_value_t = 540, value_parser = clap::value_parser!(u32).range(1..=8192))]
        height: u32,
    },
    /// Probe the user MPRIS bus without controlling a player.
    MediaStatus,
    /// Switch the LED white light hold: the devices selected in Settings ->
    /// LED sync are held at steady white, or rejoin LED sync. Meant for a
    /// global shortcut.
    LedWhite {
        #[arg(value_enum, default_value_t = WhiteAction::Toggle)]
        action: WhiteAction,
        /// Daemon socket; defaults to $XDG_RUNTIME_DIR/kwe/daemon-v1.sock.
        #[arg(long)]
        socket: Option<PathBuf>,
    },
    /// Call a bounded daemon API method (alpha diagnostics and smoke tests).
    DaemonCall {
        #[arg(long)]
        socket: PathBuf,
        #[arg(long)]
        method: String,
        /// JSON object supplied as the method params.
        #[arg(long, default_value = "{}")]
        params: String,
    },
    /// List F4 rendering-issue reports recorded by the manager
    /// (~/.local/share/kwe/reports/*/report.md), newest first, with the
    /// note's first line — a quick index for the next debugging session.
    Reports,
    /// Call the daemon's `scene.inspect` RPC (SR-0b) for one scene entry and
    /// pretty-print the draft `scene-feature-inventory-v0` record.
    SceneInspect {
        #[arg(long)]
        socket: PathBuf,
        /// Scene entry to inspect: a `scene.pkg` file, or a directory
        /// containing `scene.json`. Must be absolute — the daemon rejects a
        /// relative or empty path itself.
        #[arg(long)]
        path: PathBuf,
    },
    /// Record a bounded loop of a scene or web wallpaper to an H.264 file
    /// through the daemon's own out-of-process renderer (SDDM login pool;
    /// see sddm/README.md). Exits nonzero when the renderer refuses the
    /// content or produces no frame in time.
    BakeClip {
        #[arg(long, value_enum)]
        kind: bake::BakeKind,
        /// Scene entry (`scene.pkg` / directory with `scene.json`) or web
        /// wallpaper directory.
        #[arg(long)]
        content: PathBuf,
        /// Destination `.mp4`, replaced atomically on success.
        #[arg(long)]
        output: PathBuf,
        #[arg(long, default_value_t = 1920, value_parser = clap::value_parser!(u32).range(16..=8192))]
        width: u32,
        #[arg(long, default_value_t = 1080, value_parser = clap::value_parser!(u32).range(16..=8192))]
        height: u32,
        #[arg(long, default_value_t = 30, value_parser = clap::value_parser!(u32).range(1..=60))]
        fps: u32,
        /// Recorded length after warm-up.
        #[arg(long, default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=120))]
        seconds: u32,
        /// Seconds of rendering discarded after the first frame.
        #[arg(long, default_value_t = 3, value_parser = clap::value_parser!(u32).range(0..=30))]
        warmup: u32,
        #[arg(long, default_value_t = 90, value_parser = clap::value_parser!(u32).range(5..=300))]
        first_frame_timeout: u32,
        /// Renderer binary; defaults to the one beside this `kwe`.
        #[arg(long)]
        renderer: Option<PathBuf>,
        #[arg(long = "assets-dir")]
        assets_dir: Option<PathBuf>,
        /// Pass the renderer's stderr through.
        #[arg(long)]
        verbose: bool,
    },
}

#[derive(Debug, Clone, Copy, clap::ValueEnum)]
enum WhiteAction {
    On,
    Off,
    Toggle,
}

fn main() -> Result<()> {
    let arguments = Arguments::parse();
    match arguments.command {
        Command::Scan {
            steam_roots,
            output,
            compact,
        } => {
            let roots = roots_or_default(steam_roots);
            let catalog = scan_installed(&roots, &ScanLimits::default());
            let json = if compact {
                serde_json::to_vec(&catalog)?
            } else {
                serde_json::to_vec_pretty(&catalog)?
            };
            if let Some(path) = output {
                atomic_write(&path, &json)?;
                eprintln!(
                    "indexed {} projects into {}",
                    catalog.stats.total,
                    path.display()
                );
            } else {
                println!("{}", String::from_utf8(json)?);
            }
        }
        Command::Diagnose { steam_roots } => {
            let roots = roots_or_default(steam_roots);
            let catalog = scan_installed(&roots, &ScanLimits::default());
            println!("KDE Wallpaper Engine alpha diagnostic");
            println!("catalog schema: {}", catalog.schema_version);
            println!("Steam roots checked: {}", roots.len());
            println!("Steam libraries found: {}", catalog.libraries.len());
            for library in &catalog.libraries {
                println!(
                    "- {} (app={}, workshop={})",
                    library.path.display(),
                    library.wallpaper_engine_installed,
                    library.workshop_available
                );
            }
            println!(
                "projects: {} (scene {}, video {}, web {}, unknown {}, invalid {}; subscribed {}, awaiting download {})",
                catalog.stats.total,
                catalog.stats.scene,
                catalog.stats.video,
                catalog.stats.web,
                catalog.stats.unknown,
                catalog.stats.invalid,
                catalog.stats.subscribed,
                catalog.stats.missing
            );
            println!("global diagnostics: {}", catalog.diagnostics.len());
            // Video backend lane (M1e): invoke the video renderer's bounded
            // --probe, mirroring the kwe-vulkan lane below. The probe only
            // queries the loaded libmpv's client API version — no device,
            // no media — so it works on any session.
            match probe_video_backend() {
                VideoProbeOutcome::Report(report) => print!("video backend: {report}"),
                VideoProbeOutcome::Missing => println!(
                    "video backend: kwe-video-renderer not found beside this binary; \
                     run it with --probe manually"
                ),
                VideoProbeOutcome::Failed { exit, reason } => println!(
                    "video backend: kwe-video-renderer --probe failed ({reason}, exit {})",
                    exit.map_or_else(|| "unknown".to_string(), |code| code.to_string())
                ),
                VideoProbeOutcome::Hung => println!(
                    "video backend: kwe-video-renderer --probe did not finish within 10 s; \
                     killed"
                ),
            }
            // Web backend lane (M2e): the web probe boots the real sandboxed
            // browser (bwrap + headless chromium) over a throwaway content
            // root and answers Browser.getVersion over the CDP pipe — a
            // missing sandbox runtime or a browser that cannot boot reports
            // as a failed probe instead of a blanket "not found".
            // B4: the daemon's unit caps the cgroup task count (TasksMax),
            // and chromium 151.173 needs more than the 96 the alpha shipped
            // — a probe run from the shell passes while the same browser
            // under the unit dies at bootstrap. When the unit is known, the
            // probe runs inside a transient unit with the SAME TasksMax so
            // this diagnostic fails exactly when the daemon's launch would.
            let confinement = unit_tasks_max();
            let lane = match confinement {
                Some(limit) => format!("web backend (under kwe-daemon TasksMax={limit})"),
                None => "web backend".to_string(),
            };
            match probe_web_backend(confinement) {
                WebProbeOutcome::Report(report) => print!("{lane}: {report}"),
                WebProbeOutcome::Missing => println!(
                    "{lane}: kwe-web-renderer not found beside this binary; \
                     run it with --probe manually"
                ),
                WebProbeOutcome::Failed { exit, reason } => println!(
                    "{lane}: kwe-web-renderer --probe failed ({reason}, exit {}); if the \
                     shell probe passes but this fails, the unit's TasksMax is too low \
                     (docs/bugs/APPLY_REJECTED_QUARANTINED.md)",
                    exit.map_or_else(|| "unknown".to_string(), |code| code.to_string())
                ),
                WebProbeOutcome::Hung => println!(
                    "{lane}: kwe-web-renderer --probe did not finish within 15 s; \
                     killed"
                ),
            }
            // OpenRGB L3: LED sync lane. The worker's --probe is read-only
            // (connect, negotiate, enumerate; no device packets) and exits 3
            // when no SDK server answers on loopback, which is a normal
            // state for an optional integration.
            println!(
                "{}",
                led_lane(run_renderer_probe("kwe-led-worker", Duration::from_secs(5)))
            );
            println!("Run `kwe-vulkan --json` for renderer capability details.");
        }
        Command::Preflight {
            path,
            video,
            web,
            assets_dir,
        } => {
            let (json, safe) = match (path, video, web) {
                (Some(path), None, None) => {
                    // S1 review #6: an explicit --assets-dir that does not
                    // exist/is not a directory previously no-oped silently.
                    let assets_dir = match assets_dir {
                        Some(explicit) if explicit.is_dir() => Some(explicit),
                        Some(explicit) => {
                            eprintln!(
                                "warning: --assets-dir {} is not a directory; model layers will not resolve against it",
                                explicit.display()
                            );
                            None
                        }
                        None => default_wallpaper_engine_assets_dir(&default_steam_roots()),
                    };
                    let report = preflight_scene(&path, assets_dir.as_deref());
                    (serde_json::to_string_pretty(&report)?, report.safe)
                }
                (None, Some(path), None) => {
                    let report = preflight_video(&path);
                    (serde_json::to_string_pretty(&report)?, report.safe)
                }
                (None, None, Some(path)) => {
                    let report = preflight_web(&path, &[]);
                    (serde_json::to_string_pretty(&report)?, report.safe)
                }
                _ => anyhow::bail!("preflight requires exactly one of --path, --video, or --web"),
            };
            println!("{json}");
            if !safe {
                std::process::exit(2);
            }
        }
        Command::WebPreflight { path, permissions } => {
            let report = preflight_web(&path, &permissions);
            println!("{}", serde_json::to_string_pretty(&report)?);
            if !report.safe {
                std::process::exit(2);
            }
        }
        Command::AudioStatus => println!("{}", serde_json::to_string_pretty(&probe_pipewire())?),
        Command::MediaStatus => println!("{}", serde_json::to_string_pretty(&probe_mpris())?),
        Command::WebSandbox {
            path,
            allow_network,
            width,
            height,
        } => {
            let root = sandbox_root(&path).context("path must contain a regular index.html")?;
            let command = web_renderer_command(&root, allow_network, width, height);
            println!(
                "{} {}",
                command.program,
                command
                    .arguments
                    .iter()
                    .map(|arg| shell_quote(arg))
                    .collect::<Vec<_>>()
                    .join(" ")
            );
        }
        Command::LedWhite { action, socket } => {
            match default_socket_path(socket).and_then(|socket| led_white(&socket, action)) {
                Ok(text) => println!("{text}"),
                Err(error) => {
                    eprintln!("white light: {error:#}");
                    std::process::exit(1);
                }
            }
        }
        Command::DaemonCall {
            socket,
            method,
            params,
        } => {
            let params: serde_json::Value =
                serde_json::from_str(&params).context("--params must be valid JSON")?;
            if !params.is_object() {
                anyhow::bail!("--params must be a JSON object");
            }
            let response = call_daemon(&socket, &method, params)?;
            println!("{}", serde_json::to_string_pretty(&response)?);
            if response.get("ok") != Some(&serde_json::Value::Bool(true)) {
                std::process::exit(2);
            }
        }
        Command::SceneInspect { socket, path } => {
            let params = serde_json::json!({ "path": path.to_string_lossy() });
            let response = call_daemon(&socket, "scene.inspect", params)?;
            println!("{}", serde_json::to_string_pretty(&response)?);
            if response.get("ok") != Some(&serde_json::Value::Bool(true)) {
                std::process::exit(2);
            }
        }
        Command::BakeClip {
            kind,
            content,
            output,
            width,
            height,
            fps,
            seconds,
            warmup,
            first_frame_timeout,
            renderer,
            assets_dir,
            verbose,
        } => {
            bake::bake_clip(&bake::BakeRequest {
                kind,
                content,
                output,
                width,
                height,
                fps,
                seconds,
                warmup,
                first_frame_timeout,
                renderer,
                assets_dir,
                verbose,
            })?;
        }
        Command::Reports => {
            let root = reports_root();
            let mut names: Vec<_> = fs::read_dir(&root)
                .into_iter()
                .flatten()
                .filter_map(|entry| entry.ok())
                .filter(|entry| entry.path().is_dir())
                .map(|entry| entry.file_name().to_string_lossy().into_owned())
                .collect();
            // Report directory names are <timestamp>-<wallpaperId>, so a
            // reverse lexicographic sort is newest first.
            names.sort_unstable_by(|a, b| b.cmp(a));
            if names.is_empty() {
                println!("no reports found in {}", root.display());
            }
            for name in names {
                let note = fs::read_to_string(root.join(&name).join("report.md"))
                    .ok()
                    .and_then(|text| {
                        let marker = "## Note\n\n";
                        let start = text.find(marker)? + marker.len();
                        text[start..].lines().next().map(str::to_string)
                    })
                    .unwrap_or_else(|| "(unreadable report.md)".to_string());
                println!("{name}: {note}");
            }
        }
    }
    Ok(())
}

/// ~/.local/share/kwe/reports (honouring XDG_DATA_HOME), matching the
/// manager's IssueReporter (apps/kwe-manager/src/issuereporter.cpp).
fn reports_root() -> PathBuf {
    let data_home = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var_os("HOME")
                .map(|home| PathBuf::from(home).join(".local/share"))
                .unwrap_or_else(|| PathBuf::from("."))
        });
    data_home.join("kwe/reports")
}

/// Outcome of a renderer `--probe` lane; each failure mode prints a
/// distinct diagnostic instead of a blanket "not found". Shared by the
/// video lane (M1e) and the web lane (M2e).
enum ProbeRun {
    /// The probe's JSON report (single line).
    Report(String),
    /// No renderer binary beside this one.
    Missing,
    /// Spawn failed, or the probe exited nonzero (its own bounded stderr
    /// diagnostic appears above).
    Failed { exit: Option<i32>, reason: String },
    /// The probe did not finish within the deadline and was killed.
    Hung,
}

/// Run one renderer's `--probe` (resolved beside this binary) and return
/// its JSON report. Bounded: the probe is a single backend query, and a
/// hung probe is killed after `deadline` instead of hanging the diagnostic.
fn run_renderer_probe(binary: &str, deadline: Duration) -> ProbeRun {
    run_renderer_probe_confined(binary, deadline, None)
}

/// The daemon unit's `TasksMax` as systemd reports it, when the unit is
/// known and the value is a finite number. `infinity`, a missing unit, a
/// missing `systemctl`, or a slow answer all yield None (the probe then
/// runs unconfined, exactly as before B4). Bounded to 3 s.
fn unit_tasks_max() -> Option<u64> {
    let mut child = std::process::Command::new("systemctl")
        .args([
            "--user",
            "show",
            "kwe-daemon.service",
            "-p",
            "TasksMax",
            "--value",
        ])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .ok()?;
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break,
            Ok(Some(_)) => return None,
            Ok(None) if std::time::Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Err(_) => return None,
        }
    }
    let mut text = String::new();
    child.stdout.take()?.read_to_string(&mut text).ok()?;
    // systemd prints the raw pids.max; "infinity" (or an empty answer for an
    // unknown unit) is not a confinement worth reproducing.
    text.trim().parse::<u64>().ok().filter(|limit| *limit > 0)
}

/// `run_renderer_probe`, optionally inside a transient systemd user unit
/// carrying the given `TasksMax` (B4). Falls back to the direct probe when
/// `systemd-run` cannot be spawned, so a host without a user manager still
/// gets the unconfined answer.
fn run_renderer_probe_confined(
    binary: &str,
    deadline: Duration,
    tasks_max: Option<u64>,
) -> ProbeRun {
    let executable = match std::env::current_exe() {
        Ok(path) => path,
        Err(error) => {
            return ProbeRun::Failed {
                exit: None,
                reason: error.to_string(),
            };
        }
    };
    let directory = match executable.parent() {
        Some(path) => path,
        None => {
            return ProbeRun::Failed {
                exit: None,
                reason: "no parent directory for this binary".to_string(),
            };
        }
    };
    let probe = directory.join(binary);
    if !probe.is_file() {
        return ProbeRun::Missing;
    }
    // The probe child gets its own process group (mirror of the web
    // renderer's spawn_browser setpgid): a hung probe may have spawned
    // bwrap -> chromium beneath it, and only a negative-pid kill reaches
    // the whole tree.
    let mut command = match tasks_max {
        Some(limit) => {
            // --wait returns the service's exit status; --pipe hands the
            // report through; RuntimeMaxSec bounds the unit itself so a
            // hung probe cannot outlive this diagnostic even though the
            // process-group kill below only reaches systemd-run.
            let mut command = std::process::Command::new("systemd-run");
            command
                .args(["--user", "--quiet", "--wait", "--pipe", "--collect"])
                .arg(format!("--property=TasksMax={limit}"))
                .arg(format!(
                    "--property=RuntimeMaxSec={}",
                    deadline.as_secs().max(1)
                ))
                .arg(&probe)
                .arg("--probe");
            command
        }
        None => {
            let mut command = std::process::Command::new(&probe);
            command.arg("--probe");
            command
        }
    };
    let spawned = command
        .stdout(std::process::Stdio::piped())
        .process_group(0)
        .spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(_) if tasks_max.is_some() => {
            // No systemd-run on this host: answer unconfined rather than
            // not at all.
            return run_renderer_probe_confined(binary, deadline, None);
        }
        Err(error) => {
            return ProbeRun::Failed {
                exit: None,
                reason: error.to_string(),
            };
        }
    };
    let deadline = std::time::Instant::now() + deadline;
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break,
            Ok(Some(status)) => {
                let _ = child.wait();
                return ProbeRun::Failed {
                    exit: status.code(),
                    reason: "probe exited nonzero".to_string(),
                };
            }
            Ok(None) if std::time::Instant::now() >= deadline => {
                let pid = child.id() as libc::pid_t;
                // SAFETY: the probe child was placed in its own process
                // group above; a negative pid restricts delivery to it,
                // reaching any bwrap/chromium descendants too.
                unsafe {
                    libc::kill(-pid, libc::SIGKILL);
                }
                let _ = child.wait();
                return ProbeRun::Hung;
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                return ProbeRun::Failed {
                    exit: None,
                    reason: error.to_string(),
                };
            }
        }
    }
    // The report is a single small line; the pipe buffer is more than
    // enough, so reading after exit cannot deadlock.
    let mut stdout = String::new();
    match child.stdout.take() {
        Some(mut pipe) => match pipe.read_to_string(&mut stdout) {
            Ok(_) => ProbeRun::Report(stdout),
            Err(error) => ProbeRun::Failed {
                exit: None,
                reason: error.to_string(),
            },
        },
        None => ProbeRun::Failed {
            exit: None,
            reason: "probe stdout was not captured".to_string(),
        },
    }
}

/// One `kwe diagnose` line for the LED sync worker (OpenRGB L3).
fn led_lane(run: ProbeRun) -> String {
    match run {
        ProbeRun::Report(report) => {
            let value: serde_json::Value = serde_json::from_str(report.trim()).unwrap_or_default();
            format!(
                "LED sync: kwe-led-worker present; OpenRGB SDK server reachable \
                 (protocol {}, {} device(s))",
                value["negotiated_protocol"], value["device_count"]
            )
        }
        ProbeRun::Failed { exit: Some(3), .. } => "LED sync: kwe-led-worker present; OpenRGB SDK \
             server not running (optional: enable it in OpenRGB's SDK Server tab or run \
             `openrgb --server`)"
            .to_string(),
        ProbeRun::Missing => {
            "LED sync: kwe-led-worker not found beside this binary (LED sync unavailable)"
                .to_string()
        }
        ProbeRun::Failed { exit, reason } => format!(
            "LED sync: kwe-led-worker --probe failed ({reason}, exit {})",
            exit.map_or_else(|| "unknown".to_string(), |code| code.to_string())
        ),
        ProbeRun::Hung => {
            "LED sync: kwe-led-worker --probe did not finish within 5 s; killed".to_string()
        }
    }
}

/// Outcome of the video backend probe lane (M1e); each failure mode prints
/// a distinct diagnostic instead of a blanket "not found".
enum VideoProbeOutcome {
    Report(String),
    Missing,
    Failed { exit: Option<i32>, reason: String },
    Hung,
}

/// Run the video renderer's `--probe`: a single libmpv version query, no
/// device needed; a hung probe is killed after a 10 s deadline.
fn probe_video_backend() -> VideoProbeOutcome {
    match run_renderer_probe("kwe-video-renderer", Duration::from_secs(10)) {
        ProbeRun::Report(report) => VideoProbeOutcome::Report(report),
        ProbeRun::Missing => VideoProbeOutcome::Missing,
        ProbeRun::Failed { exit, reason } => VideoProbeOutcome::Failed { exit, reason },
        ProbeRun::Hung => VideoProbeOutcome::Hung,
    }
}

/// Outcome of the web backend probe lane (M2e); each failure mode prints a
/// distinct diagnostic instead of a blanket "not found".
enum WebProbeOutcome {
    Report(String),
    Missing,
    Failed { exit: Option<i32>, reason: String },
    Hung,
}

/// Run the web renderer's `--probe`: the probe boots the real sandboxed
/// browser and answers Browser.getVersion over the CDP pipe, so it needs
/// bwrap and chromium present; a hung probe is killed after a 15 s deadline
/// (cold browser boot measured at < 1 s in docs/BETA_M2.md §1.7, so the
/// budget is generous).
fn probe_web_backend(tasks_max: Option<u64>) -> WebProbeOutcome {
    match run_renderer_probe_confined("kwe-web-renderer", Duration::from_secs(15), tasks_max) {
        ProbeRun::Report(report) => WebProbeOutcome::Report(report),
        ProbeRun::Missing => WebProbeOutcome::Missing,
        ProbeRun::Failed { exit, reason } => WebProbeOutcome::Failed { exit, reason },
        ProbeRun::Hung => WebProbeOutcome::Hung,
    }
}

/// Bounded daemon RPC round trip over the local Unix socket, shared by
/// `DaemonCall` and `SceneInspect` (and any future daemon-RPC subcommand):
/// one newline-delimited JSON request out, one newline-delimited JSON
/// response back.
fn call_daemon(
    socket: &PathBuf,
    method: &str,
    params: serde_json::Value,
) -> Result<serde_json::Value> {
    let request = serde_json::json!({
        "version": 1,
        "id": "kwe-cli",
        "method": method,
        "params": params,
    });
    let mut stream = UnixStream::connect(socket)
        .with_context(|| format!("connect to daemon {}", socket.display()))?;
    // The wallpaper.apply transaction waits (bounded) for the renderer to
    // promote before answering, so the read deadline must cover the apply
    // promotion window (BETA_M4a). The daemon allows the promotion wait up
    // to --apply-promotion-timeout-ms = 60 s plus the bounded probes
    // (enumerate x2 + switch), so the CLI deadline covers the configured
    // maximum with margin.
    stream.set_read_timeout(Some(Duration::from_secs(90)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    serde_json::to_writer(&mut stream, &request)?;
    stream.write_all(b"\n")?;
    stream.flush()?;
    let mut reader = BufReader::new(stream).take(1024 * 1024);
    let mut response = Vec::new();
    reader.read_until(b'\n', &mut response)?;
    if response.is_empty() || response.len() >= 1024 * 1024 {
        anyhow::bail!("daemon returned an empty or oversized response");
    }
    Ok(serde_json::from_slice(&response)?)
}

/// The given socket, else the daemon's own default
/// (`$XDG_RUNTIME_DIR/kwe/daemon-v1.sock`, also what the manager uses).
fn default_socket_path(socket: Option<PathBuf>) -> Result<PathBuf> {
    if let Some(socket) = socket {
        return Ok(socket);
    }
    let runtime =
        std::env::var_os("XDG_RUNTIME_DIR").context("XDG_RUNTIME_DIR is not set; pass --socket")?;
    Ok(PathBuf::from(runtime).join("kwe/daemon-v1.sock"))
}

/// `led-white`: read `led.white`, set the new value, and describe the result.
fn led_white(socket: &PathBuf, action: WhiteAction) -> Result<String> {
    let call = |method: &str, params: serde_json::Value| -> Result<serde_json::Value> {
        let mut response = call_daemon(socket, method, params)?;
        if response["ok"] != true {
            let result = &response["result"];
            let reason = result["detail"]
                .as_str()
                .or_else(|| result["error"].as_str())
                .unwrap_or("no reason given");
            anyhow::bail!("daemon rejected {method}: {reason}");
        }
        Ok(response["result"]["led"].take())
    };
    let unsupported = "daemon does not report led.white; restart kwe-daemon after upgrading";
    let current = call("settings.get", serde_json::json!({}))?["white"]
        .as_bool()
        .context(unsupported)?;
    let white = match action {
        WhiteAction::On => true,
        WhiteAction::Off => false,
        WhiteAction::Toggle => !current,
    };
    let led = call("settings.set", serde_json::json!({"led": {"white": white}}))?;
    let mut text = format!("white light: {}", if white { "on" } else { "off" });
    if led["white_devices"].as_array().is_none_or(Vec::is_empty) {
        text.push_str(" (no devices selected: Settings -> LED sync)");
    }
    Ok(text)
}

fn roots_or_default(roots: Vec<PathBuf>) -> Vec<PathBuf> {
    if roots.is_empty() {
        default_steam_roots()
    } else {
        roots
    }
}

fn atomic_write(path: &PathBuf, contents: &[u8]) -> Result<()> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| std::path::Path::new("."));
    fs::create_dir_all(parent).with_context(|| format!("create {}", parent.display()))?;
    let temporary = path.with_extension(format!("tmp-{}", std::process::id()));
    fs::write(&temporary, contents).with_context(|| format!("write {}", temporary.display()))?;
    fs::rename(&temporary, path).with_context(|| format!("replace {}", path.display()))?;
    Ok(())
}

fn shell_quote(value: &str) -> String {
    if value
        .chars()
        .all(|character| character.is_ascii_alphanumeric() || "-_=/:.".contains(character))
    {
        return value.into();
    }
    format!("'{}'", value.replace('\'', "'\\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A one-thread stub daemon on a temporary socket: answers each request
    /// with the next reply and returns the requests it saw.
    fn stub_daemon(
        name: &str,
        replies: Vec<&'static str>,
    ) -> (PathBuf, std::thread::JoinHandle<Vec<serde_json::Value>>) {
        let socket = std::env::temp_dir().join(format!("kwe-{name}-{}.sock", std::process::id()));
        let _ = fs::remove_file(&socket);
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let server = std::thread::spawn(move || {
            replies
                .into_iter()
                .map(|reply| {
                    let (mut stream, _) = listener.accept().unwrap();
                    let mut line = String::new();
                    BufReader::new(&stream).read_line(&mut line).unwrap();
                    stream.write_all(reply.as_bytes()).unwrap();
                    stream.write_all(b"\n").unwrap();
                    serde_json::from_str(&line).unwrap()
                })
                .collect()
        });
        (socket, server)
    }

    #[test]
    fn led_white_toggles_and_hints_when_no_device_is_selected() {
        let (socket, server) = stub_daemon(
            "white-toggle",
            vec![
                r#"{"ok":true,"result":{"led":{"white":false,"white_devices":[]}}}"#,
                r#"{"ok":true,"result":{"led":{"white":true,"white_devices":[]}}}"#,
                r#"{"ok":true,"result":{"led":{"white":true,"white_devices":["0123456789abcdef"]}}}"#,
                r#"{"ok":true,"result":{"led":{"white":false,"white_devices":["0123456789abcdef"]}}}"#,
            ],
        );
        let text = led_white(&socket, WhiteAction::Toggle).unwrap();
        assert!(text.starts_with("white light: on (no devices"), "{text}");
        assert_eq!(
            led_white(&socket, WhiteAction::Off).unwrap(),
            "white light: off"
        );
        let requests = server.join().unwrap();
        assert_eq!(requests[0]["method"], "settings.get");
        assert_eq!(requests[1]["method"], "settings.set");
        assert_eq!(
            requests[1]["params"],
            serde_json::json!({"led":{"white":true}})
        );
        assert_eq!(
            requests[3]["params"],
            serde_json::json!({"led":{"white":false}})
        );
        fs::remove_file(socket).unwrap();
    }

    #[test]
    fn led_white_fails_in_one_line_when_rejected_or_unreachable() {
        let (socket, server) = stub_daemon(
            "white-reject",
            vec![r#"{"ok":false,"result":{"error":"settings_failed","detail":"nope"}}"#],
        );
        let error = led_white(&socket, WhiteAction::On).unwrap_err();
        assert_eq!(format!("{error:#}"), "daemon rejected settings.get: nope");
        server.join().unwrap();
        fs::remove_file(&socket).unwrap();
        let error = led_white(&socket, WhiteAction::On).unwrap_err();
        let text = format!("{error:#}");
        assert!(
            text.starts_with("connect to daemon") && !text.contains('\n'),
            "{text}"
        );
    }

    #[test]
    fn led_lane_names_each_probe_outcome() {
        let ok = led_lane(ProbeRun::Report(
            r#"{"status":"ok","negotiated_protocol":5,"device_count":2}"#.to_string(),
        ));
        assert!(ok.contains("reachable (protocol 5, 2 device(s))"), "{ok}");
        let absent = led_lane(ProbeRun::Failed {
            exit: Some(3),
            reason: "probe exited nonzero".into(),
        });
        assert!(absent.contains("not running"), "{absent}");
        assert!(led_lane(ProbeRun::Missing).contains("not found"));
        assert!(
            led_lane(ProbeRun::Failed {
                exit: Some(1),
                reason: "probe exited nonzero".into()
            })
            .contains("exit 1")
        );
        assert!(led_lane(ProbeRun::Hung).contains("killed"));
    }
}
