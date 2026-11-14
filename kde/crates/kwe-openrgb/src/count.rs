// SPDX-License-Identifier: GPL-3.0-or-later
//! Interactive LED counting for resizable zones (addressable headers).
//!
//! An addressable header is one-way: neither the controller nor OpenRGB can
//! tell how many LEDs are plugged in, so a person has to look. The zone is
//! grown to its maximum, then a short lit window is moved by binary search:
//! a window starting at LED `mid` is visible exactly when the strip has
//! more than `mid` LEDs. The first window starts at LED 0, so an empty
//! channel takes one answer; otherwise about `log2(max)` more give the
//! count.
//!
//! The caller owns the device's mode: call [`Client::take_control`] before
//! [`count_zone`] and [`Client::restore`] after it. Every test pattern is a
//! whole-device update, so the rest of the device is black while a zone is
//! counted. `count_zone` itself
//! always puts the zone size back (or applies the confirmed count) and
//! blanks the test pattern first, also on errors and aborts.

use crate::{Client, ControllerId, DeviceKey, Error, Result, Rgb, limits};

/// What is on the LEDs while a question is asked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Probe {
    /// LEDs `first..first + len` are white, everything else is off.
    /// Question: is any LED on this channel lit?
    Window {
        step: u32,
        steps: u32,
        first: u32,
        len: u32,
    },
    /// The first LED is red (when `count > 1`) and LED `count - 1` is
    /// green. Question: is the very last LED of the chain green?
    Ends { count: u32 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Answer {
    Yes,
    No,
    /// Stop now; the zone is put back as it was.
    Abort,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Options {
    /// LEDs lit per question (1..=16).
    pub window: u32,
    /// Channel value of the test colours (1..=255).
    pub level: u8,
    /// Search ceiling below the zone's `leds_max`.
    pub limit: Option<u32>,
    /// Leave a confirmed count on the zone instead of the old size.
    pub apply: bool,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            window: 3,
            level: 64,
            limit: None,
            apply: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// `leds_min == leds_max`: nothing to count.
    Fixed,
    /// The search finished. `confirmed` is the answer to [`Probe::Ends`];
    /// a count of 0 (a "no" to the first window, which starts at LED 0)
    /// needs no second look and is always confirmed.
    Counted {
        count: u32,
        confirmed: bool,
    },
    Aborted,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ZoneReport {
    pub zone: usize,
    pub name: String,
    pub leds_min: u32,
    pub leds_max: u32,
    /// Zone size before the run.
    pub before: u32,
    /// Zone size left behind.
    pub after: u32,
    /// Highest count the search could tell apart.
    pub ceiling: u32,
    pub outcome: Outcome,
    /// True when `after` is the detected count because of `apply`.
    pub applied: bool,
}

impl ZoneReport {
    /// The count reached the search ceiling: the chain has at least that
    /// many LEDs, possibly more.
    pub fn at_ceiling(&self) -> bool {
        matches!(self.outcome, Outcome::Counted { count, .. } if count == self.ceiling)
    }
}

struct Run<'a> {
    client: &'a mut Client,
    id: ControllerId,
    key: DeviceKey,
    occurrence: u32,
    zone: usize,
}

impl Run<'_> {
    /// Runs `op`; a device-list change is answered with one re-enumeration
    /// and one retry on the re-found device.
    fn retry<T>(&mut self, op: impl Fn(&mut Client, ControllerId) -> Result<T>) -> Result<T> {
        match op(self.client, self.id) {
            Err(Error::DeviceListChanged) => {
                self.client.refresh()?;
                self.id = self
                    .client
                    .find_slot(&self.key, self.occurrence)
                    .ok_or(Error::DeviceGone)?;
                op(self.client, self.id)
            }
            other => other,
        }
    }

    fn resize(&mut self, leds: u32) -> Result<()> {
        let zone = self.zone;
        self.id = self.retry(|c, id| c.resize_zone(id, zone, leds))?;
        Ok(())
    }

    fn paint(&mut self, colors: &[Rgb]) -> Result<()> {
        let zone = self.zone;
        self.retry(|c, id| paint_zone(c, id, zone, colors))
    }
}

/// Shows `colors` on one zone and black on the rest of the device, as ONE
/// whole-device update. `UpdateZoneLEDs` is deliberately not used: the
/// whole-device packet is the one LED sync drives real hardware with; the
/// per-zone packet has never been seen working on a real device (a first
/// run that used it lit nothing on an ARGB hub, 2026-11-14 — cause not
/// confirmed).
pub fn paint_zone(
    client: &mut Client,
    id: ControllerId,
    zone: usize,
    colors: &[Rgb],
) -> Result<()> {
    let controller = client
        .controller(id)
        .ok_or(Error::UnknownController(id.index()))?;
    let offset = controller
        .zone_led_offset(zone)
        .ok_or(Error::InvalidArgument("zone index out of range"))?;
    let mut all = vec![Rgb::default(); controller.leds.len()];
    let slot = all
        .get_mut(offset..offset + colors.len())
        .ok_or(Error::InvalidArgument(
            "colour count must equal the zone's LED count",
        ))?;
    if colors.len() != controller.zones[zone].leds_count as usize {
        return Err(Error::InvalidArgument(
            "colour count must equal the zone's LED count",
        ));
    }
    slot.copy_from_slice(colors);
    client.update_leds(id, &all)
}

fn steps_for(ceiling: u32) -> u32 {
    // One "anything at all?" question, then enough to tell 1..=ceiling
    // apart.
    1 + (u32::BITS - (ceiling - 1).leading_zeros())
}

fn search(
    run: &mut Run<'_>,
    ceiling: u32,
    options: &Options,
    ask: &mut dyn FnMut(&Probe) -> Answer,
) -> Result<Outcome> {
    let size = ceiling as usize;
    let level = options.level.max(1);
    let window = options.window.clamp(1, 16);
    let steps = steps_for(ceiling);
    // The first window starts at LED 0, so an empty channel costs one
    // answer; after a "yes" the count is in 1..=ceiling.
    let (mut lo, mut hi, mut step) = (0u32, ceiling, 0u32);
    while lo < hi {
        let mid = if step == 0 { 0 } else { lo + (hi - lo) / 2 };
        let len = window.min(ceiling - mid);
        let mut colors = vec![Rgb::default(); size];
        colors[mid as usize..(mid + len) as usize].fill(Rgb::new(level, level, level));
        run.paint(&colors)?;
        step += 1;
        match ask(&Probe::Window {
            step,
            steps,
            first: mid,
            len,
        }) {
            Answer::Yes => lo = mid + 1,
            Answer::No => hi = mid,
            Answer::Abort => return Ok(Outcome::Aborted),
        }
    }
    let count = lo;
    if count == 0 {
        // "No" to the very first window (LEDs 0..) is the direct answer.
        return Ok(Outcome::Counted {
            count,
            confirmed: true,
        });
    }
    let mut colors = vec![Rgb::default(); size];
    if count > 1 {
        colors[0] = Rgb::new(level, 0, 0);
    }
    colors[count as usize - 1] = Rgb::new(0, level, 0);
    run.paint(&colors)?;
    Ok(match ask(&Probe::Ends { count }) {
        Answer::Yes => Outcome::Counted {
            count,
            confirmed: true,
        },
        Answer::No => Outcome::Counted {
            count,
            confirmed: false,
        },
        Answer::Abort => Outcome::Aborted,
    })
}

/// Counts the LEDs on one zone by asking `ask` after each test pattern.
///
/// `id` is updated when the server re-lists its devices during the run.
/// The device must already be under per-LED control. On return — `Ok` or
/// `Err` — the test pattern has been blanked and the zone resized back to
/// its old size, or to the detected count when `options.apply` is set, the
/// count was confirmed and it lies within `leds_min..=leds_max` (best
/// effort when the connection itself failed).
pub fn count_zone(
    client: &mut Client,
    id: &mut ControllerId,
    zone: usize,
    options: &Options,
    ask: &mut dyn FnMut(&Probe) -> Answer,
) -> Result<ZoneReport> {
    let (key, occurrence) = client
        .slot(*id)
        .ok_or(Error::UnknownController(id.index()))?;
    let controller = client
        .controller(*id)
        .ok_or(Error::UnknownController(id.index()))?;
    let z = controller
        .zones
        .get(zone)
        .ok_or(Error::InvalidArgument("zone index out of range"))?;
    let (leds_min, leds_max, before) = (z.leds_min, z.leds_max, z.leds_count);
    let mut report = ZoneReport {
        zone,
        name: z.name.clone(),
        leds_min,
        leds_max,
        before,
        after: before,
        ceiling: before,
        outcome: Outcome::Fixed,
        applied: false,
    };
    // Room left on the controller once this zone's LEDs are taken out.
    let others = controller.leds.len().saturating_sub(before as usize);
    let room = u32::from(limits::MAX_LEDS).saturating_sub(others as u32);
    let ceiling = options
        .limit
        .map_or(leds_max, |l| l.min(leds_max))
        .min(room)
        .max(leds_min);
    if leds_min >= leds_max || ceiling == 0 || before < leds_min || before > leds_max {
        return Ok(report);
    }
    report.ceiling = ceiling;

    let mut run = Run {
        client,
        id: *id,
        key,
        occurrence,
        zone,
    };
    let searched = run
        .resize(ceiling)
        .and_then(|()| search(&mut run, ceiling, options, ask));

    // Always: blank the pattern at full size (LEDs past the final size
    // would otherwise keep showing it), then settle the zone size.
    let target = match searched {
        Ok(Outcome::Counted {
            count,
            confirmed: true,
        }) if options.apply && (leds_min..=leds_max).contains(&count) => count,
        _ => before,
    };
    let blanked = run.paint(&vec![Rgb::default(); ceiling as usize]);
    let settled = run.resize(target);
    *id = run.id;
    report.outcome = searched?;
    // A failed blanking only matters when the size could not be settled
    // either; a resize error is the one worth reporting.
    settled?;
    let _ = blanked;
    report.after = target;
    report.applied = target != before
        || (options.apply
            && matches!(report.outcome, Outcome::Counted { count, confirmed: true } if count == before));
    Ok(report)
}
