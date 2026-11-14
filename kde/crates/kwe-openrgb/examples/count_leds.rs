// SPDX-License-Identifier: GPL-3.0-or-later
//! Interactive LED counter for resizable OpenRGB zones (addressable
//! headers). Usually run through `scripts/led-count.sh`, which also keeps
//! KWE's own LED sync out of the way.
//!
//!   cargo run -p kwe-openrgb --example count_leds -- [--list]
//!       [--device N] [--zone N] [--apply] [--limit N] [--level 1..255]
//!       [--window 1..16] [--port N] [--timeout-ms N] [--json]
//!
//! `--list` is read-only. Otherwise each selected resizable zone is grown
//! to its maximum, a short white window is moved by binary search while you
//! answer "is any LED lit?", and the result is confirmed with a red first /
//! green last LED. The device's previous mode and the zone's size are put
//! back afterwards; `--apply` keeps a confirmed count as the zone size.
//! Answer `q` or press Ctrl-C to stop; both restore first.
//!
//! Exit: 0 done, 1 error, 2 usage, 3 server absent, 130 stopped.

use std::io::{BufRead, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};
use std::time::Duration;

use kwe_openrgb::count::{Answer, Options, Outcome, Probe, ZoneReport, count_zone, paint_zone};
use kwe_openrgb::{Client, ClientConfig, ControllerId, Error, Rgb, zone_type};
use serde_json::{Value, json};

static INTERRUPTED: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_: libc::c_int) {
    INTERRUPTED.store(true, Ordering::SeqCst);
}

struct Args {
    port: u16,
    timeout_ms: u64,
    list: bool,
    device: Option<u32>,
    name: Option<String>,
    zone: Option<usize>,
    json: bool,
    /// `--set ZONE=LEDS`: sizes to apply without counting.
    set: Vec<(usize, u32)>,
    options: Options,
}

const USAGE: &str =
    "usage: count_leds [--list] [--name TEXT] [--device N] [--zone N] [--apply] [--limit N]
                  [--level 1..255] [--window 1..16] [--port N] [--timeout-ms N] [--json]
  --list      show devices and zones, change nothing
  --set Z=N   no counting: set zone Z of the one selected device to N LEDs
              (repeatable; needs --name or --device)
  --name TEXT only devices whose name contains TEXT (case-insensitive)
  --device N  only this device index (see --list)
  --zone N    only this zone index (needs --device)
  --apply     keep a confirmed count as the zone's size in OpenRGB
  --limit N   do not test beyond N LEDs
  --level     brightness of the test LEDs (default 64)
  --window    LEDs lit per question (default 3)
  --json      also print one JSON summary line";

fn parse_args() -> Result<Args, String> {
    let mut args = Args {
        port: kwe_openrgb::DEFAULT_PORT,
        timeout_ms: 5000,
        list: false,
        device: None,
        name: None,
        zone: None,
        json: false,
        set: Vec::new(),
        options: Options::default(),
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
            "--list" => args.list = true,
            "--set" => {
                let pair = it.next().unwrap_or_default();
                let parsed = pair
                    .split_once('=')
                    .and_then(|(z, n)| Some((z.parse::<usize>().ok()?, n.parse::<u32>().ok()?)));
                args.set
                    .push(parsed.ok_or("--set needs ZONE=LEDS, e.g. --set 0=19")?);
            }
            "--name" => {
                args.name = Some(
                    it.next()
                        .filter(|v| !v.is_empty())
                        .ok_or("--name needs a value")?
                        .to_lowercase(),
                )
            }
            "--apply" => args.options.apply = true,
            "--json" => args.json = true,
            "--port" => args.port = num(1, 65535)? as u16,
            "--timeout-ms" => args.timeout_ms = num(1, 30_000)?,
            "--device" => args.device = Some(num(0, 127)? as u32),
            "--zone" => args.zone = Some(num(0, 63)? as usize),
            "--limit" => args.options.limit = Some(num(1, 8192)? as u32),
            "--level" => args.options.level = num(1, 255)? as u8,
            "--window" => args.options.window = num(1, 16)? as u32,
            "-h" | "--help" => return Err(String::new()),
            other => return Err(format!("unknown argument {other}")),
        }
    }
    if args.zone.is_some() && args.device.is_none() {
        return Err("--zone needs --device".into());
    }
    Ok(args)
}

fn kind_name(kind: i32) -> &'static str {
    match kind {
        zone_type::SINGLE => "single",
        zone_type::LINEAR => "linear",
        zone_type::MATRIX => "matrix",
        _ => "other",
    }
}

fn print_inventory(client: &Client) {
    println!("OpenRGB devices (protocol {}):", client.protocol_version());
    for c in client.controllers() {
        println!("  device {}: {} [{}]", c.id.index(), c.name, c.location);
        for (i, z) in c.zones.iter().enumerate() {
            let size = if z.leds_min < z.leds_max {
                format!("resizable {}..{}", z.leds_min, z.leds_max)
            } else {
                "fixed".to_string()
            };
            println!(
                "    zone {i}: {:<28} {:<6} {:>4} LEDs  {size}",
                z.name,
                kind_name(z.kind),
                z.leds_count
            );
        }
    }
}

/// Reads y/n/q answers; stdin closing or Ctrl-C counts as "stop".
struct Asker {
    lines: Receiver<String>,
    zone: String,
}

impl Asker {
    fn ask(&mut self, question: &str) -> Answer {
        loop {
            print!("{question} [y/n/q] ");
            let _ = std::io::stdout().flush();
            let line = loop {
                if INTERRUPTED.load(Ordering::SeqCst) {
                    println!();
                    return Answer::Abort;
                }
                match self.lines.recv_timeout(Duration::from_millis(100)) {
                    Ok(line) => break line,
                    Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => {
                        println!();
                        return Answer::Abort;
                    }
                }
            };
            match line.trim().to_ascii_lowercase().as_str() {
                "y" | "yes" => return Answer::Yes,
                "n" | "no" => return Answer::No,
                "q" | "quit" => return Answer::Abort,
                _ => println!("  please answer y, n or q"),
            }
        }
    }

    fn probe(&mut self, probe: &Probe) -> Answer {
        match probe {
            Probe::Window { step, steps, .. } => self.ask(&format!(
                "  [{}] {step}/{steps}: is ANY LED on this channel lit white?",
                self.zone
            )),
            Probe::Ends { count } => self.ask(&format!(
                "  [{}] {count} LEDs found. Is the very LAST LED of the chain green{}?",
                self.zone,
                if *count > 1 {
                    " (and the first one red)"
                } else {
                    ""
                }
            )),
        }
    }
}

fn describe(r: &ZoneReport) -> String {
    match r.outcome {
        Outcome::Fixed => "fixed size, nothing to count".into(),
        Outcome::Aborted => "stopped".into(),
        Outcome::Counted { count: 0, .. } => {
            if r.applied {
                "no LEDs seen (empty channel), size set to 0".into()
            } else {
                "no LEDs seen (empty channel?)".into()
            }
        }
        Outcome::Counted { count, confirmed } => {
            let mut text = format!("{count} LEDs");
            if r.at_ceiling() {
                text.push_str(" or more (reached the test ceiling)");
            }
            if !confirmed {
                text.push_str(", NOT confirmed — run again");
            } else if r.applied {
                text.push_str(", applied");
            } else if count < r.leds_min || count > r.leds_max {
                text.push_str(", outside the zone's range, not applied");
            }
            text
        }
    }
}

fn report_json(device: u32, r: &ZoneReport) -> Value {
    let (count, confirmed) = match r.outcome {
        Outcome::Counted { count, confirmed } => (Some(count), confirmed),
        _ => (None, false),
    };
    json!({
        "device": device, "zone": r.zone, "name": r.name,
        "leds_min": r.leds_min, "leds_max": r.leds_max,
        "before": r.before, "after": r.after, "detected": count,
        "confirmed": confirmed, "applied": r.applied,
        "at_ceiling": r.at_ceiling(),
        "stopped": r.outcome == Outcome::Aborted,
    })
}

struct Summary {
    reports: Vec<(u32, String, ZoneReport)>,
    stopped: bool,
}

/// Switches every LED off: takes each device over and paints it black, and
/// on the devices under test also reaches the LEDs beyond each resizable
/// zone's current size (grow to the maximum, paint black, shrink back) —
/// those keep showing whatever they last latched otherwise. Best effort:
/// a device that cannot be darkened is reported and left as it is.
fn darken_everything(client: &mut Client, targets: &[(ControllerId, Vec<usize>)]) {
    println!("\nSwitching every LED off …");
    let ids: Vec<ControllerId> = client.controllers().iter().map(|c| c.id).collect();
    for id in ids {
        let name = client
            .controller(id)
            .map(|c| c.name.clone())
            .unwrap_or_default();
        let dark = client.take_control(id).and_then(|()| {
            let leds = client.controller(id).map_or(0, |c| c.leds.len());
            client.update_leds(id, &vec![Rgb::default(); leds])
        });
        if let Err(e) = dark {
            eprintln!("  could not switch {name} off: {e}");
            continue;
        }
        if !targets.iter().any(|(target, _)| *target == id) {
            continue;
        }
        let zones: Vec<(usize, u32, u32)> = client
            .controller(id)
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
            if let Err(e) = darken_hidden(client, id, zone, before, max) {
                eprintln!("  could not switch off the far LEDs of {name} zone {zone}: {e}");
                return;
            }
        }
    }
}

/// Before any counting: lights the first LEDs of every selected channel at
/// its CURRENT size and asks whether anything is visible, so "the tool
/// cannot light this device at all" is told apart from "this channel is
/// empty". `Ok(false)` = stop (nothing seen, or the user quit).
fn control_check(
    client: &mut Client,
    targets: &[(ControllerId, Vec<usize>)],
    level: u8,
    asker: &mut Asker,
) -> Result<bool, Error> {
    let mut shown = false;
    for (id, zones) in targets {
        let Some(controller) = client.controller(*id) else {
            continue;
        };
        let mut all = vec![Rgb::default(); controller.leds.len()];
        for zone in zones {
            let (Some(offset), Some(z)) = (
                controller.zone_led_offset(*zone),
                controller.zones.get(*zone),
            ) else {
                continue;
            };
            let lit = (z.leds_count as usize).min(3);
            if let Some(slot) = all.get_mut(offset..offset + lit) {
                slot.fill(Rgb::new(level, level, level));
                shown |= lit > 0;
            }
        }
        client.update_leds(*id, &all)?;
    }
    if !shown {
        // Every selected channel is currently size 0: nothing to show.
        return Ok(true);
    }
    let answer = asker.ask(
        "\nControl check: the first 3 LEDs of every selected channel should be white now.\n\
         Is ANY LED lit?",
    );
    for (id, _) in targets {
        let leds = client.controller(*id).map_or(0, |c| c.leds.len());
        client.update_leds(*id, &vec![Rgb::default(); leds])?;
    }
    match answer {
        Answer::Yes => Ok(true),
        Answer::Abort => Ok(false),
        Answer::No => {
            println!(
                "\nNothing lit, so this tool cannot drive the device right now; counting would\n\
                 only produce zeros. Check in OpenRGB that the device responds to a colour set\n\
                 in its Direct mode, then run again."
            );
            Ok(false)
        }
    }
}

fn darken_hidden(
    client: &mut Client,
    id: ControllerId,
    zone: usize,
    before: u32,
    max: u32,
) -> Result<(), Error> {
    let others = client
        .controller(id)
        .map_or(0, |c| c.leds.len())
        .saturating_sub(before as usize);
    let top = max.min(8192u32.saturating_sub(others as u32));
    if top <= before {
        return Ok(());
    }
    let grown = client.resize_zone(id, zone, top)?;
    let painted = paint_zone(client, grown, zone, &vec![Rgb::default(); top as usize]);
    // Give the device a moment to push the frame before the zone shrinks.
    std::thread::sleep(Duration::from_millis(60));
    client.resize_zone(grown, zone, before)?;
    painted
}

fn run(client: &mut Client, args: &Args, asker: &mut Asker) -> Result<Summary, Error> {
    // (device, zones) with at least one selected resizable zone.
    let targets: Vec<(ControllerId, Vec<usize>)> = client
        .controllers()
        .iter()
        .filter(|c| args.device.is_none_or(|d| d == c.id.index()))
        .filter(|c| {
            args.name
                .as_ref()
                .is_none_or(|n| c.name.to_lowercase().contains(n))
        })
        .map(|c| {
            let zones = c
                .zones
                .iter()
                .enumerate()
                .filter(|(i, z)| z.leds_min < z.leds_max && args.zone.is_none_or(|want| want == *i))
                .map(|(i, _)| i)
                .collect::<Vec<_>>();
            (c.id, zones)
        })
        .filter(|(_, zones)| !zones.is_empty())
        .collect();
    let mut summary = Summary {
        reports: Vec::new(),
        stopped: false,
    };
    if targets.is_empty() {
        println!("\nNo resizable zone matches; nothing to count.");
        return Ok(summary);
    }
    println!(
        "\nEvery LED on every OpenRGB device is switched off first, so only the test\n\
         LEDs are lit. Each selected channel is then tested in turn: a few LEDs\n\
         light up white; answer whether you can see ANY lit LED on that channel.\n\
         Lighting is put back afterwards{}.",
        if args.options.apply {
            "; confirmed counts are kept as the zone size"
        } else {
            " and zone sizes are left as they were (use --apply to keep counts)"
        }
    );
    if asker.ask("Start?") != Answer::Yes {
        summary.stopped = true;
        return Ok(summary);
    }
    darken_everything(client, &targets);
    if !control_check(client, &targets, args.options.level, asker)? {
        summary.stopped = true;
        return Ok(summary);
    }
    'devices: for (mut id, zones) in targets {
        let device = id.index();
        let name = client
            .controller(id)
            .map(|c| c.name.clone())
            .unwrap_or_default();
        println!("\nDevice {device}: {name}");
        for zone in zones {
            asker.zone = client
                .controller(id)
                .and_then(|c| c.zones.get(zone))
                .map(|z| z.name.clone())
                .unwrap_or_default();
            let result = count_zone(client, &mut id, zone, &args.options, &mut |p| {
                asker.probe(p)
            });
            let report = result?;
            println!("  → {}: {}", report.name, describe(&report));
            let stopped = report.outcome == Outcome::Aborted;
            summary.reports.push((device, name.clone(), report));
            if stopped {
                summary.stopped = true;
                break 'devices;
            }
        }
    }
    // Devices stay dark until every channel is done; `main` gives all of
    // them back (previous modes) afterwards.
    Ok(summary)
}

/// `--set`: applies the given zone sizes to the one selected device and
/// prints the result. No lighting is changed.
fn apply_sizes(client: &mut Client, args: &Args) -> i32 {
    let matches: Vec<ControllerId> = client
        .controllers()
        .iter()
        .filter(|c| args.device.is_none_or(|d| d == c.id.index()))
        .filter(|c| {
            args.name
                .as_ref()
                .is_none_or(|n| c.name.to_lowercase().contains(n))
        })
        .map(|c| c.id)
        .collect();
    let [mut id] = matches[..] else {
        eprintln!(
            "count_leds: --set needs exactly one device (matched {}); use --name or --device",
            matches.len()
        );
        return 2;
    };
    let mut failed = false;
    for (zone, leds) in &args.set {
        match client.resize_zone(id, *zone, *leds) {
            Ok(now) => id = now,
            Err(e) => {
                eprintln!("count_leds: zone {zone} → {leds}: {e}");
                failed = true;
            }
        }
    }
    println!("\nAfter --set:");
    print_inventory(client);
    i32::from(failed)
}

fn main() {
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            if !e.is_empty() {
                eprintln!("count_leds: {e}");
            }
            eprintln!("{USAGE}");
            std::process::exit(2);
        }
    };
    // Ctrl-C / SIGTERM only set a flag, so the zone size and the device's
    // mode are restored before exiting. The example's only unsafe code
    // (std has no signal API); the handler is async-signal-safe.
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_signal as *const () as libc::sighandler_t);
    }
    let config = ClientConfig {
        port: args.port,
        client_name: "KWE LED count".into(),
        io_timeout: Duration::from_millis(args.timeout_ms),
        ..ClientConfig::default()
    };
    let mut client = match Client::connect(&config) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("count_leds: {e}");
            if e.is_server_absent() {
                eprintln!(
                    "Start OpenRGB and enable its SDK server (SDK Server tab → Start Server)."
                );
                std::process::exit(3);
            }
            std::process::exit(1);
        }
    };
    if let Err(e) = client.refresh() {
        eprintln!("count_leds: {e}");
        std::process::exit(1);
    }
    print_inventory(&client);
    if args.list {
        return;
    }
    if !args.set.is_empty() {
        std::process::exit(apply_sizes(&mut client, &args));
    }
    let (tx, lines) = channel();
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let mut asker = Asker {
        lines,
        zone: String::new(),
    };
    let result = run(&mut client, &args, &mut asker);
    // Whatever happened, give every device back.
    for r in client.restore_all() {
        if let Err(e) = r.result {
            eprintln!(
                "could not restore the previous mode of {}: {e}",
                r.device.name
            );
        }
    }
    let summary = match result {
        Ok(s) => s,
        Err(e) => {
            eprintln!("count_leds: {e}");
            std::process::exit(1);
        }
    };
    if !summary.reports.is_empty() {
        println!("\nResult:");
        for (device, name, r) in &summary.reports {
            println!(
                "  device {device} ({name}) zone {} ({}): {} [size was {}, now {}]",
                r.zone,
                r.name,
                describe(r),
                r.before,
                r.after
            );
        }
    }
    if args.json {
        let zones: Vec<Value> = summary
            .reports
            .iter()
            .map(|(device, _, r)| report_json(*device, r))
            .collect();
        println!("{}", json!({"stopped": summary.stopped, "zones": zones}));
    }
    std::process::exit(if summary.stopped { 130 } else { 0 });
}
