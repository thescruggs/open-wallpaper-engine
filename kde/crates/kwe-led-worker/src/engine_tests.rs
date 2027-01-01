// SPDX-License-Identifier: GPL-3.0-or-later
//! Engine tests on a virtual clock against the in-process recording stub
//! (ephemeral loopback port). `Engine::tick` takes `now`, so the real
//! default timings (1 s dwell, 5 s minimum retake, 3 s silence, 60 s
//! freshness) run here in milliseconds of wall time. OpenRGB I/O is real.
//! Review fixes C1: N1, N2, N3, R4, R5 regressions.

use std::fs;
use std::path::PathBuf;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use kwe_frame_protocol::{FrameSpec, SharedFrameWriter};
use kwe_led_protocol::{Mode, State};
use kwe_openrgb::stub::{StubConfig, StubServer};
use kwe_openrgb::wire::packet_id;
use kwe_openrgb::{Client, Rgb};

use super::*;
use crate::log::LogLimiter;
use crate::saved::{Store, load};

const STEP: Duration = Duration::from_millis(50);

fn temp_dir(label: &str) -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let d = std::env::temp_dir().join(format!(
        "kwe-led-engine-{label}-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir_all(&d).unwrap();
    d
}

fn solid_frame(path: &std::path::Path, rgb: [u8; 3]) -> SharedFrameWriter {
    let (w, h) = (32, 18);
    let mut writer = SharedFrameWriter::create(path, FrameSpec::new(w, h).unwrap()).unwrap();
    let mut px = Vec::with_capacity((w * h * 4) as usize);
    for _ in 0..w * h {
        px.extend_from_slice(&[rgb[2], rgb[1], rgb[0], 255]);
    }
    writer.publish(&px).unwrap();
    writer
}

struct Rig {
    stub: StubServer,
    e: Engine,
    t0: Instant,
    now: Instant,
}

impl Rig {
    fn new(mode: Mode, frame: Option<PathBuf>) -> Self {
        Self::with_stub(
            StubServer::start(StubConfig::default()).unwrap(),
            mode,
            frame,
        )
    }

    fn with_stub(stub: StubServer, mode: Mode, frame: Option<PathBuf>) -> Self {
        let t0 = Instant::now();
        let mut cfg = EngineConfig::with_port(stub.port());
        cfg.backoff_min = Duration::from_millis(50);
        let settings = Settings {
            mode,
            rate_hz: 20,
            ..Settings::default()
        };
        let e = Engine::new(cfg, settings, frame, t0, LogLimiter::new(t0));
        Self {
            stub,
            e,
            t0,
            now: t0,
        }
    }

    /// Attaches a saved-modes store at `path` (boot id "b", trusted).
    fn adopt(mut self, path: &std::path::Path) -> Self {
        let (store, loaded) = Store::open_with_boot_id(path.to_path_buf(), Some("b".into()));
        let t0 = self.t0;
        self.e = self.e.adopt_store(store, loaded, t0, SystemTime::now());
        self
    }

    fn secs(&self) -> f32 {
        self.now.duration_since(self.t0).as_secs_f32()
    }

    /// Advances the virtual clock in 50 ms ticks up to `until` seconds,
    /// calling `feed` before each tick.
    fn run_until(&mut self, until: f32, mut feed: impl FnMut(&mut Engine, Instant, f32)) {
        while self.secs() < until {
            self.now += STEP;
            let (now, s) = (self.now, self.secs());
            feed(&mut self.e, now, s);
            self.e.tick(now, &|| false);
        }
    }

    fn count(&self, dev: u32, id: u32) -> usize {
        self.stub
            .received()
            .iter()
            .filter(|p| p.dev_id == dev && p.id == id)
            .count()
    }

    fn modes(&self) -> Vec<i32> {
        self.stub
            .controllers()
            .iter()
            .map(|c| c.active_mode)
            .collect()
    }

    /// Fire-and-forget packets reach the stub asynchronously.
    fn wait_modes(&self, want: &[i32]) -> bool {
        let end = Instant::now() + Duration::from_secs(5);
        while Instant::now() < end {
            if self.modes() == want {
                return true;
            }
            thread::sleep(Duration::from_millis(10));
        }
        false
    }

    fn settled_modes(&self) -> Vec<i32> {
        thread::sleep(Duration::from_millis(100));
        self.modes()
    }
}

// ---------------------------------------------------------------------------
// Real pipeline levels (review fixes D, M1): every audio fixture is the
// output of `kwe_core::audio::analyze_stereo` for a generated signal, with
// the daemon's real window (2048 samples at 48 kHz) and band count (64).
// ---------------------------------------------------------------------------

const WINDOW: usize = 2048;
const BANDS: usize = 64;
const RATE: f32 = 48_000.0;

#[derive(Debug, Clone, Copy)]
enum Signal {
    /// Uniform white noise at this RMS level (dBFS): broadband music.
    Noise(f32),
    /// 60 Hz + half-amplitude 120 Hz at this RMS level: bass-heavy music.
    Bass(f32),
    /// 220 + 0.7·330 + 0.5·440 Hz at this RMS level (dBFS): quiet tonal
    /// material (the review's swelling-classical reproducer).
    Chord(f32),
    Silence,
}

fn rms_of(db: f32) -> f32 {
    10f32.powf(db / 20.0)
}

/// One analysed window of `signal`; `k` advances the noise seed / tone
/// phase so consecutive frames differ like real capture.
fn frame_of(signal: Signal, k: u64) -> Vec<f32> {
    let samples: Vec<f32> = match signal {
        Signal::Silence => vec![0.0; WINDOW],
        Signal::Noise(db) => {
            let amp = rms_of(db) * 3f32.sqrt();
            let mut s = k.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
            (0..WINDOW)
                .map(|_| {
                    s = s
                        .wrapping_mul(6_364_136_223_846_793_005)
                        .wrapping_add(1_442_695_040_888_963_407);
                    ((s >> 40) as f32 / (1u64 << 24) as f32 * 2.0 - 1.0) * amp
                })
                .collect()
        }
        Signal::Bass(db) => {
            // RMS of sin + 0.5 sin(2x) is sqrt((1 + 0.25) / 2).
            let scale = rms_of(db) / (1.25f32 / 2.0).sqrt();
            let start = (k as usize * WINDOW) as f32;
            (0..WINDOW)
                .map(|i| {
                    let t = (start + i as f32) / RATE;
                    let w = std::f32::consts::TAU * 60.0 * t;
                    (w.sin() + 0.5 * (2.0 * w).sin()) * scale
                })
                .collect()
        }
        Signal::Chord(db) => {
            let scale = rms_of(db) / ((1.0f32 + 0.49 + 0.25) / 2.0).sqrt();
            let start = (k as usize * WINDOW) as f32;
            (0..WINDOW)
                .map(|i| {
                    let w = std::f32::consts::TAU * (start + i as f32) / RATE;
                    ((220.0 * w).sin() + 0.7 * (330.0 * w).sin() + 0.5 * (440.0 * w).sin()) * scale
                })
                .collect()
        }
    };
    kwe_core::analyze_stereo(1, &samples, &samples, BANDS)
        .unwrap()
        .left
}

static FRAME_NO: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

fn play(e: &mut Engine, now: Instant, signal: Signal) {
    let k = FRAME_NO.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let b = frame_of(signal, k);
    e.set_audio(now, &b, &b);
}

/// Normal listening level: −20 dBFS broadband.
fn loud(e: &mut Engine, now: Instant) {
    play(e, now, Signal::Noise(-20.0));
}

/// Digital silence (what a PipeWire monitor delivers with nothing playing).
fn quiet(e: &mut Engine, now: Instant) {
    play(e, now, Signal::Silence);
}

/// N1: silent audio frames (capture runs continuously while an audio mode
/// is selected) are not a source. Spectrum releases after 3 s of silence
/// instead of painting every device black, a gap shorter than that keeps
/// driving, and status tells silence from "no frames".
#[test]
fn spectrum_silence_releases_instead_of_painting_black() {
    let mut r = Rig::new(Mode::Spectrum, None);
    r.run_until(3.0, |e, now, _| loud(e, now));
    assert!(r.wait_modes(&[0, 0]), "driven: {:?}", r.modes());
    assert_eq!(r.e.status(r.now, 1).driven_count, 2);
    // A 2.5 s gap (between songs): still driven, no release.
    r.run_until(5.5, |e, now, _| quiet(e, now));
    assert_eq!(r.settled_modes(), vec![0, 0], "brief gap must not release");
    assert_eq!(r.count(0, packet_id::UPDATE_MODE), 0);
    // Sustained silence: released to the user's own mode, not black.
    r.run_until(7.0, |e, now, _| quiet(e, now));
    assert!(r.wait_modes(&[2, 2]), "released: {:?}", r.modes());
    let st = r.e.status(r.now, 2);
    assert_eq!(st.state, State::Active);
    assert_eq!(st.reason.as_deref(), Some(WAITING_FOR_SOURCE));
    assert!(st.audio.fresh && st.audio.silent, "{:?}", st.audio);
    assert_eq!(st.driven_count, 0);
    assert_eq!(r.count(0, packet_id::UPDATE_MODE), 1);
    // Silence goes on: nothing more is sent.
    let packets = r.stub.received().len();
    r.run_until(9.0, |e, now, _| quiet(e, now));
    thread::sleep(Duration::from_millis(100));
    assert_eq!(r.stub.received().len(), packets, "silence is quiet");
    // Sound returns: taken again once the minimum retake interval since
    // the release (≈ 6.05 s) has passed and the dwell is met.
    r.run_until(10.5, |e, now, _| loud(e, now));
    assert_eq!(r.settled_modes(), vec![2, 2], "inside the retake interval");
    r.run_until(12.0, |e, now, _| loud(e, now));
    assert!(r.wait_modes(&[0, 0]), "taken again: {:?}", r.modes());
    // No frames at all: fresh=false, silent=false.
    r.run_until(16.0, |_, _, _| {});
    let st = r.e.status(r.now, 3);
    assert!(!st.audio.fresh && !st.audio.silent);
    assert_eq!(st.reason.as_deref(), Some(WAITING_FOR_SOURCE));
}

/// N1 (ambient+pulse): in sustained silence the colours are steady
/// ambient, not dimmed to the 20 % pulse floor.
#[test]
fn ambient_pulse_is_steady_ambient_in_silence() {
    let dir = temp_dir("pulse");
    let frame = dir.join("f.bin");
    let _w = solid_frame(&frame, [255, 0, 0]);
    let mut r = Rig::new(Mode::AmbientPulse, Some(frame));
    r.run_until(8.0, |e, now, _| quiet(e, now));
    thread::sleep(Duration::from_millis(100));
    let c = r.stub.controllers()[0].colors.clone();
    assert!(
        c.iter().all(|c| c.r >= 240 && c.g < 10),
        "steady red in silence, got {c:?}"
    );
    // A quiet moment inside music eases to steady ambient (review fixes E,
    // R4: was a dip to the 50 % floor, then a snap back after 3 s).
    r.run_until(9.0, |e, now, _| loud(e, now));
    r.run_until(10.0, |e, now, _| quiet(e, now));
    thread::sleep(Duration::from_millis(100));
    let c = r.stub.controllers()[0].colors[0];
    assert!(
        c.r >= 235,
        "a quiet moment in music eases to steady ambient: {c:?}"
    );
    fs::remove_dir_all(dir).ok();
}

/// R4: a flapping source (0.6 s bursts every 3.6 s, the review's
/// reproducer) costs a bounded number of take/release cycles.
#[test]
fn flapping_source_cycles_are_bounded() {
    let mut r = Rig::new(Mode::Spectrum, None);
    r.run_until(20.0, |e, now, s| {
        if s % 3.6 < 0.6 {
            loud(e, now);
        }
    });
    thread::sleep(Duration::from_millis(100));
    let takes = r.count(0, packet_id::SET_CUSTOM_MODE);
    let gives = r.count(0, packet_id::UPDATE_MODE);
    eprintln!("flap 20 s: SetCustomMode {takes}, UpdateMode {gives}");
    // Every retake waits MIN_RETAKE after a release, and a release comes
    // ≥ FRAME_HOLD after the source left: ≤ 1 + 20 / (5 + 2) cycles. The
    // unhysteresised worker made 6 here (one per burst).
    let bound = 1 + (20.0 / (MIN_RETAKE + FRAME_HOLD).as_secs_f32()) as usize;
    assert!(takes >= 1 && takes <= bound, "{takes} takeovers > {bound}");
    assert!(gives <= takes);
}

/// R4: the daemon's pause path (mode off on every fullscreen toggle, then
/// back) is bounded too: off releases at once, the next takeover waits.
#[test]
fn pause_toggling_is_bounded_by_the_minimum_retake() {
    let mut r = Rig::new(Mode::Spectrum, None);
    let mut last = Mode::Spectrum;
    r.run_until(20.0, |e, now, s| {
        loud(e, now);
        // 2 s playing, 1 s "fullscreen app" (mode off), repeated.
        let want = if s % 3.0 >= 2.0 {
            Mode::Off
        } else {
            Mode::Spectrum
        };
        if want != last {
            e.apply_config(ConfigPatch {
                mode: Some(want),
                ..ConfigPatch::default()
            });
            last = want;
        }
    });
    thread::sleep(Duration::from_millis(100));
    let takes = r.count(0, packet_id::SET_CUSTOM_MODE);
    eprintln!("pause toggling 20 s: SetCustomMode {takes}");
    // Without hysteresis: one takeover per 3 s period (7).
    let bound = 1 + (20.0 / MIN_RETAKE.as_secs_f32()) as usize;
    assert!(takes >= 1 && takes <= bound, "{takes} takeovers > {bound}");
}

/// R4: a user's mode change between two non-off modes skips the minimum
/// retake interval once (dwell still applies); off → on does not.
#[test]
fn a_user_mode_switch_skips_the_minimum_retake_once() {
    let dir = temp_dir("bypass");
    let frame = dir.join("f.bin");
    let _w = solid_frame(&frame, [0, 255, 0]);
    let mut r = Rig::new(Mode::Spectrum, Some(frame));
    r.run_until(3.0, |e, now, _| loud(e, now));
    assert!(r.wait_modes(&[0, 0]));
    // Audio stops: released at ≈ 5.55 s.
    r.run_until(6.0, |_, _, _| {});
    assert!(r.wait_modes(&[2, 2]));
    let mode = |m| ConfigPatch {
        mode: Some(m),
        ..ConfigPatch::default()
    };
    // The user picks ambient (a frame is showing): taken after the 1 s
    // dwell, not at release + 5 s.
    r.e.apply_config(mode(Mode::Ambient));
    r.run_until(7.5, |_, _, _| {});
    assert!(
        r.wait_modes(&[0, 0]),
        "ambient taken after the dwell: {:?}",
        r.modes()
    );
    // Off → ambient: the pause path, no bypass.
    r.e.apply_config(mode(Mode::Off));
    r.run_until(8.0, |_, _, _| {});
    assert!(r.wait_modes(&[2, 2]));
    r.e.apply_config(mode(Mode::Ambient));
    r.run_until(12.3, |_, _, _| {});
    assert_eq!(r.settled_modes(), vec![2, 2], "inside the retake interval");
    r.run_until(13.5, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]));
    fs::remove_dir_all(dir).ok();
}

/// N3: a device missing from the list when the devices are released (an
/// OpenRGB rescan / USB replug) keeps its remembered mode — also in the
/// saved-modes file — and is restored as soon as it is listed again.
#[test]
fn a_device_missing_at_release_is_restored_when_it_returns() {
    let dir = temp_dir("gone");
    let path = dir.join("s.json");
    let mut r = Rig::new(Mode::Spectrum, None).adopt(&path);
    r.run_until(3.0, |e, now, _| loud(e, now));
    assert!(r.wait_modes(&[0, 0]));
    let full = r.stub.controllers();
    r.stub.set_controllers(vec![full[0].clone()]);
    r.stub.notify_device_list_updated();
    thread::sleep(Duration::from_millis(50));
    // Source gone while the strip is missing.
    r.run_until(7.0, |_, _, _| {});
    assert!(r.wait_modes(&[2]), "{:?}", r.modes());
    assert_eq!(r.e.status(r.now, 1).driven_count, 0);
    let held = load(&path).entries;
    assert_eq!(held.len(), 1, "the missing device stays remembered on disk");
    assert_eq!(held[0].key.name, "Stub Strip");
    // Back, still in Direct as OpenRGB left it: restored promptly.
    let mut back = r.stub.controllers();
    back.push(full[1].clone());
    r.stub.set_controllers(back);
    r.stub.notify_device_list_updated();
    thread::sleep(Duration::from_millis(50));
    r.run_until(7.5, |_, _, _| {});
    assert!(r.wait_modes(&[2, 2]), "{:?}", r.modes());
    r.run_until(7.6, |_, _, _| {});
    assert!(!path.exists(), "nothing left to remember");
    fs::remove_dir_all(dir).ok();
}

/// N3: a stop while a device is missing keeps it in the file; a successor
/// (fresh file, same boot) restores it when it is listed again.
#[test]
fn a_device_missing_at_stop_is_restored_by_the_successor() {
    let dir = temp_dir("gone-stop");
    let path = dir.join("s.json");
    let mut r = Rig::new(Mode::Spectrum, None).adopt(&path);
    r.run_until(3.0, |e, now, _| loud(e, now));
    assert!(r.wait_modes(&[0, 0]));
    let full = r.stub.controllers();
    r.stub.set_controllers(vec![full[0].clone()]);
    r.stub.notify_device_list_updated();
    thread::sleep(Duration::from_millis(50));
    let port = r.stub.port();
    let Rig { stub, e, .. } = r;
    let outcome = e.into_restore_parts().restore();
    assert_eq!((outcome.restored, outcome.failed), (1, 1), "{outcome:?}");
    assert_eq!(load(&path).entries.len(), 1, "kept for the next worker");
    let mut back = stub.controllers();
    back.push(full[1].clone());
    stub.set_controllers(back);
    // Successor: no source, same boot, file fresh.
    let t1 = Instant::now();
    let (store, loaded) = Store::open_with_boot_id(path.clone(), Some("b".into()));
    let mut cfg = EngineConfig::with_port(port);
    cfg.backoff_min = Duration::from_millis(50);
    let mut next = Engine::new(cfg, Settings::default(), None, t1, LogLimiter::new(t1))
        .adopt_store(store, loaded, t1, SystemTime::now());
    for k in 1..10 {
        next.tick(t1 + STEP * k, &|| false);
    }
    let end = Instant::now() + Duration::from_secs(5);
    while stub.controllers().iter().any(|c| c.active_mode != 2) && Instant::now() < end {
        thread::sleep(Duration::from_millis(10));
    }
    assert!(stub.controllers().iter().all(|c| c.active_mode == 2));
    assert!(!path.exists());
    fs::remove_dir_all(dir).ok();
}

/// Leaves a saved-modes file as a SIGKILLed worker would: both devices in
/// Direct, the file naming their original Rainbow; then the user applies
/// their own Direct lighting (magenta), as an OpenRGB profile would.
fn leftovers_then_user_direct(stub: &StubServer, path: &std::path::Path, boot: &str) {
    let mut c = Client::connect(&kwe_openrgb::ClientConfig::with_port(stub.port())).unwrap();
    c.refresh().unwrap();
    let ids: Vec<_> = c.controllers().iter().map(|x| x.id).collect();
    for id in ids {
        c.take_control(id).unwrap();
    }
    let (mut store, _) = Store::open_with_boot_id(path.to_path_buf(), Some(boot.into()));
    store.write(c.saved_modes()).unwrap();
    drop(c);
    let mut list = stub.controllers();
    for x in &mut list {
        x.active_mode = 0;
        x.colors.fill(Rgb::new(255, 0, 255));
    }
    stub.set_controllers(list);
}

fn successor(stub: &StubServer, path: &std::path::Path, boot: &str, wall: SystemTime) -> Engine {
    let t = Instant::now();
    let (store, loaded) = Store::open_with_boot_id(path.to_path_buf(), Some(boot.into()));
    let mut cfg = EngineConfig::with_port(stub.port());
    cfg.backoff_min = Duration::from_millis(50);
    let settings = Settings {
        mode: Mode::Spectrum,
        ..Settings::default()
    };
    let mut e =
        Engine::new(cfg, settings, None, t, LogLimiter::new(t)).adopt_store(store, loaded, t, wall);
    for k in 1..20 {
        e.tick(t + STEP * k, &|| false);
    }
    e
}

/// N2: a leftover file from an earlier boot, or whose writer has not been
/// alive for longer than the freshness window, never overwrites the user's
/// new lighting — even Direct lighting that looks like ours.
#[test]
fn untrusted_leftovers_never_overwrite_new_direct_lighting() {
    let magenta = |stub: &StubServer| {
        stub.controllers()
            .iter()
            .all(|c| c.active_mode == 0 && c.colors.iter().all(|k| *k == Rgb::new(255, 0, 255)))
    };
    for case in ["earlier_boot", "stale", "fresh"] {
        let stub = StubServer::start(StubConfig::default()).unwrap();
        let dir = temp_dir(case);
        let path = dir.join("s.json");
        leftovers_then_user_direct(&stub, &path, "boot-1");
        let before = stub.received().len();
        let now = SystemTime::now();
        let (boot, wall) = match case {
            "earlier_boot" => ("boot-2", now),
            "stale" => ("boot-1", now + SAVED_FRESH + Duration::from_secs(1)),
            _ => ("boot-1", now + SAVED_FRESH - Duration::from_secs(5)),
        };
        let e = successor(&stub, &path, boot, wall);
        thread::sleep(Duration::from_millis(150));
        let sent: Vec<u32> = stub.received()[before..]
            .iter()
            .filter(|p| p.id == packet_id::UPDATE_MODE || p.id == packet_id::UPDATE_LEDS)
            .map(|p| p.id)
            .collect();
        if case == "fresh" {
            // Crash → respawn inside the window: the originals come back.
            let end = Instant::now() + Duration::from_secs(5);
            while stub.controllers().iter().any(|c| c.active_mode != 2) && Instant::now() < end {
                thread::sleep(Duration::from_millis(10));
            }
            assert!(stub.controllers().iter().all(|c| c.active_mode == 2));
        } else {
            assert!(sent.is_empty(), "{case}: sent {sent:?}");
            assert!(magenta(&stub), "{case}: user's lighting kept");
        }
        assert!(!path.exists(), "{case}: file settled");
        drop(e);
        fs::remove_dir_all(dir).ok();
    }
}

/// R5: the saved set is encoded only when it changes, not once per tick.
#[test]
fn persist_encodes_only_when_the_set_changes() {
    let dir = temp_dir("persist");
    let path = dir.join("s.json");
    let mut r = Rig::new(Mode::Spectrum, None).adopt(&path);
    r.run_until(2.0, |e, now, _| loud(e, now));
    assert!(r.wait_modes(&[0, 0]));
    let after_take = r.e.store().unwrap().encodes();
    // Two devices: one pre-switch write each + the recorded control mode.
    assert!(after_take <= 6, "{after_take} encodes for 2 takeovers");
    r.run_until(12.0, |e, now, _| loud(e, now));
    assert_eq!(
        r.e.store().unwrap().encodes(),
        after_take,
        "no encode in 200 steady ticks"
    );
    fs::remove_dir_all(dir).ok();
}

// ---------------------------------------------------------------------------
// Review fixes D (M1): audio at real pipeline levels.
// ---------------------------------------------------------------------------

/// Brightest channel over every LED of every device (0..=255).
fn brightest(stub: &StubServer) -> u8 {
    stub.controllers()
        .iter()
        .flat_map(|c| c.colors.iter())
        .map(|k| k.r.max(k.g).max(k.b))
        .max()
        .unwrap_or(0)
}

/// 60 % of full scale at brightness 100.
const VISIBLE: u8 = 153;

/// Runs `signal` in spectrum mode from a fresh rig for `secs` and returns
/// the rig plus the brightest channel seen over the last second.
fn spectrum_run(signal: Signal, secs: f32) -> (Rig, u8) {
    let mut r = Rig::new(Mode::Spectrum, None);
    r.run_until(secs - 1.0, |e, now, _| play(e, now, signal));
    let mut peak = 0u8;
    while r.secs() < secs {
        let t = r.secs() + 0.1;
        r.run_until(t, |e, now, _| play(e, now, signal));
        thread::sleep(Duration::from_millis(5));
        peak = peak.max(brightest(&r.stub));
    }
    (r, peak)
}

/// M1: normal (−20 dBFS), loud (−10 dBFS) and quiet (−40 dBFS) music —
/// broadband and bass-heavy — takes the devices over within the dwell and
/// reaches a clearly visible brightness. The pre-fix worker never took
/// over at −20/−40 dBFS and painted ≤ 13/255 at −10 dBFS.
#[test]
fn real_level_music_takes_over_and_is_clearly_visible() {
    for signal in [
        Signal::Noise(-20.0),
        Signal::Bass(-20.0),
        Signal::Noise(-10.0),
        Signal::Noise(-40.0),
        Signal::Bass(-40.0),
    ] {
        let (r, peak) = spectrum_run(signal, 4.0);
        assert!(
            r.wait_modes(&[0, 0]),
            "{signal:?}: not taken {:?}",
            r.modes()
        );
        let st = r.e.status(r.now, 1);
        assert!(!st.audio.silent, "{signal:?}: counted as silence");
        assert_eq!(st.driven_count, 2, "{signal:?}");
        eprintln!("{signal:?}: brightest channel {peak}/255");
        assert!(peak >= VISIBLE, "{signal:?}: brightest {peak} < {VISIBLE}");
    }
}

/// M1: digital silence and noise-floor hiss (−60 dBFS and below) are
/// silence — never a takeover, `audio.silent` — while quiet-but-audible
/// material (−50 dBFS) is sound. Pre-fix, −50 dBFS was silence.
#[test]
fn silence_and_hiss_are_silent_but_quiet_music_is_sound() {
    for (signal, sound) in [
        (Signal::Silence, false),
        (Signal::Noise(-80.0), false),
        (Signal::Noise(-60.0), false),
        (Signal::Noise(-58.0), false),
        (Signal::Bass(-60.0), false),
        (Signal::Noise(-50.0), true),
        (Signal::Bass(-50.0), true),
    ] {
        let mut r = Rig::new(Mode::Spectrum, None);
        r.run_until(6.0, |e, now, _| play(e, now, signal));
        let st = r.e.status(r.now, 1);
        assert!(st.audio.fresh, "{signal:?}");
        assert_eq!(st.audio.silent, !sound, "{signal:?}: {:?}", st.audio);
        thread::sleep(Duration::from_millis(100));
        let takes = r.count(0, packet_id::SET_CUSTOM_MODE);
        assert_eq!(takes, usize::from(sound), "{signal:?}: {takes} takeovers");
    }
}

/// M1: after real-level music stops (digital silence, or hiss at
/// −65 dBFS), spectrum releases after `SILENCE_RELEASE` (3 s), not before.
#[test]
fn silence_after_real_music_releases_after_the_documented_time() {
    for after in [Signal::Silence, Signal::Noise(-65.0)] {
        let mut r = Rig::new(Mode::Spectrum, None);
        r.run_until(3.0, |e, now, _| loud(e, now));
        assert!(r.wait_modes(&[0, 0]), "{after:?}: never taken");
        let stop = r.secs();
        let release = SILENCE_RELEASE.as_secs_f32();
        r.run_until(stop + release - 0.2, |e, now, _| play(e, now, after));
        assert_eq!(r.settled_modes(), vec![0, 0], "{after:?}: released early");
        r.run_until(stop + release + 0.3, |e, now, _| play(e, now, after));
        assert!(r.wait_modes(&[2, 2]), "{after:?}: not released");
        assert!(r.e.status(r.now, 1).audio.silent);
    }
}

/// M1: a quiet passage after a loud one is back to a clearly visible
/// brightness within 3 s (20 dB at 10 dB/s = 2 s, plus smoothing), and it
/// never releases meanwhile.
#[test]
fn loud_to_quiet_recovers_within_the_documented_time() {
    let mut r = Rig::new(Mode::Spectrum, None);
    r.run_until(5.0, |e, now, _| play(e, now, Signal::Noise(-10.0)));
    assert!(r.wait_modes(&[0, 0]));
    r.run_until(5.3, |e, now, _| play(e, now, Signal::Noise(-30.0)));
    thread::sleep(Duration::from_millis(50));
    let dimmed = brightest(&r.stub);
    r.run_until(8.0, |e, now, _| play(e, now, Signal::Noise(-30.0)));
    let mut peak = 0;
    for _ in 0..5 {
        let t = r.secs() + 0.1;
        r.run_until(t, |e, now, _| play(e, now, Signal::Noise(-30.0)));
        thread::sleep(Duration::from_millis(5));
        peak = peak.max(brightest(&r.stub));
    }
    eprintln!("loud→quiet: {dimmed}/255 at +0.3 s, {peak}/255 at +3 s");
    assert!(dimmed < peak, "the gain did adapt ({dimmed} → {peak})");
    assert!(peak >= VISIBLE, "recovered to {peak} < {VISIBLE}");
    assert_eq!(r.count(0, packet_id::UPDATE_MODE), 0, "never released");
    assert_eq!(r.count(0, packet_id::SET_CUSTOM_MODE), 1);
}

/// M1: a steady signal at any real level is one takeover and no release
/// over a simulated minute (the pre-fix worker flapped around its
/// threshold at −10 dBFS and never took over at −20/−40 dBFS).
#[test]
fn steady_real_levels_never_flap_over_a_minute() {
    for signal in [
        Signal::Noise(-40.0),
        Signal::Noise(-20.0),
        Signal::Bass(-20.0),
        Signal::Noise(-10.0),
    ] {
        let mut r = Rig::new(Mode::Spectrum, None);
        r.run_until(61.0, |e, now, _| play(e, now, signal));
        thread::sleep(Duration::from_millis(100));
        for dev in 0..2 {
            let takes = r.count(dev, packet_id::SET_CUSTOM_MODE);
            let gives = r.count(dev, packet_id::UPDATE_MODE);
            assert_eq!((takes, gives), (1, 0), "{signal:?} device {dev}");
        }
    }
}

/// M1: `ambient+pulse` at real levels modulates around a visibly lit
/// ambient (50–100 %) — beats (−20 dBFS bass, 250 ms) over a −40 dBFS bed
/// visibly pulse, and loud steady music (−10 dBFS) never dims below the
/// floor. Pre-fix: −20 dBFS never pulsed, −10 dBFS dimmed to ≈ 24 %.
#[test]
fn ambient_pulse_modulates_around_a_lit_ambient_at_real_levels() {
    let dir = temp_dir("pulse-real");
    let frame = dir.join("f.bin");
    let _w = solid_frame(&frame, [255, 0, 0]);
    for steady in [false, true] {
        let mut r = Rig::new(Mode::AmbientPulse, Some(frame.clone()));
        let signal = move |s: f32| {
            if steady {
                Signal::Noise(-10.0)
            } else if s % 0.5 < 0.25 {
                Signal::Bass(-20.0)
            } else {
                Signal::Noise(-40.0)
            }
        };
        r.run_until(3.0, |e, now, s| play(e, now, signal(s)));
        assert!(r.wait_modes(&[0, 0]));
        let (mut lo, mut hi) = (255u8, 0u8);
        while r.secs() < 8.0 {
            let t = r.secs() + 0.05;
            r.run_until(t, |e, now, s| play(e, now, signal(s)));
            thread::sleep(Duration::from_millis(3));
            let c = r.stub.controllers()[0].colors[0];
            lo = lo.min(c.r);
            hi = hi.max(c.r);
        }
        eprintln!("ambient+pulse steady={steady}: red {lo}..{hi}");
        assert!(lo >= 115, "steady={steady}: dimmed to {lo}");
        assert!(hi >= 200, "steady={steady}: peak {hi}");
        if !steady {
            assert!(hi - lo >= 40, "beats must visibly pulse: {lo}..{hi}");
        }
    }
    fs::remove_dir_all(dir).ok();
}

/// Review fixes E (R2): quiet tonal material at −48 dBFS RMS swelling
/// ±10 dB (0.05 Hz; troughs −58 dBFS, under the −56 dBFS start level) is
/// one takeover and no release over 3 simulated minutes. Before the level
/// hysteresis: 9 take/release cycles, each showing the user's own lighting
/// for ≥ 5 s.
#[test]
fn quiet_swelling_music_takes_over_once_and_never_releases() {
    let mut r = Rig::new(Mode::Spectrum, None);
    r.run_until(180.0, |e, now, s| {
        let db = -48.0 + 10.0 * (std::f32::consts::TAU * 0.05 * s).sin();
        play(e, now, Signal::Chord(db));
    });
    thread::sleep(Duration::from_millis(100));
    for dev in 0..2 {
        let takes = r.count(dev, packet_id::SET_CUSTOM_MODE);
        let gives = r.count(dev, packet_id::UPDATE_MODE);
        assert!(takes <= 1, "device {dev}: {takes} takeovers");
        assert_eq!(gives, 0, "device {dev}: {gives} releases");
    }
    assert!(!r.e.status(r.now, 1).audio.silent);
}

/// Review fixes E (R4): in `ambient+pulse` a pause inside music (2 s of
/// digital silence) and the end of a track never dip the brightness below
/// the level it had when the pause began (tolerance [`PULSE_DIP_TOL`]),
/// and every step from there into steady ambient stays within the resting
/// smoothing bound ([`PULSE_STEP_MAX`]). Before: a dip to the 50 % floor,
/// then a 30 ms-attack snap to 100 % after 3 s.
const PULSE_DIP_TOL: f32 = 0.02;
const PULSE_STEP_MAX: f32 = 0.1;

#[test]
fn ambient_pulse_pause_and_track_end_never_dip_or_snap() {
    let dir = temp_dir("pulse-pause");
    let frame = dir.join("f.bin");
    let _w = solid_frame(&frame, [255, 0, 0]);
    let music = Signal::Noise(-10.0);
    let mut r = Rig::new(Mode::AmbientPulse, Some(frame));
    r.run_until(5.0, |e, now, _| play(e, now, music));
    assert!(r.wait_modes(&[0, 0]));
    // Each silent stretch: (length s, then music again?).
    for (len, label) in [(2.0, "2 s pause"), (8.0, "track end")] {
        r.run_until(r.secs() + 2.0, |e, now, _| play(e, now, music));
        let start = r.e.pulse;
        let mut prev = start;
        let (mut low, mut big) = (start, 0.0f32);
        let end = r.secs() + len;
        while r.secs() < end {
            r.run_until(r.secs() + 0.01, |e, now, _| quiet(e, now));
            low = low.min(r.e.pulse);
            big = big.max((r.e.pulse - prev).abs());
            prev = r.e.pulse;
        }
        eprintln!(
            "{label}: pulse {start:.3} at start, low {low:.3}, largest step {big:.3}, end {prev:.3}"
        );
        assert!(
            low >= start - PULSE_DIP_TOL,
            "{label}: dipped {start} → {low}"
        );
        assert!(big <= PULSE_STEP_MAX, "{label}: step {big}");
        assert!(prev > 0.99, "{label}: not steady ambient ({prev})");
    }
    fs::remove_dir_all(dir).ok();
}

// ---------------------------------------------------------------------------
// Review fixes D (R-a): the restore-only pass (`--restore-saved`).
// ---------------------------------------------------------------------------

fn restore_pass(port: u16, path: &std::path::Path, boot: &str, wall: SystemTime) -> RestoreSaved {
    let mut log = LogLimiter::silent(Instant::now());
    restore_saved(
        path.to_path_buf(),
        EngineConfig::with_port(port).client,
        SAVED_FRESH,
        wall,
        Some(boot.into()),
        &mut log,
    )
}

/// Leaves both stub devices in Direct with the file naming Rainbow, as a
/// SIGKILLed worker would.
fn leftovers(stub: &StubServer, path: &std::path::Path, boot: &str) {
    let mut c = Client::connect(&kwe_openrgb::ClientConfig::with_port(stub.port())).unwrap();
    c.refresh().unwrap();
    let ids: Vec<_> = c.controllers().iter().map(|x| x.id).collect();
    for id in ids {
        c.take_control(id).unwrap();
    }
    let (mut store, _) = Store::open_with_boot_id(path.to_path_buf(), Some(boot.into()));
    store.write(c.saved_modes()).unwrap();
    drop(c);
    let end = Instant::now() + Duration::from_secs(5);
    while stub.controllers().iter().any(|c| c.active_mode != 0) && Instant::now() < end {
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn restore_pass_gives_back_trusted_leftovers_and_removes_the_file() {
    let stub = StubServer::start(StubConfig::default()).unwrap();
    let dir = temp_dir("restore-pass");
    let path = dir.join("s.json");
    leftovers(&stub, &path, "b");
    let before = stub.received().len();
    let t = Instant::now();
    let out = restore_pass(stub.port(), &path, "b", SystemTime::now());
    assert!(t.elapsed() < RESTORE_SAVED_BUDGET + Duration::from_millis(600));
    assert_eq!(
        out,
        RestoreSaved::Done {
            restored: 2,
            forgotten: 0,
            kept: 0
        }
    );
    let end = Instant::now() + Duration::from_secs(5);
    while stub.controllers().iter().any(|c| c.active_mode != 2) && Instant::now() < end {
        thread::sleep(Duration::from_millis(10));
    }
    assert!(stub.controllers().iter().all(|c| c.active_mode == 2));
    assert!(!path.exists());
    // It never takes anything over.
    let took = stub.received()[before..]
        .iter()
        .filter(|p| p.id == packet_id::SET_CUSTOM_MODE || p.id == packet_id::UPDATE_LEDS)
        .count();
    assert_eq!(took, 0);
    fs::remove_dir_all(dir).ok();
}

#[test]
fn restore_pass_is_a_quiet_no_op_without_a_file_or_a_server_and_obeys_trust() {
    let dir = temp_dir("restore-noop");
    let path = dir.join("s.json");
    // No file, server present: nothing sent at all.
    let stub = StubServer::start(StubConfig::default()).unwrap();
    let out = restore_pass(stub.port(), &path, "b", SystemTime::now());
    assert_eq!(out, RestoreSaved::NoFile);
    thread::sleep(Duration::from_millis(50));
    assert!(stub.received().is_empty(), "connected without a file");
    // A file, no server: untouched (content and mtime), quick.
    leftovers(&stub, &path, "b");
    let port = stub.port();
    drop(stub);
    let bytes = fs::read(&path).unwrap();
    let mtime = fs::metadata(&path).unwrap().modified().unwrap();
    let t = Instant::now();
    let out = restore_pass(port, &path, "b", SystemTime::now());
    assert!(
        matches!(out, RestoreSaved::Unreachable { kept: 2 }),
        "{out:?}"
    );
    assert!(t.elapsed() < Duration::from_secs(1));
    assert_eq!(fs::read(&path).unwrap(), bytes);
    assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), mtime);
    // Untrusted (stale / other boot): forgotten, nothing sent.
    for (boot, wall) in [
        (
            "b",
            SystemTime::now() + SAVED_FRESH + Duration::from_secs(1),
        ),
        ("other", SystemTime::now()),
    ] {
        let stub = StubServer::start(StubConfig::default()).unwrap();
        leftovers(&stub, &path, "b");
        let before = stub.received().len();
        let out = restore_pass(stub.port(), &path, boot, wall);
        assert!(matches!(out, RestoreSaved::Forgotten(_)), "{out:?}");
        thread::sleep(Duration::from_millis(50));
        assert_eq!(stub.received().len(), before, "{boot}: sent something");
        assert!(stub.controllers().iter().all(|c| c.active_mode == 0));
        assert!(!path.exists());
    }
    fs::remove_dir_all(dir).ok();
}

// ---------------------------------------------------------------------------
// Canvas C2: placements and identify.
// ---------------------------------------------------------------------------

use kwe_led_protocol::{Canvas, Layout, PartRange, Placement, encode_canvas_file};

/// Left half red, right half blue.
fn split_frame(path: &std::path::Path) -> SharedFrameWriter {
    let (w, h) = (32, 18);
    let mut writer = SharedFrameWriter::create(path, FrameSpec::new(w, h).unwrap()).unwrap();
    let mut px = Vec::with_capacity((w * h * 4) as usize);
    for _ in 0..h {
        for x in 0..w {
            let [r, g, b] = if x < w / 2 { [255, 0, 0] } else { [0, 0, 255] };
            px.extend_from_slice(&[b, g, r, 255]);
        }
    }
    writer.publish(&px).unwrap();
    writer
}

fn stub_id(stub: &StubServer, index: usize) -> String {
    let c = &stub.controllers()[index];
    device_id(&c.name, &c.vendor, &c.serial, &c.location)
}

fn placement(device: &str, zone: u32, name: &str, x: f32, w: f32) -> Placement {
    Placement {
        device: device.into(),
        zone,
        zone_name: name.into(),
        label: String::new(),
        first: 0,
        count: 0,
        x,
        y: 0.0,
        w,
        h: 1.0,
        rotation: 0,
        reverse: false,
        layout: Layout::Auto,
    }
}

fn write_canvas(path: &std::path::Path, placements: Vec<Placement>) {
    let bytes = encode_canvas_file(&Canvas {
        zone_names: Vec::new(),
        version: 1,
        placements,
    })
    .unwrap();
    fs::write(path, bytes).unwrap();
}

fn near(c: Rgb, want: Rgb, tol: u8) -> bool {
    c.r.abs_diff(want.r) <= tol && c.g.abs_diff(want.g) <= tol && c.b.abs_diff(want.b) <= tol
}

const RED: Rgb = Rgb::new(255, 0, 0);
const BLUE: Rgb = Rgb::new(0, 0, 255);
const WHITE: Rgb = Rgb::new(255, 255, 255);

/// A placed zone samples only its rect; a stale placement (renamed zone)
/// and unplaced zones keep the whole-frame mapping; an empty `zone_name`
/// matches by device + index; status `canvas` counts truthfully.
#[test]
fn placed_zones_follow_their_rect_and_stale_ones_fall_back() {
    let dir = temp_dir("canvas-rect");
    let frame = dir.join("f.bin");
    let _w = split_frame(&frame);
    let canvas = dir.join("c.json");
    let mut r = Rig::new(Mode::Ambient, Some(frame));
    let (kb, strip) = (stub_id(&r.stub, 0), stub_id(&r.stub, 1));
    write_canvas(
        &canvas,
        vec![
            // Keyboard "Keys" on the right half: every key blue.
            placement(&kb, 0, "Keys", 0.5, 0.5),
            // Strip zone 0 under a stale name: whole frame (red → blue).
            placement(&strip, 0, "Old name", 0.0, 0.5),
            // Strip zone 1 "Strip B" by wildcard name, left half: red.
            placement(&strip, 1, "", 0.0, 0.5),
            // A device that is not listed: stale.
            placement("0000000000000000", 0, "x", 0.0, 1.0),
        ],
    );
    r.e.set_canvas(r.now, Some(canvas.clone()));
    let st = r.e.status(r.now, 1);
    assert_eq!(
        (st.canvas.loaded, st.canvas.placements, st.canvas.stale),
        (true, 4, 0),
        "not connected yet: stale not evaluated"
    );
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]));
    thread::sleep(Duration::from_millis(100));
    let st = r.e.status(r.now, 2);
    assert_eq!(
        (st.canvas.loaded, st.canvas.placements, st.canvas.stale),
        (true, 4, 2)
    );
    assert_eq!(st.canvas.error, None);
    let c = r.stub.controllers();
    assert!(
        c[0].colors.iter().all(|k| near(*k, BLUE, 8)),
        "{:?}",
        c[0].colors
    );
    // Strip A (4 LEDs, whole frame): left two red, right two blue.
    let a = &c[1].colors[..4];
    assert!(near(a[0], RED, 8) && near(a[1], RED, 8), "{a:?}");
    assert!(near(a[2], BLUE, 8) && near(a[3], BLUE, 8), "{a:?}");
    // Strip B (3 LEDs) placed on the left half: all red.
    assert!(
        c[1].colors[4..].iter().all(|k| near(*k, RED, 8)),
        "{:?}",
        c[1].colors
    );
    fs::remove_dir_all(dir).ok();
}

/// An empty canvas, and a cleared one, produce byte-identical output to
/// no canvas at all, tick for tick.
#[test]
fn empty_or_cleared_canvas_is_byte_identical_to_none() {
    let dir = temp_dir("canvas-empty");
    let frame = dir.join("f.bin");
    let _w = split_frame(&frame);
    let empty = dir.join("empty.json");
    write_canvas(&empty, Vec::new());
    let run = |canvas: Option<&std::path::Path>, clear: bool| {
        let mut r = Rig::new(Mode::Ambient, Some(frame.clone()));
        if let Some(p) = canvas {
            r.e.set_canvas(r.now, Some(p.to_path_buf()));
            if clear {
                r.e.set_canvas(r.now, None);
            }
        }
        let mut seen = Vec::new();
        for k in 1..=40 {
            r.run_until(k as f32 * 0.1, |_, _, _| {});
            // Every colour array sent, by slot (sorted: HashMap order).
            let sent: std::collections::BTreeMap<_, _> =
                r.e.last_sent
                    .iter()
                    .map(|(slot, (_, v))| (slot.clone(), v.clone()))
                    .collect();
            seen.push(sent);
        }
        let st = r.e.status(r.now, 1).canvas;
        (seen, st)
    };
    let (none, st_none) = run(None, false);
    let (with_empty, st_empty) = run(Some(&empty), false);
    let (cleared, st_cleared) = run(Some(&empty), true);
    assert_eq!(none, with_empty);
    assert_eq!(none, cleared);
    assert!(!st_none.loaded && st_empty.loaded && !st_cleared.loaded);
    assert_eq!((st_empty.placements, st_empty.stale), (0, 0));
    fs::remove_dir_all(dir).ok();
}

/// A bad file keeps the previous canvas and reports the error; a good
/// reload clears the error; `None` returns to the whole-frame behaviour.
#[test]
fn bad_canvas_file_keeps_the_previous_one() {
    let dir = temp_dir("canvas-bad");
    let frame = dir.join("f.bin");
    let _w = split_frame(&frame);
    let canvas = dir.join("c.json");
    let mut r = Rig::new(Mode::Ambient, Some(frame));
    let kb = stub_id(&r.stub, 0);
    write_canvas(&canvas, vec![placement(&kb, 0, "Keys", 0.0, 0.5)]);
    r.e.set_canvas(r.now, Some(canvas.clone()));
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]));
    let all_red = |r: &Rig| {
        r.stub.controllers()[0]
            .colors
            .iter()
            .all(|k| near(*k, RED, 8))
    };
    thread::sleep(Duration::from_millis(100));
    assert!(all_red(&r));
    // Garbage on disk, then a missing file: kept, error reported.
    fs::write(&canvas, b"{not json").unwrap();
    r.e.set_canvas(r.now, Some(canvas.clone()));
    let st = r.e.status(r.now, 1).canvas;
    assert!(st.loaded && st.placements == 1, "{st:?}");
    assert!(
        st.error.as_deref().unwrap().starts_with("canvas JSON"),
        "{st:?}"
    );
    r.e.set_canvas(r.now, Some(dir.join("missing.json")));
    let st = r.e.status(r.now, 2).canvas;
    assert_eq!(st.error.as_deref(), Some("canvas file: not found"));
    r.run_until(4.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(all_red(&r), "previous canvas still in use");
    // Cleared: back to whole frame (left keys red, right keys blue).
    r.e.set_canvas(r.now, None);
    assert_eq!(r.e.status(r.now, 3).canvas, CanvasStatus::default());
    r.run_until(6.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    let k = r.stub.controllers()[0].colors.clone();
    assert!(near(k[0], RED, 8) && near(k[5], BLUE, 8), "{k:?}");
    fs::remove_dir_all(dir).ok();
}

/// While driving: the identified zone is white at the current brightness,
/// every other driven LED at 10 %; then normal output resumes. A second
/// identify replaces the first.
#[test]
fn identify_while_driving_lights_only_the_zone_then_resumes() {
    let dir = temp_dir("identify-drive");
    let frame = dir.join("f.bin");
    let _w = solid_frame(&frame, [255, 0, 0]);
    let mut r = Rig::new(Mode::Ambient, Some(frame));
    r.e.apply_config(ConfigPatch {
        brightness: Some(50),
        ..ConfigPatch::default()
    });
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]));
    let strip = stub_id(&r.stub, 1);
    assert!(r.e.identify(r.now, &strip, 1, PartRange::WHOLE, 1000));
    r.run_until(3.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    let half_white = Rgb::new(128, 128, 128);
    let c = r.stub.controllers();
    assert!(
        c[1].colors[4..].iter().all(|k| *k == half_white),
        "{:?}",
        c[1].colors
    );
    // Others: red at 50 % brightness × 10 %.
    let dim = Rgb::new(13, 0, 0);
    assert!(
        c[1].colors[..4].iter().all(|k| near(*k, dim, 1)),
        "{:?}",
        c[1].colors
    );
    assert!(
        c[0].colors.iter().all(|k| near(*k, dim, 1)),
        "{:?}",
        c[0].colors
    );
    assert_eq!(r.e.status(r.now, 1).driven_count, 2);
    // Replaced: zone 0 of the strip now.
    assert!(r.e.identify(r.now, &strip, 0, PartRange::WHOLE, 500));
    r.run_until(3.8, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    let c = r.stub.controllers();
    assert!(
        c[1].colors[..4].iter().all(|k| *k == half_white),
        "{:?}",
        c[1].colors
    );
    assert!(c[1].colors[4..].iter().all(|k| near(*k, dim, 1)));
    // Over: normal red at 50 % everywhere, never released meanwhile.
    r.run_until(4.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    let half_red = Rgb::new(128, 0, 0);
    for c in r.stub.controllers() {
        assert!(
            c.colors.iter().all(|k| near(*k, half_red, 2)),
            "{:?}",
            c.colors
        );
    }
    assert_eq!(r.count(1, packet_id::UPDATE_MODE), 0);
    fs::remove_dir_all(dir).ok();
}

/// Without a source the worker holds no device; an identify takes only
/// the target device for its duration and gives it back exactly as the
/// waiting state does (its own mode restored); the other device is never
/// touched. Ignored: unknown zone/device, disabled device, mode off, not
/// connected.
#[test]
fn identify_without_a_source_takes_only_the_target_and_gives_it_back() {
    let mut r = Rig::new(Mode::Spectrum, None);
    let strip = stub_id(&r.stub, 1);
    assert!(
        !r.e.identify(r.now, &strip, 0, PartRange::WHOLE, 1000),
        "not connected"
    );
    r.run_until(1.0, |_, _, _| {});
    assert_eq!(
        r.e.status(r.now, 1).reason.as_deref(),
        Some(WAITING_FOR_SOURCE)
    );
    assert!(
        !r.e.identify(r.now, &strip, 2, PartRange::WHOLE, 1000),
        "unknown zone"
    );
    assert!(
        !r.e.identify(r.now, "0123456789abcdef", 0, PartRange::WHOLE, 1000),
        "unknown device"
    );
    assert!(r.e.identify(r.now, &strip, 1, PartRange::WHOLE, 1000));
    r.run_until(1.5, |_, _, _| {});
    assert!(r.wait_modes(&[2, 0]), "{:?}", r.modes());
    thread::sleep(Duration::from_millis(100));
    let c = r.stub.controllers();
    assert!(
        c[1].colors[4..].iter().all(|k| *k == WHITE),
        "{:?}",
        c[1].colors
    );
    assert!(c[1].colors[..4].iter().all(|k| *k == Rgb::new(0, 0, 0)));
    let st = r.e.status(r.now, 2);
    assert_eq!((st.reason.clone(), st.driven_count), (None, 1));
    assert_eq!(r.count(0, packet_id::SET_CUSTOM_MODE), 0);
    // Over: the strip is given back to its own mode, keyboard untouched.
    r.run_until(2.5, |_, _, _| {});
    assert!(r.wait_modes(&[2, 2]), "{:?}", r.modes());
    let st = r.e.status(r.now, 3);
    assert_eq!(st.reason.as_deref(), Some(WAITING_FOR_SOURCE));
    assert_eq!(st.driven_count, 0);
    assert!(st.devices.iter().all(|d| !d.controlled));
    thread::sleep(Duration::from_millis(50));
    assert!(
        r.stub.received().iter().all(|p| p.dev_id != 0
            || ![packet_id::SET_CUSTOM_MODE, packet_id::UPDATE_LEDS].contains(&p.id)),
        "keyboard touched"
    );
    // Disabled device and mode off: ignored; mode off ends a running one.
    r.e.apply_config(ConfigPatch {
        disabled_devices: Some(vec![strip.clone()]),
        ..ConfigPatch::default()
    });
    assert!(!r.e.identify(r.now, &strip, 0, PartRange::WHOLE, 1000));
    r.e.apply_config(ConfigPatch {
        disabled_devices: Some(Vec::new()),
        ..ConfigPatch::default()
    });
    assert!(r.e.identify(r.now, &strip, 0, PartRange::WHOLE, 5000));
    r.e.apply_config(ConfigPatch {
        mode: Some(Mode::Off),
        ..ConfigPatch::default()
    });
    assert!(!r.e.identify(r.now, &strip, 0, PartRange::WHOLE, 1000));
    let takes = r.count(1, packet_id::SET_CUSTOM_MODE);
    r.run_until(3.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert_eq!(
        r.count(1, packet_id::SET_CUSTOM_MODE),
        takes,
        "off: no identify"
    );
    assert_eq!(r.modes(), vec![2, 2]);
}

/// An identify that ends while a source is present but inside the retake
/// interval still gives the device back (never left taken over).
#[test]
fn identify_ending_inside_the_retake_interval_releases() {
    let dir = temp_dir("identify-retake");
    let frame = dir.join("f.bin");
    let mut r = Rig::new(Mode::Ambient, Some(frame.clone()));
    r.run_until(1.0, |_, _, _| {});
    let strip = stub_id(&r.stub, 1);
    assert!(r.e.identify(r.now, &strip, 0, PartRange::WHOLE, 300));
    r.run_until(1.2, |_, _, _| {});
    assert!(r.wait_modes(&[2, 0]));
    // A frame appears during the identify: present, dwell not yet met.
    let _w = solid_frame(&frame, [0, 255, 0]);
    r.run_until(1.45, |_, _, _| {});
    assert!(
        r.wait_modes(&[2, 2]),
        "released at the end: {:?}",
        r.modes()
    );
    // Then taken over normally once the retake interval allows it.
    r.run_until(8.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]), "{:?}", r.modes());
    fs::remove_dir_all(dir).ok();
}

// ---------------------------------------------------------------------------
// Canvas parts: placements covering a labelled LED sub-range of a zone.
// ---------------------------------------------------------------------------

fn part(
    device: &str,
    zone: u32,
    name: &str,
    (first, count): (u32, u32),
    x: f32,
    w: f32,
) -> Placement {
    Placement {
        label: format!("part {first}"),
        first,
        count,
        ..placement(device, zone, name, x, w)
    }
}

/// Two parts of the keyboard's 6-LED "Keys" zone: LEDs 0–2 on the right
/// (blue) half, LEDs 3–5 on the left (red) half — each applies its rect
/// to its own LEDs only. On the strip, a part with `count` past the end
/// is clamped (LEDs 2–3 of "Strip A", left half), LEDs 0–1 stay unplaced
/// (whole-frame slices 0–1 of 4: red); a part starting past the end of
/// "Strip B" is stale and that zone stays unplaced.
#[test]
fn parts_of_one_zone_map_their_own_leds_and_the_rest_stays_unplaced() {
    let dir = temp_dir("canvas-parts");
    let frame = dir.join("f.bin");
    let _w = split_frame(&frame);
    let canvas = dir.join("c.json");
    let mut r = Rig::new(Mode::Ambient, Some(frame));
    let (kb, strip) = (stub_id(&r.stub, 0), stub_id(&r.stub, 1));
    write_canvas(
        &canvas,
        vec![
            part(&kb, 0, "Keys", (0, 3), 0.5, 0.5),
            part(&kb, 0, "Keys", (3, 0), 0.0, 0.5),
            part(&strip, 0, "Strip A", (2, 50), 0.0, 0.5),
            part(&strip, 1, "Strip B", (3, 1), 0.5, 0.5),
        ],
    );
    r.e.set_canvas(r.now, Some(canvas.clone()));
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]));
    thread::sleep(Duration::from_millis(100));
    let st = r.e.status(r.now, 2);
    assert_eq!((st.canvas.placements, st.canvas.stale), (4, 1));
    let c = r.stub.controllers();
    let k = &c[0].colors;
    assert!(k[..3].iter().all(|x| near(*x, BLUE, 8)), "{k:?}");
    assert!(k[3..].iter().all(|x| near(*x, RED, 8)), "{k:?}");
    let s = &c[1].colors;
    // Strip A: LEDs 0, 1 unplaced (slices 0, 1 of 4 of the frame: red);
    // LEDs 2, 3 placed on the left half: red too (unplaced would be blue).
    assert!(s[..4].iter().all(|x| near(*x, RED, 8)), "{s:?}");
    // Strip B unplaced (stale part): 3 whole-frame slices, red → blue.
    assert!(near(s[4], RED, 8) && near(s[6], BLUE, 8), "{s:?}");
    fs::remove_dir_all(dir).ok();
}

/// Whole-zone placements written with explicit `first: 0, count: 0` (and a
/// label) drive the devices byte-identically to the same placements
/// without part fields, tick for tick.
#[test]
fn whole_zone_parts_are_byte_identical_to_plain_placements() {
    let dir = temp_dir("canvas-whole-part");
    let frame = dir.join("f.bin");
    let _w = split_frame(&frame);
    let run = |labelled: bool| {
        let mut r = Rig::new(Mode::Ambient, Some(frame.clone()));
        let (kb, strip) = (stub_id(&r.stub, 0), stub_id(&r.stub, 1));
        let mut list = vec![
            placement(&kb, 0, "Keys", 0.5, 0.5),
            placement(&strip, 1, "", 0.0, 0.5),
        ];
        list[1].layout = Layout::Ring;
        if labelled {
            for p in &mut list {
                p.label = "whole".into();
            }
        }
        let path = dir.join(format!("c-{labelled}.json"));
        write_canvas(&path, list);
        r.e.set_canvas(r.now, Some(path));
        let mut seen = Vec::new();
        for k in 1..=30 {
            r.run_until(k as f32 * 0.1, |_, _, _| {});
            let sent: std::collections::BTreeMap<_, _> =
                r.e.last_sent
                    .iter()
                    .map(|(slot, (_, v))| (slot.clone(), v.clone()))
                    .collect();
            seen.push(sent);
        }
        seen
    };
    assert_eq!(run(false), run(true));
    fs::remove_dir_all(dir).ok();
}

/// Identify of one part lights only that LED range; a part range past the
/// zone's end is ignored like an unknown zone; a `count` past the end is
/// clamped.
#[test]
fn identify_of_a_part_lights_only_its_range() {
    let dir = temp_dir("identify-part");
    let frame = dir.join("f.bin");
    let _w = solid_frame(&frame, [255, 0, 0]);
    let mut r = Rig::new(Mode::Ambient, Some(frame));
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]));
    let kb = stub_id(&r.stub, 0);
    assert!(
        !r.e.identify(r.now, &kb, 0, PartRange::new(6, 1), 1000),
        "past the end"
    );
    assert!(r.e.identify(r.now, &kb, 0, PartRange::new(2, 3), 1000));
    r.run_until(3.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    let k = r.stub.controllers()[0].colors.clone();
    let dim = Rgb::new(26, 0, 0);
    assert!(k[2..5].iter().all(|x| *x == WHITE), "{k:?}");
    assert!([k[0], k[1], k[5]].iter().all(|x| near(*x, dim, 1)), "{k:?}");
    // Clamped: LEDs 4.. of the zone.
    assert!(r.e.identify(r.now, &kb, 0, PartRange::new(4, 99), 1000));
    r.run_until(3.8, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    let k = r.stub.controllers()[0].colors.clone();
    assert!(k[4..].iter().all(|x| *x == WHITE), "{k:?}");
    assert!(k[..4].iter().all(|x| near(*x, dim, 1)), "{k:?}");
    fs::remove_dir_all(dir).ok();
}

// ---------------------------------------------------------------------------
// Blackout (displays asleep).
// ---------------------------------------------------------------------------

fn blackout(e: &mut Engine, on: bool) {
    e.apply_config(ConfigPatch {
        blackout: Some(on),
        ..ConfigPatch::default()
    });
}

/// Blackout fades a driven ambient setup to black, keeps the devices (no
/// hand-back to the user's lighting), and wake resumes the wallpaper
/// colours without a new takeover.
#[test]
fn blackout_holds_black_and_wake_resumes_without_a_new_takeover() {
    let dir = temp_dir("blackout");
    let frame = dir.join("frame");
    let _writer = solid_frame(&frame, [255, 40, 40]);
    let mut r = Rig::new(Mode::Ambient, Some(frame));
    let original = r.modes();
    r.run_until(3.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(brightest(&r.stub) > 100, "lit before the blackout");
    let taken = r.modes();
    assert_ne!(taken, original, "devices are driven");
    let takes = r.count(0, packet_id::SET_CUSTOM_MODE);

    blackout(&mut r.e, true);
    r.run_until(7.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert_eq!(brightest(&r.stub), 0, "black while the displays sleep");
    assert_eq!(r.modes(), taken, "still controlled, not handed back");
    let st = r.e.status(r.now, 0);
    assert_eq!(st.state, State::Active);
    assert_eq!(st.reason.as_deref(), Some(DISPLAY_OFF));
    // Settled: the tick rate drops to keepalives.
    assert_eq!(r.e.next_tick(r.now), r.now + OFF_TICK);

    blackout(&mut r.e, false);
    r.run_until(10.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(brightest(&r.stub) > 100, "lit again after wake");
    assert_eq!(r.count(0, packet_id::SET_CUSTOM_MODE), takes, "no retake");
    assert_eq!(r.e.status(r.now, 0).reason, None);
    let _ = fs::remove_dir_all(dir);
}

/// Blackout needs no source: it takes the devices at once and holds black;
/// ending it without a source gives them back.
#[test]
fn blackout_without_a_source_takes_then_gives_back() {
    let mut r = Rig::new(Mode::Ambient, None);
    let original = r.modes();
    r.run_until(1.0, |_, _, _| {});
    assert_eq!(
        r.settled_modes(),
        original,
        "nothing taken without a source"
    );

    blackout(&mut r.e, true);
    r.run_until(2.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert_ne!(r.modes(), original, "taken for the blackout");
    assert_eq!(brightest(&r.stub), 0);

    blackout(&mut r.e, false);
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&original), "given back after wake");
}

/// Mode `off` means "leave my lighting alone": a blackout takes nothing.
#[test]
fn blackout_in_mode_off_leaves_the_devices_alone() {
    let mut r = Rig::new(Mode::Off, None);
    let original = r.modes();
    blackout(&mut r.e, true);
    r.run_until(2.0, |_, _, _| {});
    assert_eq!(r.settled_modes(), original);
    assert_eq!(r.count(0, packet_id::SET_CUSTOM_MODE), 0);
    assert_eq!(r.e.status(r.now, 0).state, State::Off);
}

// ---------------------------------------------------------------------------
// White hold (`led_config.white_devices`)
// ---------------------------------------------------------------------------

fn hold(e: &mut Engine, ids: &[&str]) {
    e.apply_config(ConfigPatch {
        white_devices: Some(ids.iter().map(|s| (*s).to_string()).collect()),
        ..ConfigPatch::default()
    });
}

fn all_white(stub: &StubServer, index: usize) -> bool {
    let c = &stub.controllers()[index];
    !c.colors.is_empty() && c.colors.iter().all(|k| *k == WHITE)
}

/// A held device leaves the sink while the rest keeps following the
/// wallpaper: white is sent once, it is no longer controlled, and neither
/// mode `off`, a blackout nor the stop restore touches it again.
#[test]
fn white_hold_takes_a_driven_device_out_and_nothing_gives_it_back() {
    let dir = temp_dir("white-hold");
    let frame = dir.join("frame");
    let saved = dir.join("saved.json");
    let _writer = solid_frame(&frame, [255, 40, 40]);
    let mut r = Rig::new(Mode::Ambient, Some(frame)).adopt(&saved);
    let strip = stub_id(&r.stub, 1);
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]), "both driven: {:?}", r.modes());
    assert_eq!(load(&saved).entries.len(), 2);

    hold(&mut r.e, &[&strip]);
    r.run_until(3.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(
        all_white(&r.stub, 1),
        "{:?}",
        r.stub.controllers()[1].colors
    );
    assert!(!all_white(&r.stub, 0), "the keyboard keeps the wallpaper");
    let st = r.e.status(r.now, 0);
    assert_eq!((st.state, st.reason.clone()), (State::Active, None));
    assert_eq!(st.driven_count, 1);
    assert!(st.devices[1].white && !st.devices[1].controlled);
    assert!(!st.devices[0].white && st.devices[0].controlled);
    let held = load(&saved).entries;
    assert_eq!(held.len(), 1, "the held device is no longer remembered");
    assert_eq!(held[0].key.name, r.stub.controllers()[0].name);

    // Sent once: no keepalive, no re-take while the hold lasts.
    let sent = (
        r.count(1, packet_id::UPDATE_LEDS),
        r.count(1, packet_id::SET_CUSTOM_MODE),
    );
    blackout(&mut r.e, true);
    r.run_until(7.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(all_white(&r.stub, 1), "white through the blackout");
    assert_eq!(
        r.stub.controllers()[0]
            .colors
            .iter()
            .map(|k| k.r.max(k.g).max(k.b))
            .max(),
        Some(0),
        "the keyboard is black"
    );
    blackout(&mut r.e, false);
    r.e.apply_config(ConfigPatch {
        mode: Some(Mode::Off),
        ..ConfigPatch::default()
    });
    r.run_until(9.0, |_, _, _| {});
    assert!(
        r.wait_modes(&[2, 0]),
        "keyboard given back: {:?}",
        r.modes()
    );
    assert!(all_white(&r.stub, 1));
    assert!(r.e.status(r.now, 0).devices[1].white);
    assert_eq!(
        (
            r.count(1, packet_id::UPDATE_LEDS),
            r.count(1, packet_id::SET_CUSTOM_MODE),
        ),
        sent
    );
    let stub = r.stub;
    let outcome = r.e.into_restore_parts().restore();
    assert_eq!((outcome.restored, outcome.failed), (0, 0), "{outcome:?}");
    thread::sleep(Duration::from_millis(100));
    assert_eq!(stub.controllers()[1].active_mode, 0);
    assert!(all_white(&stub, 1), "still white after the worker stopped");
    let _ = fs::remove_dir_all(dir);
}

/// The hold needs no source and no mode: a worker started in mode `off`
/// with the device listed sets it white and touches nothing else. A
/// disabled device is not touched even when listed.
#[test]
fn white_hold_applies_in_mode_off_and_disabled_wins() {
    let mut r = Rig::new(Mode::Off, None);
    let (kbd, strip) = (stub_id(&r.stub, 0), stub_id(&r.stub, 1));
    r.e.apply_config(ConfigPatch {
        white_devices: Some(vec![kbd.clone(), strip.clone()]),
        disabled_devices: Some(vec![kbd.clone()]),
        ..ConfigPatch::default()
    });
    r.run_until(2.5, |_, _, _| {});
    assert!(r.wait_modes(&[2, 0]), "{:?}", r.modes());
    thread::sleep(Duration::from_millis(100));
    assert!(all_white(&r.stub, 1));
    assert_eq!(r.e.status(r.now, 0).state, State::Off);
    assert!(
        r.stub.received().iter().all(|p| p.dev_id != 0
            || ![packet_id::SET_CUSTOM_MODE, packet_id::UPDATE_LEDS].contains(&p.id)),
        "disabled keyboard touched"
    );
    assert_eq!(r.count(1, packet_id::UPDATE_LEDS), 1);
    // Enabled again while still listed: now it is held too.
    r.e.apply_config(ConfigPatch {
        disabled_devices: Some(Vec::new()),
        ..ConfigPatch::default()
    });
    r.run_until(4.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]), "{:?}", r.modes());
    thread::sleep(Duration::from_millis(100));
    assert!(all_white(&r.stub, 0));
}

/// Ending the hold puts the device back into the sink promptly, and white
/// is now its own lighting: the next release restores white, not the mode
/// it had before the hold.
#[test]
fn ending_a_white_hold_rejoins_and_white_is_what_a_release_restores() {
    let dir = temp_dir("white-rejoin");
    let frame = dir.join("frame");
    let _writer = solid_frame(&frame, [255, 40, 40]);
    let mut r = Rig::new(Mode::Ambient, Some(frame));
    let strip = stub_id(&r.stub, 1);
    hold(&mut r.e, &[&strip]);
    r.run_until(3.0, |_, _, _| {});
    assert!(r.wait_modes(&[0, 0]), "{:?}", r.modes());
    thread::sleep(Duration::from_millis(100));
    assert!(all_white(&r.stub, 1) && !all_white(&r.stub, 0));
    assert_eq!(r.e.status(r.now, 0).driven_count, 1);

    hold(&mut r.e, &[]);
    r.run_until(4.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(!all_white(&r.stub, 1), "follows the wallpaper again");
    let st = r.e.status(r.now, 0);
    assert_eq!(st.driven_count, 2);
    assert!(!st.devices[1].white && st.devices[1].controlled);

    r.e.apply_config(ConfigPatch {
        mode: Some(Mode::Off),
        ..ConfigPatch::default()
    });
    r.run_until(6.0, |_, _, _| {});
    assert!(r.wait_modes(&[2, 0]), "{:?}", r.modes());
    thread::sleep(Duration::from_millis(100));
    assert!(
        all_white(&r.stub, 1),
        "{:?}",
        r.stub.controllers()[1].colors
    );
    let _ = fs::remove_dir_all(dir);
}

/// A lost connection sends white again once the server is back (the hold
/// is per connection), still exactly once.
#[test]
fn white_hold_is_sent_again_after_a_reconnect() {
    let mut r = Rig::new(Mode::Off, None);
    let strip = stub_id(&r.stub, 1);
    hold(&mut r.e, &[&strip]);
    r.run_until(1.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert_eq!(r.count(1, packet_id::UPDATE_LEDS), 1);
    // A re-enumeration answered with garbage drops the connection.
    r.stub.set_fault(kwe_openrgb::stub::Fault::BadMagic);
    r.stub.notify_device_list_updated();
    r.run_until(3.0, |_, _, _| {});
    assert!(!r.e.is_connected());
    r.stub.set_fault(kwe_openrgb::stub::Fault::None);
    r.run_until(6.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(r.e.is_connected());
    assert_eq!(r.count(1, packet_id::UPDATE_LEDS), 2);
    assert!(all_white(&r.stub, 1));
}

/// A new colour temperature reaches the devices already held, once.
#[test]
fn white_hold_follows_a_temperature_change() {
    let mut r = Rig::new(Mode::Off, None);
    let strip = stub_id(&r.stub, 1);
    hold(&mut r.e, &[&strip]);
    r.run_until(1.5, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    assert!(all_white(&r.stub, 1), "neutral by default");
    r.e.apply_config(ConfigPatch {
        white_temperature: Some(2700),
        ..ConfigPatch::default()
    });
    r.run_until(3.0, |_, _, _| {});
    thread::sleep(Duration::from_millis(100));
    let warm = crate::color::white_at(2700).to_rgb();
    let colors = r.stub.controllers()[1].colors.clone();
    assert!(colors.iter().all(|k| *k == warm), "{colors:?}");
    assert!(r.e.status(r.now, 0).devices[1].white);
    assert_eq!(r.count(1, packet_id::UPDATE_LEDS), 2);
}

/// Full brightness: the listed device shows the wallpaper's hue at full
/// output whatever the brightness cap, the others keep the cap, and a
/// blackout still turns it off.
#[test]
fn full_brightness_raises_only_the_listed_device_and_keeps_the_hue() {
    let dir = temp_dir("full-brightness");
    let frame = dir.join("frame");
    let _writer = solid_frame(&frame, [80, 40, 0]);
    for mode in [Mode::Ambient, Mode::AmbientPulse] {
        let mut r = Rig::new(mode, Some(frame.clone()));
        let strip = stub_id(&r.stub, 1);
        r.e.apply_config(ConfigPatch {
            brightness: Some(50),
            full_brightness_devices: Some(vec![strip]),
            ..ConfigPatch::default()
        });
        r.run_until(4.0, |_, _, _| {});
        thread::sleep(Duration::from_millis(100));
        let near = |a: u8, b: u8| a.abs_diff(b) <= 3;
        let c = r.stub.controllers();
        assert!(
            c[1].colors
                .iter()
                .all(|k| k.r == 255 && near(k.g, 128) && k.b == 0),
            "{mode:?}: {:?}",
            c[1].colors
        );
        assert!(
            c[0].colors.iter().all(|k| k.r <= 43),
            "{mode:?}: the keyboard keeps the cap: {:?}",
            c[0].colors
        );
        blackout(&mut r.e, true);
        r.run_until(8.0, |_, _, _| {});
        thread::sleep(Duration::from_millis(100));
        let c = r.stub.controllers();
        assert!(c[1].colors.iter().all(|k| *k == Rgb::default()), "{mode:?}");
    }
    let _ = fs::remove_dir_all(dir);
}
