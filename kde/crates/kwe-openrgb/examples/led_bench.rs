// SPDX-License-Identifier: GPL-3.0-or-later
//! Back end of the LED check window (`scripts/led-check.sh`, GUI in
//! `scripts/led_check_gui.py`): keeps one OpenRGB device under per-LED
//! control and lights / resizes its zones on request.
//!
//!   cargo run -p kwe-openrgb --example led_bench -- [--name TEXT]
//!       [--device N] [--level 1..255] [--port N] [--timeout-ms N]
//!
//! stdin, one JSON object per line:
//!   {"cmd":"lit","zone":N,"on":true|false}   light / darken one zone
//!   {"cmd":"all","on":true|false}            every zone
//!   {"cmd":"size","zone":N,"leds":M}         set a resizable zone's size
//!   {"cmd":"level","value":1..255}           brightness of the pattern
//!   {"cmd":"revert"}                         sizes back to the start values
//!   {"cmd":"quit"}                           (also: stdin EOF, SIGINT/TERM)
//! stdout, one JSON object per line:
//!   {"event":"ready","device":"..","level":N,"zones":[..]}
//!   {"event":"state","zones":[{"index","name","leds","min","max","on"}]}
//!   {"event":"error","text":".."}            (the session continues)
//!   {"event":"bye","restored":true|false}
//!
//! A lit zone is white with its FIRST LED red and its LAST LED green, so a
//! size larger than the real chain is visible at once: the green end is
//! missing. Every frame is one whole-device update (the packet LED sync
//! uses). The device's previous mode is restored on exit; zone sizes stay
//! as set (that is the point) unless `revert` was sent.
//!
//! Exit: 0 done, 1 error, 2 usage, 3 server absent.

use std::io::BufRead;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{RecvTimeoutError, channel};
use std::time::Duration;

use kwe_openrgb::{Client, ClientConfig, ControllerId, DeviceKey, Error, Rgb};
use serde_json::{Value, json};

static INTERRUPTED: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: libc::c_int) {
    INTERRUPTED.store(true, Ordering::SeqCst);
}

struct Args {
    port: u16,
    timeout_ms: u64,
    name: Option<String>,
    device: Option<u32>,
    level: u8,
}

fn parse_args() -> Result<Args, String> {
    let mut args = Args {
        port: kwe_openrgb::DEFAULT_PORT,
        timeout_ms: 5000,
        name: None,
        device: None,
        level: 64,
    };
    let mut it = std::env::args().skip(1);
    while let Some(flag) = it.next() {
        let mut num = |lo: u64, hi: u64| -> Result<u64, String> {
            it.next()
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|v| (lo..=hi).contains(v))
                .ok_or(format!("{flag} needs a number in {lo}..={hi}"))
        };
        match flag.as_str() {
            "--port" => args.port = num(1, 65535)? as u16,
            "--timeout-ms" => args.timeout_ms = num(1, 30_000)?,
            "--device" => args.device = Some(num(0, 127)? as u32),
            "--level" => args.level = num(1, 255)? as u8,
            "--name" => {
                args.name = Some(
                    it.next()
                        .filter(|v| !v.is_empty())
                        .ok_or("--name needs a value")?
                        .to_lowercase(),
                )
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }
    Ok(args)
}

fn emit(value: Value) {
    println!("{value}");
}

fn error(text: impl std::fmt::Display) {
    emit(json!({"event": "error", "text": text.to_string()}));
}

struct Bench {
    client: Client,
    id: ControllerId,
    key: DeviceKey,
    occurrence: u32,
    level: u8,
    /// Per zone: lit?
    on: Vec<bool>,
    /// Zone sizes when the session started.
    original: Vec<u32>,
}

impl Bench {
    /// Re-finds the device after the server re-listed its devices.
    fn relocate(&mut self) -> Result<(), Error> {
        self.client.refresh()?;
        self.id = self
            .client
            .find(&self.key, self.occurrence)
            .ok_or(Error::DeviceGone)?;
        Ok(())
    }

    /// Runs `op`, answering one device-list change with a re-enumeration.
    fn retry<T>(
        &mut self,
        op: impl Fn(&mut Client, ControllerId) -> Result<T, Error>,
    ) -> Result<T, Error> {
        match op(&mut self.client, self.id) {
            Err(Error::DeviceListChanged) => {
                self.relocate()?;
                op(&mut self.client, self.id)
            }
            other => other,
        }
    }

    fn zone_sizes(&self) -> Vec<u32> {
        self.client
            .controller(self.id)
            .map(|c| c.zones.iter().map(|z| z.leds_count).collect())
            .unwrap_or_default()
    }

    /// The whole-device frame: lit zones white, first LED red, last green;
    /// `hide` blanks LEDs `from..` of one zone (used just before a shrink).
    fn frame(&self, hide: Option<(usize, u32)>) -> Vec<Rgb> {
        let Some(controller) = self.client.controller(self.id) else {
            return Vec::new();
        };
        let l = self.level;
        let mut all = vec![Rgb::default(); controller.leds.len()];
        for (i, zone) in controller.zones.iter().enumerate() {
            let n = zone.leds_count as usize;
            let Some(offset) = controller.zone_led_offset(i) else {
                continue;
            };
            let Some(slot) = all.get_mut(offset..offset + n) else {
                continue;
            };
            if !self.on.get(i).copied().unwrap_or(false) || n == 0 {
                continue;
            }
            let shown = match hide {
                Some((z, from)) if z == i => (from as usize).min(n),
                _ => n,
            };
            slot[..shown].fill(Rgb::new(l, l, l));
            if shown > 1 {
                slot[0] = Rgb::new(l, 0, 0);
            }
            if shown > 0 {
                slot[shown - 1] = Rgb::new(0, l, 0);
            }
        }
        all
    }

    fn paint(&mut self, hide: Option<(usize, u32)>) -> Result<(), Error> {
        let colors = self.frame(hide);
        match self.client.update_leds(self.id, &colors) {
            Err(Error::DeviceListChanged) => {
                self.relocate()?;
                let colors = self.frame(hide);
                self.client.update_leds(self.id, &colors)
            }
            other => other,
        }
    }

    fn resize(&mut self, zone: usize, leds: u32) -> Result<(), Error> {
        let (min, max, now) = self
            .client
            .controller(self.id)
            .and_then(|c| c.zones.get(zone))
            .map(|z| (z.leds_min, z.leds_max, z.leds_count))
            .ok_or(Error::InvalidArgument("zone index out of range"))?;
        let leds = leds.clamp(min, max);
        if leds < now {
            // LEDs past the new end would keep their last colour: darken
            // them while the zone still reaches them.
            self.paint(Some((zone, leds)))?;
            std::thread::sleep(Duration::from_millis(40));
        }
        self.id = self.retry(|c, id| c.resize_zone(id, zone, leds))?;
        Ok(())
    }

    /// Darkens LEDs beyond each resizable zone's current size (grow to the
    /// maximum, paint black, shrink back). Best effort.
    fn darken_far_leds(&mut self) {
        let zones: Vec<(usize, u32, u32)> = self
            .client
            .controller(self.id)
            .map(|c| {
                c.zones
                    .iter()
                    .enumerate()
                    .filter(|(_, z)| z.leds_min < z.leds_max)
                    .map(|(i, z)| (i, z.leds_count, z.leds_max))
                    .collect()
            })
            .unwrap_or_default();
        for (zone, before, max) in zones {
            if INTERRUPTED.load(Ordering::SeqCst) {
                return;
            }
            let done = self.grow_and_blank(zone, max);
            let back = self
                .retry(|c, id| c.resize_zone(id, zone, before))
                .map(|id| self.id = id);
            if let Err(e) = done.and(back) {
                error(format!("could not darken the far LEDs of zone {zone}: {e}"));
                return;
            }
        }
    }

    fn grow_and_blank(&mut self, zone: usize, max: u32) -> Result<(), Error> {
        self.id = self.retry(|c, id| c.resize_zone(id, zone, max))?;
        self.paint(None)?;
        std::thread::sleep(Duration::from_millis(40));
        Ok(())
    }

    fn state(&self, event: &str) -> Value {
        let zones: Vec<Value> = self
            .client
            .controller(self.id)
            .map(|c| {
                c.zones
                    .iter()
                    .enumerate()
                    .map(|(i, z)| {
                        json!({
                            "index": i, "name": z.name, "leds": z.leds_count,
                            "min": z.leds_min, "max": z.leds_max,
                            "start": self.original.get(i).copied().unwrap_or(z.leds_count),
                            "on": self.on.get(i).copied().unwrap_or(false),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        let name = self
            .client
            .controller(self.id)
            .map(|c| c.name.clone())
            .unwrap_or_default();
        json!({"event": event, "device": name, "level": self.level, "zones": zones})
    }

    /// Applies one command line. `Ok(false)` = quit.
    fn command(&mut self, line: &str) -> Result<bool, String> {
        let value: Value = serde_json::from_str(line).map_err(|e| format!("bad command: {e}"))?;
        let zone = || {
            value["zone"]
                .as_u64()
                .map(|z| z as usize)
                .filter(|z| *z < self.on.len())
                .ok_or("bad or missing zone".to_string())
        };
        match value["cmd"].as_str() {
            Some("quit") => return Ok(false),
            Some("lit") => {
                let z = zone()?;
                self.on[z] = value["on"].as_bool().ok_or("missing on")?;
            }
            Some("all") => {
                let on = value["on"].as_bool().ok_or("missing on")?;
                self.on.fill(on);
            }
            Some("level") => {
                self.level = value["value"]
                    .as_u64()
                    .filter(|v| (1..=255).contains(v))
                    .ok_or("level must be 1..=255")? as u8;
            }
            Some("size") => {
                let z = zone()?;
                let leds = value["leds"]
                    .as_u64()
                    .filter(|v| *v <= 8192)
                    .ok_or("bad or missing leds")? as u32;
                self.resize(z, leds).map_err(|e| e.to_string())?;
            }
            Some("revert") => {
                for (z, leds) in self.original.clone().into_iter().enumerate() {
                    if self.zone_sizes().get(z) != Some(&leds) {
                        self.resize(z, leds).map_err(|e| e.to_string())?;
                    }
                }
            }
            _ => return Err("unknown cmd".into()),
        }
        self.paint(None).map_err(|e| e.to_string())?;
        Ok(true)
    }
}

fn main() {
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("led_bench: {e}");
            std::process::exit(2);
        }
    };
    // SIGINT/SIGTERM only set a flag so the device's mode is restored
    // before exiting (the example's only unsafe code; async-signal-safe).
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_signal as *const () as libc::sighandler_t);
    }
    let config = ClientConfig {
        port: args.port,
        client_name: "KWE LED check".into(),
        io_timeout: Duration::from_millis(args.timeout_ms),
        ..ClientConfig::default()
    };
    let fail = |e: &Error| -> ! {
        error(e);
        std::process::exit(if e.is_server_absent() { 3 } else { 1 });
    };
    let mut client = Client::connect(&config).unwrap_or_else(|e| fail(&e));
    if let Err(e) = client.refresh() {
        fail(&e);
    }
    let picked = client
        .controllers()
        .iter()
        .filter(|c| args.device.is_none_or(|d| d == c.id.index()))
        .filter(|c| {
            args.name
                .as_ref()
                .is_none_or(|n| c.name.to_lowercase().contains(n))
        })
        .find(|c| c.zones.iter().any(|z| z.leds_min < z.leds_max))
        .map(|c| c.id);
    let Some(id) = picked else {
        error("no matching OpenRGB device with a resizable zone");
        std::process::exit(1);
    };
    let (key, occurrence) = client.slot(id).expect("listed controller has a slot");
    if let Err(e) = client.take_control(id) {
        fail(&e);
    }
    let zones = client.controller(id).map_or(0, |c| c.zones.len());
    let mut bench = Bench {
        client,
        id,
        key,
        occurrence,
        level: args.level,
        on: vec![false; zones],
        original: Vec::new(),
    };
    bench.original = bench.zone_sizes();
    if let Err(e) = bench.paint(None) {
        error(e);
    }
    bench.darken_far_leds();
    emit(bench.state("ready"));

    let (tx, lines) = channel();
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    loop {
        if INTERRUPTED.load(Ordering::SeqCst) {
            break;
        }
        match lines.recv_timeout(Duration::from_millis(200)) {
            Ok(line) if line.trim().is_empty() => {}
            Ok(line) => match bench.command(&line) {
                Ok(true) => emit(bench.state("state")),
                Ok(false) => break,
                Err(text) => {
                    error(text);
                    emit(bench.state("state"));
                }
            },
            Err(RecvTimeoutError::Timeout) => {
                // Keep the connection drained; follow device-list changes.
                match bench.client.poll_events() {
                    Ok(o) if o.device_list_updated => {
                        if let Err(e) = bench.relocate().and_then(|()| bench.paint(None)) {
                            error(e);
                        }
                        emit(bench.state("state"));
                    }
                    Ok(_) => {}
                    Err(e) => {
                        error(e);
                        break;
                    }
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }
    // Leave the strips dark rather than frozen on the pattern, then give
    // the device its previous mode back.
    bench.on.fill(false);
    let _ = bench.paint(None);
    let restored = bench.client.restore_all().iter().all(|r| r.result.is_ok());
    emit(json!({"event": "bye", "restored": restored}));
}
