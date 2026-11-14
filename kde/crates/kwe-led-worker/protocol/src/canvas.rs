// SPDX-License-Identifier: GPL-3.0-or-later
//! Lighting canvas: where each OpenRGB zone sits on the sampled wallpaper
//! frame (contract: `docs/LED_PROTOCOL_V1.md` §Canvas file).
//!
//! The canvas travels as a file (`led_canvas` carries only its path) because
//! it does not fit the 4096-byte stdin line cap. No I/O here: callers read
//! and write the bytes; this module decodes, validates and encodes them.
//!
//! The format and implementation are original to this project.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::{MAX_STATUS_TEXT, is_device_id};

/// `Canvas::version` of this format.
pub const CANVAS_VERSION: u32 = 1;
/// Placements in one canvas.
pub const MAX_PLACEMENTS: usize = 256;
/// Canvas file size cap (decode and encode).
pub const MAX_CANVAS_FILE_BYTES: usize = 64 * 1024;
/// `Placement::zone` must be below this.
pub const MAX_ZONE_INDEX: u32 = 64;
/// Smallest `w` / `h` of a placement rectangle (normalised units).
pub const MIN_PLACEMENT_SIZE: f32 = 0.01;
/// Tolerance for coordinates just outside `0..=1` (UI rounding); such
/// values are clamped back inside by [`Canvas::normalize`].
pub const PLACEMENT_EPSILON: f32 = 0.001;
/// Allowed `Placement::rotation` values (degrees, clockwise).
pub const ROTATIONS: [u16; 4] = [0, 90, 180, 270];
/// Largest `Placement::first` (zero-based LED index within the zone).
pub const MAX_PART_FIRST: u32 = 8191;
/// Largest `Placement::count` (0 = from `first` to the end of the zone).
pub const MAX_PART_COUNT: u32 = 8192;
/// `Placement::label` length cap (Unicode scalar values).
pub const MAX_LABEL_CHARS: usize = 80;
/// Entries in `Canvas::zone_names`.
pub const MAX_ZONE_NAMES: usize = 256;
/// `ZoneName::name` length cap (Unicode scalar values).
pub const MAX_ZONE_NAME_CHARS: usize = 80;

/// A sub-range of a zone's LEDs: `first` (zero-based) and `count`, where
/// `count == 0` means "from `first` to the end of the zone". The default
/// (`0, 0`) is the whole zone.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct PartRange {
    pub first: u32,
    pub count: u32,
}

impl PartRange {
    /// The whole zone.
    pub const WHOLE: Self = Self { first: 0, count: 0 };

    pub fn new(first: u32, count: u32) -> Self {
        Self { first, count }
    }

    pub fn is_whole(&self) -> bool {
        *self == Self::WHOLE
    }

    /// Half-open end, `u64::MAX` for "to the end of the zone".
    fn end(&self) -> u64 {
        if self.count == 0 {
            u64::MAX
        } else {
            u64::from(self.first) + u64::from(self.count)
        }
    }

    /// Whether two ranges share an LED (`count == 0` extends to infinity).
    pub fn overlaps(&self, other: &Self) -> bool {
        u64::from(self.first) < other.end() && u64::from(other.first) < self.end()
    }

    /// The LED span `[start, end)` against a live zone of `leds` LEDs:
    /// `None` (stale) when `first >= leds`, except that a range starting at
    /// 0 always resolves (to `0..0` on an empty zone, as a whole-zone
    /// placement does); a `count` past the end is clamped to the end.
    pub fn resolve(&self, leds: usize) -> Option<(usize, usize)> {
        let first = self.first as usize;
        if first >= leds && first != 0 {
            return None;
        }
        let end = if self.count == 0 {
            leds
        } else {
            first.saturating_add(self.count as usize).min(leds)
        };
        Some((first.min(leds), end))
    }

    /// Bounds of `first` / `count` (`MAX_PART_FIRST`, `MAX_PART_COUNT`).
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.first > MAX_PART_FIRST {
            return Err("first must be at most 8191");
        }
        if self.count > MAX_PART_COUNT {
            return Err("count must be at most 8192");
        }
        Ok(())
    }
}

/// How the zone's LEDs are laid out inside the placement rectangle.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Layout {
    /// The zone type's own shape: single = whole rect, linear = a line
    /// (see [`Layout::Line`]), matrix = the matrix map over the rect.
    #[default]
    Auto,
    /// LEDs on a straight line across the rect; the rotation gives the side
    /// of the first LED (0 left, 90 top, 180 right, 270 bottom).
    Line,
    /// LEDs on the ellipse inscribed in the rect (fans).
    Ring,
}

impl Layout {
    pub fn as_str(self) -> &'static str {
        match self {
            Layout::Auto => "auto",
            Layout::Line => "line",
            Layout::Ring => "ring",
        }
    }
}

/// One zone — or one part (a labelled LED sub-range) of a zone — placed on
/// the canvas. Coordinates are normalised to the frame (`0..=1` on both
/// axes, origin top-left).
///
/// `label`, `first` and `count` are optional on decode (defaults `""`, 0,
/// 0 = the whole zone, exactly the placement before parts existed). They are
/// always serialised by serde (the RPC shape); [`encode_canvas_file`] omits
/// them when they hold their default, so a file without parts is
/// byte-identical to one written before they existed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Placement {
    /// [`crate::device_id`] of the device.
    pub device: String,
    /// Zone index within the device (`< MAX_ZONE_INDEX`).
    pub zone: u32,
    /// The zone's name when it was placed (≤ [`MAX_STATUS_TEXT`] chars, as
    /// cut in `led_status`). A mismatch with the live zone makes the
    /// placement stale (ignored, counted in `canvas.stale`).
    pub zone_name: String,
    /// Display label of the part (≤ [`MAX_LABEL_CHARS`] chars). Default "".
    #[serde(default)]
    pub label: String,
    /// Zero-based index of the part's first LED within the zone
    /// (≤ [`MAX_PART_FIRST`]). Default 0.
    #[serde(default)]
    pub first: u32,
    /// LEDs in the part (≤ [`MAX_PART_COUNT`]); 0 = from `first` to the end
    /// of the zone. Default 0.
    #[serde(default)]
    pub count: u32,
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    /// Degrees clockwise, one of [`ROTATIONS`]. Default 0.
    #[serde(default)]
    pub rotation: u16,
    /// Reverse the LED order. Default false.
    #[serde(default)]
    pub reverse: bool,
    #[serde(default)]
    pub layout: Layout,
}

impl Placement {
    /// The LED sub-range this placement covers (`first`, `count`).
    pub fn range(&self) -> PartRange {
        PartRange::new(self.first, self.count)
    }

    fn validate(&self) -> Result<(), &'static str> {
        if !is_device_id(&self.device) {
            return Err("device must be 16 lowercase hex digits");
        }
        if self.zone >= MAX_ZONE_INDEX {
            return Err("zone index must be below 64");
        }
        if self.zone_name.chars().count() > MAX_STATUS_TEXT {
            return Err("zone_name longer than 80 chars");
        }
        if self.label.chars().count() > MAX_LABEL_CHARS {
            return Err("label longer than 80 chars");
        }
        self.range().validate()?;
        if ![self.x, self.y, self.w, self.h]
            .iter()
            .all(|v| v.is_finite())
        {
            return Err("x, y, w, h must be finite");
        }
        let lo = -PLACEMENT_EPSILON;
        let hi = 1.0 + PLACEMENT_EPSILON;
        if !(lo..=hi).contains(&self.x) || !(lo..=hi).contains(&self.y) {
            return Err("x, y must be within 0..=1");
        }
        if self.w < MIN_PLACEMENT_SIZE || self.h < MIN_PLACEMENT_SIZE {
            return Err("w, h below the 0.01 minimum");
        }
        if self.x + self.w > hi || self.y + self.h > hi {
            return Err("rect extends past the canvas");
        }
        if !ROTATIONS.contains(&self.rotation) {
            return Err("rotation must be 0, 90, 180 or 270");
        }
        Ok(())
    }

    /// Snaps a validated rect inside `0..=1` (the epsilon overshoot is
    /// absorbed by shifting, so `w`/`h` keep their size and minimum).
    fn clamp(&mut self) {
        fn axis(pos: &mut f32, len: &mut f32) {
            *len = len.min(1.0);
            *pos = pos.max(0.0);
            if *pos + *len > 1.0 {
                *pos = (1.0 - *len).max(0.0);
            }
        }
        axis(&mut self.x, &mut self.w);
        axis(&mut self.y, &mut self.h);
    }
}

/// A user name for one zone (an OpenRGB "channel"), shown by the manager
/// instead of the zone's OpenRGB name. Display only: the worker decodes and
/// ignores it. Independent of placements (a zone may be named whether it is
/// placed, split or neither).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ZoneName {
    /// [`crate::device_id`] of the device.
    pub device: String,
    /// Zone index within the device (`< MAX_ZONE_INDEX`).
    pub zone: u32,
    /// The zone's OpenRGB name when it was named (≤ [`MAX_STATUS_TEXT`]
    /// chars, as cut in `led_status`); same staleness rule as
    /// [`Placement::zone_name`] (`""` = wildcard). A stale entry is kept
    /// unchanged; the manager then shows the OpenRGB name.
    pub zone_name: String,
    /// The user's name: 1..=[`MAX_ZONE_NAME_CHARS`] chars.
    pub name: String,
}

impl ZoneName {
    fn validate(&self) -> Result<(), &'static str> {
        if !is_device_id(&self.device) {
            return Err("device must be 16 lowercase hex digits");
        }
        if self.zone >= MAX_ZONE_INDEX {
            return Err("zone index must be below 64");
        }
        if self.zone_name.chars().count() > MAX_STATUS_TEXT {
            return Err("zone_name longer than 80 chars");
        }
        let chars = self.name.chars().count();
        if chars == 0 {
            return Err("name must not be empty");
        }
        if chars > MAX_ZONE_NAME_CHARS {
            return Err("name longer than 80 chars");
        }
        Ok(())
    }
}

/// The whole canvas. No placements = every zone samples the whole frame
/// (the behaviour without a canvas).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Canvas {
    pub version: u32,
    #[serde(default)]
    pub placements: Vec<Placement>,
    /// User names of zones (display only). Optional on decode (default
    /// empty); always serialised by serde (the RPC shape); left out of the
    /// file while empty ([`encode_canvas_file`]).
    #[serde(default)]
    pub zone_names: Vec<ZoneName>,
}

impl Default for Canvas {
    fn default() -> Self {
        Self {
            version: CANVAS_VERSION,
            placements: Vec::new(),
            zone_names: Vec::new(),
        }
    }
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum CanvasError {
    #[error("canvas file exceeds {MAX_CANVAS_FILE_BYTES} bytes")]
    TooLarge,
    #[error("canvas JSON: {0}")]
    Json(String),
    #[error("unsupported canvas version {0}")]
    Version(u32),
    #[error("more than {MAX_PLACEMENTS} placements")]
    TooManyPlacements,
    #[error("placement {index}: {what}")]
    Placement { index: usize, what: &'static str },
    /// Same `(device, zone, first)` as an earlier placement.
    #[error("placement {index}: duplicate device/zone/first")]
    Duplicate { index: usize },
    /// LED range overlaps placement `other` (earlier, same device/zone).
    #[error("placement {index}: LED range overlaps placement {other} on the same device/zone")]
    Overlap { index: usize, other: usize },
    #[error("more than {MAX_ZONE_NAMES} zone names")]
    TooManyZoneNames,
    #[error("zone name {index}: {what}")]
    ZoneName { index: usize, what: &'static str },
    /// Same `(device, zone)` as an earlier zone name.
    #[error("zone name {index}: duplicate device/zone")]
    DuplicateZoneName { index: usize },
}

impl Canvas {
    /// Checks every bound (contract §Canvas file). Values within
    /// [`PLACEMENT_EPSILON`] outside the canvas pass; [`Canvas::normalize`]
    /// clamps them.
    pub fn validate(&self) -> Result<(), CanvasError> {
        if self.version != CANVAS_VERSION {
            return Err(CanvasError::Version(self.version));
        }
        if self.placements.len() > MAX_PLACEMENTS {
            return Err(CanvasError::TooManyPlacements);
        }
        let mut seen = HashSet::with_capacity(self.placements.len());
        for (index, p) in self.placements.iter().enumerate() {
            p.validate()
                .map_err(|what| CanvasError::Placement { index, what })?;
            if !seen.insert((p.device.as_str(), p.zone, p.first)) {
                return Err(CanvasError::Duplicate { index });
            }
            // ≤ 256 placements: the pairwise check is bounded (≤ 32 640).
            if let Some(other) = self.placements[..index].iter().position(|q| {
                q.device == p.device && q.zone == p.zone && q.range().overlaps(&p.range())
            }) {
                return Err(CanvasError::Overlap { index, other });
            }
        }
        if self.zone_names.len() > MAX_ZONE_NAMES {
            return Err(CanvasError::TooManyZoneNames);
        }
        let mut named = HashSet::with_capacity(self.zone_names.len());
        for (index, n) in self.zone_names.iter().enumerate() {
            n.validate()
                .map_err(|what| CanvasError::ZoneName { index, what })?;
            if !named.insert((n.device.as_str(), n.zone)) {
                return Err(CanvasError::DuplicateZoneName { index });
            }
        }
        Ok(())
    }

    /// Validates, then clamps every rect inside `0..=1`.
    pub fn normalize(&mut self) -> Result<(), CanvasError> {
        self.validate()?;
        for p in &mut self.placements {
            p.clamp();
        }
        Ok(())
    }

    /// The placements (parts) for `(device, zone)`, in file order.
    pub fn parts<'a>(&'a self, device: &'a str, zone: u32) -> impl Iterator<Item = &'a Placement> {
        self.placements
            .iter()
            .filter(move |p| p.device == device && p.zone == zone)
    }

    /// No placements (zone names alone change no mapping).
    pub fn is_empty(&self) -> bool {
        self.placements.is_empty()
    }

    /// The user name of `(device, zone)`, if any.
    pub fn zone_name(&self, device: &str, zone: u32) -> Option<&ZoneName> {
        self.zone_names
            .iter()
            .find(|n| n.device == device && n.zone == zone)
    }
}

fn json_err(e: serde_json::Error) -> CanvasError {
    let mut text = e.to_string();
    text.truncate(160);
    CanvasError::Json(text)
}

/// Decodes a canvas file (≤ [`MAX_CANVAS_FILE_BYTES`]); the result is
/// validated and normalised.
pub fn decode_canvas_file(bytes: &[u8]) -> Result<Canvas, CanvasError> {
    if bytes.len() > MAX_CANVAS_FILE_BYTES {
        return Err(CanvasError::TooLarge);
    }
    let mut canvas: Canvas = serde_json::from_slice(bytes).map_err(json_err)?;
    canvas.normalize()?;
    Ok(canvas)
}

/// File form of [`Canvas`]: the same fields in the same order, with the
/// part fields and an empty `zone_names` left out.
#[derive(Serialize)]
struct FileCanvas<'a> {
    version: u32,
    placements: Vec<FilePlacement<'a>>,
    #[serde(skip_serializing_if = "<[ZoneName]>::is_empty")]
    zone_names: &'a [ZoneName],
}

#[derive(Serialize)]
struct FilePlacement<'a> {
    device: &'a str,
    zone: u32,
    zone_name: &'a str,
    #[serde(skip_serializing_if = "str::is_empty")]
    label: &'a str,
    #[serde(skip_serializing_if = "is_zero")]
    first: u32,
    #[serde(skip_serializing_if = "is_zero")]
    count: u32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    rotation: u16,
    reverse: bool,
    layout: Layout,
}

fn is_zero(v: &u32) -> bool {
    *v == 0
}

impl<'a> From<&'a Placement> for FilePlacement<'a> {
    fn from(p: &'a Placement) -> Self {
        Self {
            device: &p.device,
            zone: p.zone,
            zone_name: &p.zone_name,
            label: &p.label,
            first: p.first,
            count: p.count,
            x: p.x,
            y: p.y,
            w: p.w,
            h: p.h,
            rotation: p.rotation,
            reverse: p.reverse,
            layout: p.layout,
        }
    }
}

/// Encodes a canvas file: validated, normalised, compact JSON plus a
/// newline, ≤ [`MAX_CANVAS_FILE_BYTES`] (otherwise `TooLarge`). `label`,
/// `first` and `count` are left out while they hold their defaults (`""`,
/// 0, 0), so whole-zone placements encode exactly as before parts existed;
/// `zone_names` is left out while empty, so a canvas without names encodes
/// exactly as before names existed.
pub fn encode_canvas_file(canvas: &Canvas) -> Result<Vec<u8>, CanvasError> {
    let mut canvas = canvas.clone();
    canvas.normalize()?;
    let file = FileCanvas {
        version: canvas.version,
        placements: canvas.placements.iter().map(FilePlacement::from).collect(),
        zone_names: &canvas.zone_names,
    };
    let mut bytes = serde_json::to_vec(&file).map_err(json_err)?;
    bytes.push(b'\n');
    if bytes.len() > MAX_CANVAS_FILE_BYTES {
        return Err(CanvasError::TooLarge);
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "0123456789abcdef";

    fn placement(zone: u32) -> Placement {
        Placement {
            device: ID.into(),
            zone,
            zone_name: "Channel A1".into(),
            label: String::new(),
            first: 0,
            count: 0,
            x: 0.0,
            y: 0.0,
            w: 1.0,
            h: 0.1,
            rotation: 0,
            reverse: false,
            layout: Layout::Auto,
        }
    }

    fn canvas(placements: Vec<Placement>) -> Canvas {
        Canvas {
            version: CANVAS_VERSION,
            placements,
            zone_names: Vec::new(),
        }
    }

    fn zone_name(zone: u32, name: &str) -> ZoneName {
        ZoneName {
            device: ID.into(),
            zone,
            zone_name: format!("Channel {zone}"),
            name: name.into(),
        }
    }

    /// A release-18 canvas file (parts, no zone names) decodes unchanged
    /// and re-encodes byte-identically.
    #[test]
    fn release_18_files_load_and_encode_unchanged() {
        let file = b"{\"version\":1,\"placements\":[{\"device\":\"0123456789abcdef\",\"zone\":0,\"zone_name\":\"Channel A1\",\"label\":\"Front Panel\",\"count\":7,\"x\":0.02,\"y\":0.1,\"w\":0.06,\"h\":0.6,\"rotation\":90,\"reverse\":false,\"layout\":\"line\"},{\"device\":\"0123456789abcdef\",\"zone\":0,\"zone_name\":\"Channel A1\",\"label\":\"Graphics Card Under\",\"first\":7,\"count\":12,\"x\":0.25,\"y\":0.88,\"w\":0.5,\"h\":0.07,\"rotation\":0,\"reverse\":false,\"layout\":\"line\"},{\"device\":\"0123456789abcdef\",\"zone\":3,\"zone_name\":\"Channel B8\",\"x\":0.42,\"y\":0.2,\"w\":0.18,\"h\":0.32,\"rotation\":0,\"reverse\":false,\"layout\":\"ring\"}]}\n";
        let c = decode_canvas_file(file).unwrap();
        assert_eq!(c.placements.len(), 3);
        assert!(c.zone_names.is_empty());
        assert_eq!(encode_canvas_file(&c).unwrap(), file.to_vec());
        // The release-18 RPC shape (serde, every part field present, no
        // zone_names) decodes too.
        let rpc = serde_json::json!({"version":1,"placements":[{"device":ID,"zone":0,"zone_name":"Channel A1","label":"","first":0,"count":0,"x":0.0,"y":0.0,"w":1.0,"h":0.1,"rotation":0,"reverse":false,"layout":"auto"}]});
        let c: Canvas = serde_json::from_value(rpc).unwrap();
        assert_eq!(c, canvas(vec![placement(0)]));
        // ... and answers with `zone_names: []` from now on.
        assert_eq!(
            serde_json::to_value(&c).unwrap()["zone_names"],
            serde_json::json!([])
        );
    }

    #[test]
    fn zone_names_round_trip_and_stay_out_of_name_free_files() {
        let mut c = canvas(vec![placement(0)]);
        c.zone_names = vec![zone_name(0, "Case front"), zone_name(5, "Pump ☃")];
        let bytes = encode_canvas_file(&c).unwrap();
        let text = String::from_utf8(bytes.clone()).unwrap();
        assert!(
            text.ends_with(&(r#""layout":"auto"}],"zone_names":[{"device":"0123456789abcdef","zone":0,"zone_name":"Channel 0","name":"Case front"},{"device":"0123456789abcdef","zone":5,"zone_name":"Channel 5","name":"Pump ☃"}]}"#.to_owned() + "\n")),
            "{text}"
        );
        assert_eq!(decode_canvas_file(&bytes).unwrap(), c);
        assert_eq!(c.zone_name(ID, 5).unwrap().name, "Pump ☃");
        assert!(c.zone_name(ID, 1).is_none());
        // Names without placements: a valid canvas, still "empty" (no
        // mapping change).
        let names_only = Canvas {
            placements: vec![],
            ..c.clone()
        };
        assert!(names_only.is_empty());
        assert_eq!(
            decode_canvas_file(&encode_canvas_file(&names_only).unwrap()).unwrap(),
            names_only
        );
        // An explicit empty list decodes and encodes like an absent one.
        let explicit = br#"{"version":1,"placements":[],"zone_names":[]}"#;
        assert_eq!(decode_canvas_file(explicit).unwrap(), Canvas::default());
        assert_eq!(
            encode_canvas_file(&Canvas::default()).unwrap(),
            b"{\"version\":1,\"placements\":[]}\n".to_vec()
        );
    }

    #[test]
    fn invalid_zone_names_are_rejected() {
        type Mutate = fn(&mut ZoneName);
        let cases: [(Mutate, &str); 6] = [
            (|n| n.device = "XYZ".into(), "device"),
            (|n| n.zone = MAX_ZONE_INDEX, "zone"),
            (
                |n| n.zone_name = "z".repeat(MAX_STATUS_TEXT + 1),
                "zone_name",
            ),
            (|n| n.name = String::new(), "empty"),
            (
                |n| n.name = "n".repeat(MAX_ZONE_NAME_CHARS + 1),
                "name longer",
            ),
            (
                |n| n.name = "é".repeat(MAX_ZONE_NAME_CHARS + 1),
                "name longer",
            ),
        ];
        for (mutate, want) in cases {
            let mut n = zone_name(0, "ok");
            mutate(&mut n);
            let mut c = canvas(vec![]);
            c.zone_names = vec![zone_name(1, "fine"), n.clone()];
            let err = c.validate().unwrap_err();
            assert!(
                matches!(&err, CanvasError::ZoneName { index: 1, what } if what.contains(want)),
                "{n:?}: {err}"
            );
        }
        // 80 multi-byte chars are fine.
        let mut c = canvas(vec![]);
        c.zone_names = vec![zone_name(0, &"é".repeat(MAX_ZONE_NAME_CHARS))];
        c.validate().unwrap();
        // Unique per (device, zone); another device is fine.
        c.zone_names = vec![zone_name(0, "a"), zone_name(1, "b"), zone_name(0, "c")];
        assert_eq!(
            c.validate(),
            Err(CanvasError::DuplicateZoneName { index: 2 })
        );
        let mut other = zone_name(0, "c");
        other.device = "fedcba9876543210".into();
        c.zone_names = vec![zone_name(0, "a"), other];
        c.validate().unwrap();
        // At most MAX_ZONE_NAMES entries.
        let many: Vec<ZoneName> = (0..=MAX_ZONE_NAMES)
            .map(|i| ZoneName {
                device: format!("{:016x}", i / 64),
                ..zone_name((i % 64) as u32, "n")
            })
            .collect();
        c.zone_names = many.clone();
        assert_eq!(c.validate(), Err(CanvasError::TooManyZoneNames));
        c.zone_names = many[..MAX_ZONE_NAMES].to_vec();
        c.validate().unwrap();
        // Unknown fields are rejected, like placements.
        let bad = br#"{"version":1,"zone_names":[{"device":"0123456789abcdef","zone":0,"zone_name":"","name":"x","extra":1}]}"#;
        assert!(matches!(decode_canvas_file(bad), Err(CanvasError::Json(_))));
    }

    #[test]
    fn zone_names_count_against_the_file_cap() {
        // 256 names with 80-char ASCII zone names and names fit alone
        // (≈ 56 KiB) ...
        let names: Vec<ZoneName> = (0..MAX_ZONE_NAMES)
            .map(|i| ZoneName {
                device: format!("{:016x}", i / 64),
                zone: (i % 64) as u32,
                zone_name: "z".repeat(MAX_STATUS_TEXT),
                name: "n".repeat(MAX_ZONE_NAME_CHARS),
            })
            .collect();
        let mut c = canvas(vec![]);
        c.zone_names = names.clone();
        let bytes = encode_canvas_file(&c).unwrap();
        assert!(bytes.len() <= MAX_CANVAS_FILE_BYTES, "{}", bytes.len());
        // ... but not beside a full canvas: refused cleanly.
        c.placements = (0..MAX_PLACEMENTS)
            .map(|i| Placement {
                device: format!("{:016x}", i / 64),
                ..placement((i % 64) as u32)
            })
            .collect();
        assert_eq!(encode_canvas_file(&c), Err(CanvasError::TooLarge));
    }

    #[test]
    fn documented_example_decodes_and_defaults_apply() {
        let full = br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"Channel A1","x":0.0,"y":0.0,"w":1.0,"h":0.1,"rotation":0,"reverse":false,"layout":"auto"}]}"#;
        assert_eq!(
            decode_canvas_file(full).unwrap(),
            canvas(vec![placement(0)])
        );
        let short = br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"Channel A1","x":0,"y":0,"w":1,"h":0.1}]}"#;
        assert_eq!(
            decode_canvas_file(short).unwrap(),
            canvas(vec![placement(0)])
        );
        let ring = br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":2,"zone_name":"Fan","x":0.5,"y":0.5,"w":0.2,"h":0.2,"rotation":270,"reverse":true,"layout":"ring"}]}"#;
        let p = &decode_canvas_file(ring).unwrap().placements[0];
        assert_eq!((p.rotation, p.reverse, p.layout), (270, true, Layout::Ring));
    }

    #[test]
    fn empty_canvas_is_valid_and_round_trips() {
        for bytes in [
            &br#"{"version":1,"placements":[]}"#[..],
            br#"{"version":1}"#,
        ] {
            let c = decode_canvas_file(bytes).unwrap();
            assert!(c.is_empty());
        }
        let encoded = encode_canvas_file(&Canvas::default()).unwrap();
        assert_eq!(decode_canvas_file(&encoded).unwrap(), Canvas::default());
    }

    #[test]
    fn round_trip_preserves_every_field() {
        let mut a = placement(3);
        a.layout = Layout::Line;
        a.rotation = 90;
        a.reverse = true;
        a.x = 0.25;
        a.y = 0.5;
        a.w = 0.3;
        a.h = 0.125;
        let c = canvas(vec![placement(0), a]);
        let bytes = encode_canvas_file(&c).unwrap();
        assert!(bytes.ends_with(b"\n"));
        assert_eq!(decode_canvas_file(&bytes).unwrap(), c);
        assert_eq!(c.parts(ID, 3).next().unwrap().layout, Layout::Line);
        assert!(c.parts(ID, 4).next().is_none());
    }

    #[test]
    fn invalid_placements_are_rejected() {
        type Mutate = fn(&mut Placement);
        let cases: [(Mutate, &str); 18] = [
            (|p| p.device = "0123456789ABCDEF".into(), "device"),
            (|p| p.device = "abc".into(), "device"),
            (|p| p.zone = MAX_ZONE_INDEX, "zone"),
            (
                |p| p.zone_name = "z".repeat(MAX_STATUS_TEXT + 1),
                "zone_name",
            ),
            (|p| p.x = f32::NAN, "finite"),
            (|p| p.h = f32::INFINITY, "finite"),
            (|p| p.x = -0.01, "x, y"),
            (|p| p.y = 1.5, "x, y"),
            (|p| p.w = 0.005, "minimum"),
            (|p| p.h = 0.0, "minimum"),
            (|p| p.w = -1.0, "minimum"),
            (|p| p.x = 0.5, "past"),
            (
                |p| {
                    p.y = 0.95;
                    p.h = 0.1
                },
                "past",
            ),
            (|p| p.rotation = 45, "rotation"),
            (|p| p.rotation = 360, "rotation"),
            (|p| p.label = "l".repeat(MAX_LABEL_CHARS + 1), "label"),
            (|p| p.first = MAX_PART_FIRST + 1, "first"),
            (|p| p.count = MAX_PART_COUNT + 1, "count"),
        ];
        for (mutate, want) in cases {
            let mut p = placement(0);
            mutate(&mut p);
            let err = canvas(vec![p.clone()]).validate().unwrap_err();
            assert!(
                matches!(&err, CanvasError::Placement { index: 0, what } if what.contains(want)),
                "{p:?}: {err}"
            );
        }
        // An 80-char multi-byte name is fine (chars, not bytes).
        let mut p = placement(0);
        p.zone_name = "é".repeat(MAX_STATUS_TEXT);
        p.label = "é".repeat(MAX_LABEL_CHARS);
        p.first = MAX_PART_FIRST;
        p.count = MAX_PART_COUNT;
        canvas(vec![p]).validate().unwrap();
    }

    #[test]
    fn canvas_level_bounds() {
        let mut c = canvas(vec![]);
        c.version = 2;
        assert_eq!(c.validate(), Err(CanvasError::Version(2)));

        let dup = canvas(vec![placement(0), placement(1), placement(0)]);
        assert_eq!(dup.validate(), Err(CanvasError::Duplicate { index: 2 }));
        // Same zone on another device is fine.
        let mut other = placement(0);
        other.device = "fedcba9876543210".into();
        canvas(vec![placement(0), other]).validate().unwrap();

        let many: Vec<Placement> = (0..=MAX_PLACEMENTS)
            .map(|i| {
                let mut p = placement((i % 64) as u32);
                p.device = format!("{:016x}", i / 64);
                p
            })
            .collect();
        assert_eq!(
            canvas(many.clone()).validate(),
            Err(CanvasError::TooManyPlacements)
        );
        canvas(many[..MAX_PLACEMENTS].to_vec()).validate().unwrap();
    }

    #[test]
    fn epsilon_overshoot_is_clamped_inside() {
        let mut p = placement(0);
        p.x = -0.0005;
        p.w = 1.0005;
        p.y = 0.9005;
        p.h = 0.1;
        let mut c = canvas(vec![p]);
        c.normalize().unwrap();
        let p = &c.placements[0];
        assert!(p.x >= 0.0 && p.x + p.w <= 1.0, "{p:?}");
        assert!(p.y >= 0.0 && p.y + p.h <= 1.0, "{p:?}");
        assert_eq!(p.w, 1.0);
        assert!((p.h - 0.1).abs() < 1e-6);
        // Decoding clamps too.
        let bytes = br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"","x":0.9905,"y":0,"w":0.01,"h":1}]}"#;
        let p = &decode_canvas_file(bytes).unwrap().placements[0];
        assert!(p.x + p.w <= 1.0 && p.w >= MIN_PLACEMENT_SIZE, "{p:?}");
    }

    #[test]
    fn file_codec_rejects_bad_input() {
        assert_eq!(
            decode_canvas_file(&vec![b' '; MAX_CANVAS_FILE_BYTES + 1]),
            Err(CanvasError::TooLarge)
        );
        for bad in [
            &b"garbage"[..],
            br#"{"version":1,"placements":[],"extra":1}"#,
            br#"{"placements":[]}"#,
            br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"","x":0,"y":0,"w":1,"h":1,"extra":true}]}"#,
            br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"","x":0,"y":0,"w":1,"h":1,"layout":"spiral"}]}"#,
            br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":-1,"zone_name":"","x":0,"y":0,"w":1,"h":1}]}"#,
            br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"x":0,"y":0,"w":1,"h":1}]}"#,
        ] {
            assert!(
                matches!(decode_canvas_file(bad), Err(CanvasError::Json(_))),
                "{}",
                String::from_utf8_lossy(bad)
            );
        }
        assert_eq!(
            decode_canvas_file(br#"{"version":2,"placements":[]}"#),
            Err(CanvasError::Version(2))
        );
        let mut p = placement(0);
        p.rotation = 45;
        assert!(matches!(
            encode_canvas_file(&canvas(vec![p])),
            Err(CanvasError::Placement { .. })
        ));
    }

    fn part(zone: u32, first: u32, count: u32) -> Placement {
        Placement {
            label: format!("part {first}"),
            first,
            count,
            ..placement(zone)
        }
    }

    #[test]
    fn parts_decode_with_defaults_and_round_trip() {
        // The documented example.
        let bytes = br#"{"version":1,"placements":[{"device":"0123456789abcdef","zone":0,"zone_name":"Channel A1","label":"Front Panel","first":0,"count":7,"x":0.0,"y":0.4,"w":0.05,"h":0.3,"rotation":90,"reverse":false,"layout":"line"},{"device":"0123456789abcdef","zone":0,"zone_name":"Channel A1","label":"Graphics Card Under","first":7,"x":0.1,"y":0.9,"w":0.5,"h":0.05}]}"#;
        let c = decode_canvas_file(bytes).unwrap();
        let (a, b) = (&c.placements[0], &c.placements[1]);
        assert_eq!((a.label.as_str(), a.first, a.count), ("Front Panel", 0, 7));
        assert_eq!(
            (b.first, b.count),
            (7, 0),
            "count defaults to 0 = to the end"
        );
        assert_eq!(c.parts(ID, 0).count(), 2);
        let encoded = encode_canvas_file(&c).unwrap();
        assert_eq!(decode_canvas_file(&encoded).unwrap(), c);
        let text = String::from_utf8(encoded).unwrap();
        // Defaults are omitted in the file (first 0 here), present otherwise.
        assert!(
            text.contains(r#""label":"Front Panel","count":7,"x":"#),
            "{text}"
        );
        assert!(
            text.contains(r#""label":"Graphics Card Under","first":7,"x":"#),
            "{text}"
        );
        // Serde (the RPC shape) always carries them.
        let v = serde_json::to_value(&c.placements[1]).unwrap();
        assert_eq!(
            (v["first"].as_u64(), v["count"].as_u64()),
            (Some(7), Some(0))
        );
        let v = serde_json::to_value(placement(0)).unwrap();
        assert_eq!(v["label"], "");
        assert_eq!(
            (v["first"].as_u64(), v["count"].as_u64()),
            (Some(0), Some(0))
        );
    }

    #[test]
    fn whole_zone_files_encode_exactly_as_before_parts() {
        let c = canvas(vec![placement(0)]);
        assert_eq!(
            encode_canvas_file(&c).unwrap(),
            b"{\"version\":1,\"placements\":[{\"device\":\"0123456789abcdef\",\"zone\":0,\"zone_name\":\"Channel A1\",\"x\":0.0,\"y\":0.0,\"w\":1.0,\"h\":0.1,\"rotation\":0,\"reverse\":false,\"layout\":\"auto\"}]}\n"
        );
    }

    #[test]
    fn parts_of_one_zone_must_not_overlap() {
        // Disjoint parts, any order, plus a tail part (count 0).
        canvas(vec![
            part(0, 8, 12),
            part(0, 0, 7),
            part(0, 20, 0),
            part(1, 0, 0),
        ])
        .validate()
        .unwrap();
        // Touching is fine (half-open ranges).
        canvas(vec![part(0, 0, 7), part(0, 7, 7)])
            .validate()
            .unwrap();
        // Same ranges on another zone or device are fine.
        let mut other = part(0, 0, 7);
        other.device = "fedcba9876543210".into();
        canvas(vec![part(0, 0, 7), other, part(1, 0, 7)])
            .validate()
            .unwrap();

        let cases = [
            (vec![part(0, 0, 7), part(0, 6, 2)], 1, 0),
            (vec![part(0, 5, 2), part(0, 0, 6)], 1, 0),
            // count 0 extends to infinity.
            (vec![part(0, 3, 0), part(0, 100, 5)], 1, 0),
            (vec![part(0, 100, 5), part(0, 3, 0)], 1, 0),
            // The whole zone overlaps any part.
            (vec![part(0, 4, 2), part(1, 0, 0), placement(0)], 2, 0),
            (vec![part(0, 0, 2), part(0, 4, 2), part(0, 1, 4)], 2, 0),
        ];
        for (placements, index, other) in cases {
            let err = canvas(placements.clone()).validate().unwrap_err();
            assert_eq!(err, CanvasError::Overlap { index, other }, "{placements:?}");
            assert!(err.to_string().contains("overlaps"), "{err}");
        }
        // Same (device, zone, first) is reported as a duplicate.
        assert_eq!(
            canvas(vec![part(0, 4, 2), part(0, 4, 9)]).validate(),
            Err(CanvasError::Duplicate { index: 1 })
        );
        // Several parts per zone still count against MAX_PLACEMENTS.
        let many: Vec<Placement> = (0..=MAX_PLACEMENTS as u32).map(|i| part(0, i, 1)).collect();
        assert_eq!(
            canvas(many.clone()).validate(),
            Err(CanvasError::TooManyPlacements)
        );
        canvas(many[..MAX_PLACEMENTS].to_vec()).validate().unwrap();
    }

    #[test]
    fn part_ranges_resolve_against_the_live_zone() {
        let r = PartRange::new;
        assert_eq!(PartRange::WHOLE.resolve(19), Some((0, 19)));
        assert_eq!(PartRange::WHOLE.resolve(0), Some((0, 0)));
        assert_eq!(r(0, 7).resolve(19), Some((0, 7)));
        assert_eq!(r(7, 0).resolve(19), Some((7, 19)));
        assert_eq!(r(7, 12).resolve(19), Some((7, 19)));
        assert_eq!(r(7, 50).resolve(19), Some((7, 19)), "clamped, not stale");
        assert_eq!(r(18, 5).resolve(19), Some((18, 19)));
        assert_eq!(r(19, 1).resolve(19), None, "stale");
        assert_eq!(r(19, 0).resolve(19), None, "stale");
        assert_eq!(r(0, 5).resolve(0), Some((0, 0)));
        assert_eq!(
            r(MAX_PART_FIRST, MAX_PART_COUNT).resolve(usize::MAX),
            Some((8191, 16383))
        );
        assert!(r(1, 1).overlaps(&r(0, 0)) && !r(0, 1).overlaps(&r(1, 0)));
    }

    #[test]
    fn a_full_ascii_canvas_fits_the_file_cap() {
        // 256 whole-zone placements with 80-char ASCII names and long
        // fractions (the part fields are omitted at their defaults).
        let placements: Vec<Placement> = (0..MAX_PLACEMENTS)
            .map(|i| Placement {
                device: format!("{:016x}", i / 64),
                zone: (i % 64) as u32,
                zone_name: "n".repeat(MAX_STATUS_TEXT),
                label: String::new(),
                first: 0,
                count: 0,
                x: 0.123_456_79,
                y: 0.234_567_9,
                w: 0.345_678_9,
                h: 0.456_789_1,
                rotation: 270,
                reverse: true,
                layout: Layout::Ring,
            })
            .collect();
        let bytes = encode_canvas_file(&canvas(placements.clone())).unwrap();
        assert!(bytes.len() <= MAX_CANVAS_FILE_BYTES, "{}", bytes.len());

        // Parts with 80-char ASCII names and labels and 4-digit ranges:
        // 128 fit (≈ 44 KiB); a full 256 of them (≈ 89 KiB) does not and is
        // refused — even with empty labels (≈ 69 KiB), so a shorter label
        // cap would not help; real canvases are far smaller.
        let parted = |n: usize, label: usize| -> Vec<Placement> {
            placements[..n]
                .iter()
                .map(|p| Placement {
                    label: "l".repeat(label),
                    first: 4096,
                    count: MAX_PART_COUNT,
                    ..p.clone()
                })
                .collect()
        };
        let bytes = encode_canvas_file(&canvas(parted(128, MAX_LABEL_CHARS))).unwrap();
        assert!(bytes.len() <= MAX_CANVAS_FILE_BYTES, "{}", bytes.len());
        for label in [MAX_LABEL_CHARS, 0] {
            assert_eq!(
                encode_canvas_file(&canvas(parted(MAX_PLACEMENTS, label))),
                Err(CanvasError::TooLarge)
            );
        }
    }
}
