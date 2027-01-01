// SPDX-License-Identifier: GPL-3.0-or-later
//! `kwe-led-worker` binary. Contract: `docs/LED_PROTOCOL_V1.md`.
//!
//! Exit codes: 0 normal stop (SIGTERM/SIGINT, `led_stop`, stdin EOF,
//! `--duration-s`); 2 usage. `--probe`: 0 reachable, 3 server absent,
//! 1 other error, 2 usage. `--restore-saved`: always 0 (2 usage).

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use clap::Parser;
use kwe_led_protocol::{Mode, is_device_id, validate_frame_path};
use kwe_led_worker::engine::{
    Engine, EngineConfig, MIN_RETAKE, SAVED_FRESH, SILENCE_RELEASE, Settings, TAKEOVER_DWELL,
    device_info, restore_saved,
};
use kwe_led_worker::log::LogLimiter;
use kwe_led_worker::runtime::{Outbox, RunOptions, Shared, read_lines, run};
use kwe_openrgb::{Client, ClientConfig, Error, PROTOCOL_MAX, PROTOCOL_MIN};
use serde_json::{Value, json};

static TERMINATED: AtomicBool = AtomicBool::new(false);

const PROBE_MAX_OUTPUT_BYTES: usize = 64 * 1024;
/// `--probe` enumeration budget: with the 250 ms connect and the default
/// 1 s `--timeout-ms` for the version exchange, the probe ends within
/// ≈ 3.3 s even against a stalling server — inside `kwe diagnose`'s 5 s.
const PROBE_ENUMERATE_BUDGET: Duration = Duration::from_secs(2);

#[derive(Debug, Parser)]
#[command(
    version,
    about = "OpenRGB LED sync worker for kwe-daemon (loopback SDK only)"
)]
struct Args {
    /// OpenRGB SDK port on 127.0.0.1 (the address is not configurable).
    #[arg(long, default_value_t = kwe_openrgb::DEFAULT_PORT, value_parser = clap::value_parser!(u16).range(1..))]
    port: u16,
    /// Print one JSON line (reachability, protocol, device inventory) and
    /// exit. Read-only.
    #[arg(long)]
    probe: bool,
    /// Initial mode: off | ambient | spectrum | ambient+pulse.
    #[arg(long, default_value = "ambient", value_parser = parse_mode)]
    mode: Mode,
    /// Initial global brightness cap, percent.
    #[arg(long, default_value_t = 100, value_parser = clap::value_parser!(u8).range(0..=100))]
    brightness: u8,
    /// Initial LED update rate (hard maximum 20).
    #[arg(long, default_value_t = 10, value_parser = clap::value_parser!(u8).range(1..=20))]
    rate_hz: u8,
    /// Initial frame file (absolute path).
    #[arg(long, value_parser = parse_frame)]
    frame: Option<PathBuf>,
    /// Initially disabled device id (16 hex digits); repeatable.
    #[arg(long = "disable-device", value_parser = parse_device_id)]
    disable_device: Vec<String>,
    /// Device id held at steady white from the start (16 hex digits);
    /// repeatable, at most 32.
    #[arg(long = "white-device", value_parser = parse_device_id)]
    white_device: Vec<String>,
    /// Colour temperature of the white hold in kelvin (6500 = neutral).
    #[arg(
        long,
        default_value_t = kwe_led_protocol::WHITE_TEMPERATURE_DEFAULT_K,
        value_parser = clap::value_parser!(u16).range(
            kwe_led_protocol::WHITE_TEMPERATURE_MIN_K as i64
                ..=kwe_led_protocol::WHITE_TEMPERATURE_MAX_K as i64
        )
    )]
    white_temperature: u16,
    /// Device id that follows the source at full brightness (16 hex
    /// digits); repeatable, at most 32.
    #[arg(long = "full-brightness-device", value_parser = parse_device_id)]
    full_brightness_device: Vec<String>,
    /// Start in blackout (displays asleep): hold every enabled device at
    /// black until a `led_config` line clears it.
    #[arg(long)]
    blackout: bool,
    /// Development: stdin EOF does not stop the worker.
    #[arg(long)]
    standalone: bool,
    /// Development: generate audio bands internally (2 Hz bass pulse and a
    /// sweeping peak) instead of waiting for `audio_bands` lines.
    #[arg(long)]
    synthetic_audio: bool,
    /// Stop (and restore) after this many seconds.
    #[arg(long, value_parser = clap::value_parser!(u64).range(1..=3600))]
    duration_s: Option<u64>,
    /// First re-probe delay after the server was absent (doubles per miss).
    #[arg(long, default_value_t = 1000, hide = true, value_parser = clap::value_parser!(u64).range(50..=60_000))]
    backoff_min_ms: u64,
    /// Re-probe delay cap.
    #[arg(long, default_value_t = 60_000, hide = true, value_parser = clap::value_parser!(u64).range(50..=60_000))]
    backoff_max_ms: u64,
    /// Tests: a source must be present this long before takeover.
    #[arg(long, default_value_t = TAKEOVER_DWELL.as_millis() as u64, hide = true, value_parser = clap::value_parser!(u64).range(0..=60_000))]
    takeover_dwell_ms: u64,
    /// Tests: minimum time between a release and the next takeover.
    #[arg(long, default_value_t = MIN_RETAKE.as_millis() as u64, hide = true, value_parser = clap::value_parser!(u64).range(0..=60_000))]
    min_retake_ms: u64,
    /// Tests: sustained silence after which spectrum releases.
    #[arg(long, default_value_t = SILENCE_RELEASE.as_millis() as u64, hide = true, value_parser = clap::value_parser!(u64).range(100..=60_000))]
    silence_release_ms: u64,
    /// `--probe` I/O timeout (the whole probe is additionally bounded by a
    /// 2 s enumeration budget).
    #[arg(long, default_value_t = 1000, value_parser = clap::value_parser!(u64).range(1..=30_000))]
    timeout_ms: u64,
    /// Persist the devices' previous modes here (absolute path; written
    /// before a device is taken over, removed once all are restored) so a
    /// worker that died without restoring is cleaned up by the next one.
    /// Without it, remembered modes live in memory only.
    #[arg(long, value_parser = parse_frame)]
    saved_modes: Option<PathBuf>,
    /// One bounded restore-only pass over `--saved-modes` (same boot and
    /// freshness rules as adoption), then exit 0 within ≈ 2.5 s. Never
    /// takes a device over; a quiet no-op without a file or a server. Run
    /// by the daemon after a worker died uncleanly and none will follow.
    #[arg(long, requires = "saved_modes")]
    restore_saved: bool,
}

fn parse_mode(text: &str) -> Result<Mode, String> {
    Mode::parse(text).ok_or_else(|| "expected off | ambient | spectrum | ambient+pulse".into())
}

fn parse_frame(text: &str) -> Result<PathBuf, String> {
    validate_frame_path(text).map_err(|e| e.to_string())
}

fn parse_device_id(text: &str) -> Result<String, String> {
    if is_device_id(text) {
        Ok(text.to_string())
    } else {
        Err("device id must be 16 lowercase hex digits".into())
    }
}

fn probe(args: &Args) -> i32 {
    let config = ClientConfig {
        port: args.port,
        client_name: "KDE Wallpaper Engine LED probe".into(),
        connect_timeout: Duration::from_millis(250),
        io_timeout: Duration::from_millis(args.timeout_ms),
        enumerate_budget: PROBE_ENUMERATE_BUDGET.min(Duration::from_millis(args.timeout_ms * 2)),
    };
    let mut out = json!({
        "version": kwe_led_protocol::VERSION,
        "type": "led_probe",
        "port": args.port,
        "client_protocol": {"min": PROTOCOL_MIN, "max": PROTOCOL_MAX},
    });
    let code = match Client::connect(&config) {
        Err(e @ Error::ServerAbsent { .. }) => {
            out["status"] = json!("server_absent");
            out["reachable"] = json!(false);
            out["error"] = json!(e.to_string());
            3
        }
        Err(e) => {
            out["status"] = json!("error");
            out["reachable"] = json!(true);
            out["reason"] = json!(kwe_led_worker::engine::error_reason(&e));
            out["error"] = json!(e.to_string());
            1
        }
        Ok(mut client) => {
            out["reachable"] = json!(true);
            out["server_protocol"] = json!(client.server_protocol_version());
            out["negotiated_protocol"] = json!(client.protocol_version());
            match client.refresh() {
                Err(e) => {
                    out["status"] = json!("error");
                    out["reason"] = json!(kwe_led_worker::engine::error_reason(&e));
                    out["error"] = json!(e.to_string());
                    1
                }
                Ok(list) => {
                    out["status"] = json!("ok");
                    out["device_count"] = json!(list.len());
                    let devices: Vec<Value> = list
                        .iter()
                        .take(kwe_led_protocol::MAX_STATUS_DEVICES)
                        .filter_map(|c| serde_json::to_value(device_info(c, true, false)).ok())
                        .collect();
                    out["devices"] = Value::Array(devices);
                    0
                }
            }
        }
    };
    let mut line = out.to_string();
    if line.len() > PROBE_MAX_OUTPUT_BYTES {
        out["devices"] = json!([]);
        out["devices_truncated"] = json!(true);
        line = out.to_string();
    }
    println!("{line}");
    code
}

fn main() {
    let args = match Args::try_parse() {
        Ok(a) => a,
        Err(e) => {
            let _ = e.print();
            std::process::exit(if e.use_stderr() { 2 } else { 0 });
        }
    };
    if args.backoff_max_ms < args.backoff_min_ms {
        eprintln!("--backoff-max-ms must be >= --backoff-min-ms");
        std::process::exit(2);
    }
    if args.white_device.len() > kwe_led_protocol::MAX_WHITE_DEVICES {
        eprintln!(
            "--white-device may be given at most {} times",
            kwe_led_protocol::MAX_WHITE_DEVICES
        );
        std::process::exit(2);
    }
    if args.full_brightness_device.len() > kwe_led_protocol::MAX_WHITE_DEVICES {
        eprintln!(
            "--full-brightness-device may be given at most {} times",
            kwe_led_protocol::MAX_WHITE_DEVICES
        );
        std::process::exit(2);
    }
    if args.probe {
        std::process::exit(probe(&args));
    }
    if args.restore_saved {
        let now = Instant::now();
        let mut log = LogLimiter::new(now);
        let path = args.saved_modes.clone().unwrap_or_default();
        restore_saved(
            path,
            EngineConfig::with_port(args.port).client,
            SAVED_FRESH,
            std::time::SystemTime::now(),
            kwe_led_worker::saved::current_boot_id(),
            &mut log,
        );
        std::process::exit(0);
    }

    // Termination signals are handled by a dedicated thread (`sigwait`), so
    // the main loop can sleep until its next deadline — up to a minute
    // while OpenRGB is absent — and still react to SIGTERM at once.
    // SAFETY: plain libc calls on a local, zero-initialised sigset_t, made
    // before any other thread exists, so every thread inherits the mask.
    // This is the crate's only unsafe code (std offers no signal API).
    let mut signals: libc::sigset_t = unsafe { std::mem::zeroed() };
    let masked = unsafe {
        libc::sigemptyset(&mut signals) == 0
            && libc::sigaddset(&mut signals, libc::SIGTERM) == 0
            && libc::sigaddset(&mut signals, libc::SIGINT) == 0
            && libc::pthread_sigmask(libc::SIG_BLOCK, &signals, std::ptr::null_mut()) == 0
    };
    if !masked {
        eprintln!("event=led.fatal detail=signal_mask");
        std::process::exit(1);
    }

    let now = Instant::now();
    let mut cfg = EngineConfig::with_port(args.port);
    cfg.backoff_min = Duration::from_millis(args.backoff_min_ms);
    cfg.backoff_max = Duration::from_millis(args.backoff_max_ms);
    cfg.timings.takeover_dwell = Duration::from_millis(args.takeover_dwell_ms);
    cfg.timings.min_retake = Duration::from_millis(args.min_retake_ms);
    cfg.timings.silence_release = Duration::from_millis(args.silence_release_ms);
    let settings = Settings {
        mode: args.mode,
        brightness: args.brightness,
        rate_hz: args.rate_hz,
        disabled: args.disable_device.iter().cloned().collect(),
        blackout: args.blackout,
        white: args.white_device.iter().cloned().collect(),
        white_temperature: args.white_temperature,
        full_brightness: args.full_brightness_device.iter().cloned().collect(),
    };
    let mut engine = Engine::new(cfg, settings, args.frame.clone(), now, LogLimiter::new(now));
    if let Some(path) = args.saved_modes.clone() {
        engine = engine.with_saved_modes(path, now);
    }

    let shared = Shared::new();
    let signal_shared = Arc::clone(&shared);
    if std::thread::Builder::new()
        .name("kwe-led-signal".into())
        .spawn(move || {
            loop {
                let mut signal: libc::c_int = 0;
                // SAFETY: `signals` is a valid, initialised set blocked in
                // every thread; sigwait only writes the signal number.
                if unsafe { libc::sigwait(&signals, &mut signal) } != 0 {
                    eprintln!("event=led.fatal detail=sigwait");
                    break;
                }
                TERMINATED.store(true, Ordering::Release);
                signal_shared.terminate();
            }
        })
        .is_err()
    {
        eprintln!("event=led.fatal detail=signal_thread");
        std::process::exit(1);
    }
    let reader_shared = Arc::clone(&shared);
    if std::thread::Builder::new()
        .name("kwe-led-stdin".into())
        .spawn(move || read_lines(std::io::stdin().lock(), &reader_shared))
        .is_err()
    {
        eprintln!("event=led.fatal detail=stdin_thread");
        std::process::exit(1);
    }
    let outbox = Outbox::start(std::io::stdout());
    run(
        engine,
        shared,
        outbox,
        &TERMINATED,
        RunOptions {
            standalone: args.standalone,
            synthetic_audio: args.synthetic_audio,
            duration: args.duration_s.map(Duration::from_secs),
        },
    );
    std::process::exit(0);
}
