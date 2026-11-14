// SPDX-License-Identifier: GPL-3.0-or-later
//! Pure mapping from sources (a downsampled frame grid, audio bands) to the
//! LEDs of one zone, and assembly of a whole controller's colour array.

use kwe_openrgb::{Controller, Zone, zone_type};

use crate::color::{BLACK, Rgbf, hsv, mean, vivid_average};

/// Ambient sampling grid cap: at most 64 × 36 = 2304 samples per tick.
pub const GRID_MAX_W: usize = 64;
pub const GRID_MAX_H: usize = 36;

/// Row-major downsampled frame, `width * height == cells.len()`, both ≥ 1.
#[derive(Debug, Clone, PartialEq)]
pub struct Grid {
    width: usize,
    height: usize,
    cells: Vec<Rgbf>,
}

impl Grid {
    pub fn new(width: usize, height: usize, cells: Vec<Rgbf>) -> Option<Self> {
        (width > 0 && height > 0 && width.checked_mul(height) == Some(cells.len())).then_some(
            Self {
                width,
                height,
                cells,
            },
        )
    }

    pub fn solid(width: usize, height: usize, c: Rgbf) -> Option<Self> {
        Self::new(width, height, vec![c; width.checked_mul(height)?])
    }

    pub fn width(&self) -> usize {
        self.width
    }

    pub fn height(&self) -> usize {
        self.height
    }

    pub fn cells(&self) -> &[Rgbf] {
        &self.cells
    }

    fn region(&self, (x0, x1): (usize, usize), (y0, y1): (usize, usize)) -> Vec<Rgbf> {
        let mut out = Vec::with_capacity((x1 - x0) * (y1 - y0));
        for y in y0..y1 {
            out.extend_from_slice(&self.cells[y * self.width + x0..y * self.width + x1]);
        }
        out
    }
}

/// Grid dimensions for a `width × height` frame: never more cells than the
/// frame has pixels and never more than the cap.
pub fn grid_dims(width: u32, height: u32) -> (usize, usize) {
    (
        (width as usize).clamp(1, GRID_MAX_W),
        (height as usize).clamp(1, GRID_MAX_H),
    )
}

/// Half-open source span `[start, end)` covered by output `i` of `n` when
/// `n` outputs are spread over `len` inputs. Never empty for `len ≥ 1`;
/// outputs share an input when `n > len`.
pub fn span(i: usize, n: usize, len: usize) -> (usize, usize) {
    if len == 0 || n == 0 {
        return (0, 0);
    }
    let i = i.min(n - 1);
    let start = (i * len / n).min(len - 1);
    let end = ((i + 1) * len / n).clamp(start + 1, len);
    (start, end)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ZoneShape {
    Single,
    Linear,
    /// Row-major zone-local LED indexes; `u32::MAX` (or any index ≥ the
    /// zone's LED count) marks an empty cell.
    Matrix {
        height: usize,
        width: usize,
        cells: Vec<u32>,
    },
}

/// Classifies a zone. A matrix zone without a usable map falls back to
/// linear; unknown zone types are treated as linear.
pub fn zone_shape(zone: &Zone) -> ZoneShape {
    match (zone.kind, &zone.matrix) {
        (zone_type::SINGLE, _) => ZoneShape::Single,
        (zone_type::MATRIX, Some(m))
            if m.height > 0
                && m.width > 0
                && (m.height as usize).checked_mul(m.width as usize) == Some(m.cells.len()) =>
        {
            ZoneShape::Matrix {
                height: m.height as usize,
                width: m.width as usize,
                cells: m.cells.clone(),
            }
        }
        _ => ZoneShape::Linear,
    }
}

fn place_matrix(
    height: usize,
    width: usize,
    cells: &[u32],
    leds: usize,
    fill: Rgbf,
    mut cell_color: impl FnMut(usize, usize) -> Rgbf,
) -> Vec<Rgbf> {
    let mut out = vec![fill; leds];
    for r in 0..height {
        for c in 0..width {
            let idx = cells[r * width + c] as usize;
            if idx < leds {
                out[idx] = cell_color(r, c);
            }
        }
    }
    out
}

/// Ambient colours for one zone of `leds` LEDs:
/// * single → chroma-weighted average of the whole frame;
/// * linear → LED `i` takes the chroma-weighted average of its share of
///   the frame's columns (left → right), full height;
/// * matrix → each cell takes the mean of its box of the grid; LEDs absent
///   from the map take the whole-frame colour.
pub fn ambient_zone(grid: &Grid, shape: &ZoneShape, leds: usize) -> Vec<Rgbf> {
    if leds == 0 {
        return Vec::new();
    }
    match shape {
        ZoneShape::Single => vec![vivid_average(grid.cells.iter()); leds],
        ZoneShape::Linear => (0..leds)
            .map(|i| {
                let cols = span(i, leds, grid.width);
                vivid_average(grid.region(cols, (0, grid.height)).iter())
            })
            .collect(),
        ZoneShape::Matrix {
            height,
            width,
            cells,
        } => {
            let fill = vivid_average(grid.cells.iter());
            place_matrix(*height, *width, cells, leds, fill, |r, c| {
                let cols = span(c, *width, grid.width);
                let rows = span(r, *height, grid.height);
                mean(grid.region(cols, rows).iter())
            })
        }
    }
}

/// Mono raw bands: `mean(left, right)`, clamped to `0..=1`, at the
/// pipeline's own (small) scale — see [`window_level`]. Non-finite values
/// count as 0. Mismatched lengths use the shorter.
pub fn mono_raw(left: &[f32], right: &[f32]) -> Vec<f32> {
    left.iter()
        .zip(right)
        .map(|(l, r)| {
            let v = (l + r) * 0.5;
            if v.is_finite() {
                v.clamp(0.0, 1.0)
            } else {
                0.0
            }
        })
        .collect()
}

/// Loudness of one analysis window: the sum of its mono raw bands.
///
/// `kwe_core::audio::analyze_stereo` divides each band's windowed |sample|
/// sum by the WHOLE window length, so the bands of one window add up to
/// the window's mean Hann-weighted |x| ≈ 0.43 × its RMS for noise-like
/// music — independent of the band count (16/32/64) and window length.
/// A single band is that divided by the band count: about 100× below the
/// `0..1` range the old worker assumed (review fixes D, M1).
pub fn window_level(raw: &[f32]) -> f32 {
    raw.iter().sum()
}

/// Automatic gain for display (review fixes D, M1). Tracks a running peak
/// of the loudest band, expressed per band count (`max(raw) × bands`, so
/// it is on the [`window_level`] scale): instant attack, exponential decay
/// of [`AutoGain::DECAY_DB_PER_S`], never below [`AutoGain::FLOOR`].
/// Bands are shown as `sqrt(raw × bands / peak)` (the perceptual lift the
/// worker always used), so the loudest recent band is full scale whatever
/// the playback volume.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AutoGain {
    peak: f32,
}

impl Default for AutoGain {
    fn default() -> Self {
        Self { peak: Self::FLOOR }
    }
}

impl AutoGain {
    /// Running-peak decay: 10 dB per second. A quiet passage 20 dB below a
    /// loud one is back at full scale within 2 s, 30 dB below within 3 s;
    /// between beats (≤ 0.5 s) the reference falls ≤ 5 dB, so beats still
    /// read as beats.
    pub const DECAY_DB_PER_S: f32 = 10.0;
    /// Reference floor, `max(raw) × bands` units: 6.4e-3 is the loudest
    /// band of −37 dBFS noise. Quieter material is shown below full scale
    /// instead of being amplified (a frame just above the silence floor
    /// peaks at ≈ 37 %, digital silence is black). −40 dBFS noise: loudest
    /// display band ≈ 93 % per frame (peak 99 %), brightest spectrum LED
    /// ≈ 85 % (216/255; `LED_PROTOCOL_V1.md` §Audio levels).
    pub const FLOOR: f32 = 6.4e-3;

    /// The current reference (tests, diagnostics).
    pub fn peak(&self) -> f32 {
        self.peak
    }

    /// Advances the reference by `dt` seconds and returns the display
    /// bands for `raw`. `sound == false` (a frame under the silence floor)
    /// lets the reference decay and shows black.
    pub fn step(&mut self, dt: f32, raw: &[f32], sound: bool) -> Vec<f32> {
        let dt = if dt.is_finite() { dt.max(0.0) } else { 0.0 };
        self.peak *= 10f32.powf(-Self::DECAY_DB_PER_S * dt / 20.0);
        if !sound {
            self.peak = self.peak.max(Self::FLOOR);
            return vec![0.0; raw.len()];
        }
        let n = raw.len() as f32;
        let loudest = raw.iter().copied().fold(0.0f32, f32::max) * n;
        self.peak = self.peak.max(loudest).max(Self::FLOOR);
        raw.iter()
            .map(|v| (v * n / self.peak).clamp(0.0, 1.0).sqrt())
            .collect()
    }
}

/// Bass energy: mean of the lowest eighth of the bands (at least 2).
pub fn bass_energy(bands: &[f32]) -> f32 {
    if bands.is_empty() {
        return 0.0;
    }
    let n = (bands.len() / 8).max(2).min(bands.len());
    (bands[..n].iter().sum::<f32>() / n as f32).clamp(0.0, 1.0)
}

fn band_level(bands: &[f32], i: usize, n: usize) -> f32 {
    let (a, b) = span(i, n, bands.len());
    if a >= b {
        return 0.0;
    }
    bands[a..b].iter().sum::<f32>() / (b - a) as f32
}

/// Hue across a spectrum: bass blue (240°) → treble red (0°).
fn spectrum_hue(i: usize, n: usize) -> f32 {
    if n <= 1 {
        return 240.0;
    }
    240.0 * (1.0 - i as f32 / (n - 1) as f32)
}

/// Spectrum colours for one zone:
/// * single → bass pulse: hue purple → red as energy rises, value = energy;
/// * linear → LEDs spread across the bands, hue by position, value = level;
/// * matrix → one bar per column (bands spread over columns), lit from the
///   bottom row up, the top cell partially.
pub fn spectrum_zone(bands: &[f32], shape: &ZoneShape, leds: usize) -> Vec<Rgbf> {
    if leds == 0 {
        return Vec::new();
    }
    if bands.is_empty() {
        return vec![BLACK; leds];
    }
    match shape {
        ZoneShape::Single => {
            let e = bass_energy(bands);
            vec![hsv(270.0 * (1.0 - e), 1.0, e); leds]
        }
        ZoneShape::Linear => (0..leds)
            .map(|i| hsv(spectrum_hue(i, leds), 1.0, band_level(bands, i, leds)))
            .collect(),
        ZoneShape::Matrix {
            height,
            width,
            cells,
        } => {
            let levels: Vec<f32> = (0..*width).map(|c| band_level(bands, c, *width)).collect();
            place_matrix(*height, *width, cells, leds, BLACK, |r, c| {
                let from_bottom = (*height - 1 - r) as f32;
                let fill = (levels[c] * *height as f32 - from_bottom).clamp(0.0, 1.0);
                hsv(spectrum_hue(c, *width), 1.0, fill)
            })
        }
    }
}

// ---------------------------------------------------------------------------
// Lighting canvas (slice C2): a zone placed on the frame samples only its
// placement rect. Contract: `docs/LED_PROTOCOL_V1.md` §Canvas mapping.
// ---------------------------------------------------------------------------

/// Axis-aligned box in normalised canvas coordinates (`0..=1`, origin
/// top-left).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NBox {
    pub x0: f32,
    pub y0: f32,
    pub x1: f32,
    pub y1: f32,
}

impl NBox {
    /// Clamped inside the canvas.
    fn clamped(self) -> Self {
        let c = |v: f32| v.clamp(0.0, 1.0);
        Self {
            x0: c(self.x0),
            y0: c(self.y0),
            x1: c(self.x1),
            y1: c(self.y1),
        }
    }

    pub fn centre_x(&self) -> f32 {
        (self.x0 + self.x1) * 0.5
    }

    /// The `(i, n)` slice of this box along x or y.
    fn slice(&self, horizontal: bool, i: usize, n: usize) -> Self {
        let (t0, t1) = (i as f32 / n as f32, (i + 1) as f32 / n as f32);
        if horizontal {
            let w = self.x1 - self.x0;
            Self {
                x0: self.x0 + w * t0,
                x1: self.x0 + w * t1,
                ..*self
            }
        } else {
            let h = self.y1 - self.y0;
            Self {
                y0: self.y0 + h * t0,
                y1: self.y0 + h * t1,
                ..*self
            }
        }
    }

    /// Cell `(r, c)` of a `rows × cols` grid laid over this box.
    fn cell(&self, r: usize, c: usize, rows: usize, cols: usize) -> Self {
        self.slice(true, c, cols).slice(false, r, rows)
    }

    /// Grid cells `((x0, x1), (y0, y1))` covered: inside the grid, never
    /// empty.
    pub fn cells(&self, width: usize, height: usize) -> ((usize, usize), (usize, usize)) {
        (
            unit_span(self.x0, self.x1, width),
            unit_span(self.y0, self.y1, height),
        )
    }
}

/// Half-open index span of `[a, b]` (normalised) over `len` units: inside
/// `0..len`, never empty for `len ≥ 1`. A tiny tolerance keeps float
/// rounding from widening a span by one unit.
fn unit_span(a: f32, b: f32, len: usize) -> (usize, usize) {
    if len == 0 {
        return (0, 0);
    }
    const TOL: f32 = 1e-4;
    let l = len as f32;
    let lo = (a * l + TOL).floor().clamp(0.0, l - 1.0) as usize;
    let hi = (b * l - TOL).ceil().clamp(0.0, l) as usize;
    (lo, hi.max(lo + 1))
}

/// Where one LED of a placed zone samples.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Spot {
    /// Sample `area`. `mean`: plain mean (matrix cells, as unplaced matrix
    /// zones) instead of the chroma-weighted average. `bar`: matrix cell
    /// `(row from the bottom, rows)` in canvas orientation, for the
    /// spectrum bars.
    Area {
        area: NBox,
        mean: bool,
        bar: Option<(usize, usize)>,
    },
    /// A matrix LED absent from the map: the rect's colour (ambient), dark
    /// (spectrum) — as unplaced matrix zones do with the whole frame.
    Hole,
}

/// Per-LED sample geometry of one placed zone, computed once per
/// (inventory, canvas) change. Independent of the grid size, so it also
/// serves `spectrum`, which needs no frame.
#[derive(Debug, Clone, PartialEq)]
pub struct ZonePlan {
    rect: NBox,
    spots: Vec<Spot>,
}

impl ZonePlan {
    pub fn len(&self) -> usize {
        self.spots.len()
    }

    pub fn is_empty(&self) -> bool {
        self.spots.is_empty()
    }

    pub fn spots(&self) -> &[Spot] {
        &self.spots
    }

    pub fn rect(&self) -> NBox {
        self.rect
    }
}

/// Builds the sample geometry for a zone of `leds` LEDs and `shape` placed
/// by `p` (validated and normalised by the protocol decoder):
/// * single-type zones and one-LED zones: the whole rect, whatever the
///   layout;
/// * `auto` on a matrix zone: the matrix map over the rect (mirrored
///   left↔right first when `reverse`, then turned clockwise by `rotation`);
/// * `ring`: LEDs in index order on the inscribed ellipse;
/// * otherwise (`auto` on a linear zone, `line` on any zone — a matrix zone
///   then ignores its map and uses LED index order): a line along the
///   rotation's direction.
pub fn plan_zone(p: &kwe_led_protocol::Placement, shape: &ZoneShape, leds: usize) -> ZonePlan {
    use kwe_led_protocol::Layout;
    let rect = NBox {
        x0: p.x,
        y0: p.y,
        x1: p.x + p.w,
        y1: p.y + p.h,
    }
    .clamped();
    let whole = Spot::Area {
        area: rect,
        mean: false,
        bar: None,
    };
    let spots = if leds == 0 {
        Vec::new()
    } else if leds == 1 || *shape == ZoneShape::Single {
        vec![whole; leds]
    } else {
        match (shape, p.layout) {
            (
                ZoneShape::Matrix {
                    height,
                    width,
                    cells,
                },
                Layout::Auto,
            ) => matrix_spots(rect, *height, *width, cells, leds, p.rotation, p.reverse),
            (_, Layout::Ring) => ring_spots(rect, leds, p.rotation, p.reverse),
            _ => line_spots(rect, leds, p.rotation, p.reverse),
        }
    };
    ZonePlan { rect, spots }
}

/// LED `i` takes slice `i` of the rect along the rotation's direction:
/// 0° left→right, 90° top→bottom, 180° right→left, 270° bottom→top;
/// `reverse` flips the LED order.
fn line_spots(rect: NBox, n: usize, rotation: u16, reverse: bool) -> Vec<Spot> {
    (0..n)
        .map(|i| {
            let pos = if reverse { n - 1 - i } else { i };
            let slot = match rotation {
                180 | 270 => n - 1 - pos,
                _ => pos,
            };
            let horizontal = matches!(rotation, 0 | 180);
            Spot::Area {
                area: rect.slice(horizontal, slot, n),
                mean: false,
                bar: None,
            }
        })
        .collect()
}

/// LED `i` sits at `start + i/n · 360°` on the ellipse inscribed in the
/// rect, clockwise (`reverse`: counter-clockwise); `rotation` is the start
/// (0° top, 90° right, 180° bottom, 270° left). Each samples a box of a
/// quarter of the rect's width and height around its point, clamped to
/// the canvas (never empty once mapped to grid cells).
fn ring_spots(rect: NBox, n: usize, rotation: u16, reverse: bool) -> Vec<Spot> {
    let (cx, cy) = ((rect.x0 + rect.x1) * 0.5, (rect.y0 + rect.y1) * 0.5);
    let (rx, ry) = ((rect.x1 - rect.x0) * 0.5, (rect.y1 - rect.y0) * 0.5);
    let dir = if reverse { -1.0 } else { 1.0 };
    (0..n)
        .map(|i| {
            let deg = f32::from(rotation) + dir * 360.0 * i as f32 / n as f32;
            let (s, c) = deg.to_radians().sin_cos();
            let (px, py) = (cx + rx * s, cy - ry * c);
            let (hx, hy) = (rx * 0.25, ry * 0.25);
            Spot::Area {
                area: NBox {
                    x0: px - hx,
                    y0: py - hy,
                    x1: px + hx,
                    y1: py + hy,
                }
                .clamped(),
                mean: false,
                bar: None,
            }
        })
        .collect()
}

/// The matrix map over the rect: cell `(r, c)` of the `height × width`
/// map, mirrored (`reverse`) and turned clockwise by `rotation`, takes its
/// box of the rect. LEDs absent from the map are holes.
fn matrix_spots(
    rect: NBox,
    height: usize,
    width: usize,
    cells: &[u32],
    leds: usize,
    rotation: u16,
    reverse: bool,
) -> Vec<Spot> {
    let (rows, cols) = match rotation {
        90 | 270 => (width, height),
        _ => (height, width),
    };
    let mut spots = vec![Spot::Hole; leds];
    for r in 0..height {
        for c in 0..width {
            let idx = cells[r * width + c] as usize;
            if idx >= leds {
                continue;
            }
            let c = if reverse { width - 1 - c } else { c };
            let (dr, dc) = match rotation {
                90 => (c, height - 1 - r),
                180 => (height - 1 - r, width - 1 - c),
                270 => (width - 1 - c, r),
                _ => (r, c),
            };
            spots[idx] = Spot::Area {
                area: rect.cell(dr, dc, rows, cols),
                mean: true,
                bar: Some((rows - 1 - dr, rows)),
            };
        }
    }
    spots
}

/// Ambient colours for a placed zone: each LED averages its area of the
/// grid (chroma-weighted, plain mean for matrix cells); holes take the
/// rect's chroma-weighted average.
pub fn ambient_placed(grid: &Grid, plan: &ZonePlan) -> Vec<Rgbf> {
    let sample = |area: &NBox, plain: bool| {
        let (cols, rows) = area.cells(grid.width, grid.height);
        let region = grid.region(cols, rows);
        if plain {
            mean(region.iter())
        } else {
            vivid_average(region.iter())
        }
    };
    let mut fill = None;
    plan.spots
        .iter()
        .map(|spot| match spot {
            Spot::Area { area, mean, .. } => sample(area, *mean),
            Spot::Hole => *fill.get_or_insert_with(|| sample(&plan.rect, false)),
        })
        .collect()
}

/// Mean of the bands under the normalised x-extent `[x0, x1]` (x = 0
/// bass, 1 treble; never empty).
fn band_level_at(bands: &[f32], x0: f32, x1: f32) -> f32 {
    let (a, b) = unit_span(x0, x1, bands.len());
    if a >= b {
        return 0.0;
    }
    bands[a..b].iter().sum::<f32>() / (b - a) as f32
}

/// Spectrum colours for a placed zone: one spectrum across the whole
/// canvas. An LED shows the bands under its area's x-extent (x = 0 bass →
/// x = 1 treble) with the hue of its x-centre (blue → red, as unplaced
/// zones); matrix cells draw bars lit from the canvas bottom of the rect
/// up (top cell partial); holes stay dark.
pub fn spectrum_placed(bands: &[f32], plan: &ZonePlan) -> Vec<Rgbf> {
    if bands.is_empty() {
        return vec![BLACK; plan.len()];
    }
    plan.spots
        .iter()
        .map(|spot| match spot {
            Spot::Area { area, bar, .. } => {
                let level = band_level_at(bands, area.x0, area.x1);
                let value = match bar {
                    None => level,
                    Some((from_bottom, rows)) => {
                        (level * *rows as f32 - *from_bottom as f32).clamp(0.0, 1.0)
                    }
                };
                hsv(240.0 * (1.0 - area.centre_x().clamp(0.0, 1.0)), 1.0, value)
            }
            Spot::Hole => BLACK,
        })
        .collect()
}

/// The placed parts of one zone of `leds` LEDs: each part is a plan over
/// its own LED sub-range `[start, start + plan.len())`, sorted by start and
/// disjoint. LEDs no part covers keep the unplaced mapping (computed for
/// the whole zone, so they show exactly what an unplaced zone gives them).
/// A single whole-zone part is today's placed zone.
#[derive(Debug, Clone, PartialEq)]
pub struct ZoneParts {
    leds: usize,
    parts: Vec<(usize, ZonePlan)>,
}

impl ZoneParts {
    /// Builds the parts of a zone of `leds` LEDs and `shape` from
    /// `(placement, [start, end))` pairs (ranges already resolved with
    /// `PartRange::resolve`, disjoint — the protocol rejects overlaps). A
    /// part that is not the whole zone of a matrix zone uses LED index order
    /// (as `line`/`ring` on a matrix zone do); single-type zones and one-LED
    /// parts take the whole rect.
    pub fn new(
        leds: usize,
        shape: &ZoneShape,
        mut parts: Vec<(&kwe_led_protocol::Placement, (usize, usize))>,
    ) -> Self {
        parts.sort_by_key(|(_, (a, _))| *a);
        let mut out: Vec<(usize, ZonePlan)> = Vec::with_capacity(parts.len());
        let mut covered = 0usize;
        for (p, (a, b)) in parts {
            let (a, b) = (a.min(leds), b.min(leds));
            // Defensive: overlaps cannot pass validation; skip any anyway.
            if a < covered || (b <= a && leds > 0) {
                continue;
            }
            let whole = a == 0 && b == leds;
            let part_shape = match shape {
                ZoneShape::Matrix { .. } if !whole => ZoneShape::Linear,
                other => other.clone(),
            };
            out.push((a, plan_zone(p, &part_shape, b - a)));
            covered = b;
        }
        Self { leds, parts: out }
    }

    /// LEDs of the zone the parts were built for.
    pub fn leds(&self) -> usize {
        self.leds
    }

    pub fn parts(&self) -> &[(usize, ZonePlan)] {
        &self.parts
    }

    /// Every LED of the zone lies in a part.
    fn covers_all(&self) -> bool {
        self.parts.iter().map(|(_, p)| p.len()).sum::<usize>() == self.leds
    }

    /// Fills the zone: the unplaced colours (only computed when an LED is
    /// uncovered), then each part's colours over its sub-range.
    fn assemble(
        &self,
        unplaced: impl FnOnce() -> Vec<Rgbf>,
        mut placed: impl FnMut(&ZonePlan) -> Vec<Rgbf>,
    ) -> Vec<Rgbf> {
        let mut out = if self.covers_all() {
            vec![BLACK; self.leds]
        } else {
            let mut v = unplaced();
            v.resize(self.leds, BLACK);
            v
        };
        for (start, plan) in &self.parts {
            for (o, c) in out[*start..].iter_mut().zip(placed(plan)) {
                *o = c;
            }
        }
        out
    }
}

/// Ambient colours for a zone with placed parts ([`ZoneParts`]): parts as
/// [`ambient_placed`], uncovered LEDs as [`ambient_zone`] of the whole zone.
pub fn ambient_parts(grid: &Grid, shape: &ZoneShape, parts: &ZoneParts) -> Vec<Rgbf> {
    parts.assemble(
        || ambient_zone(grid, shape, parts.leds),
        |plan| ambient_placed(grid, plan),
    )
}

/// Spectrum colours for a zone with placed parts: parts as
/// [`spectrum_placed`], uncovered LEDs as [`spectrum_zone`] of the whole
/// zone.
pub fn spectrum_parts(bands: &[f32], shape: &ZoneShape, parts: &ZoneParts) -> Vec<Rgbf> {
    parts.assemble(
        || spectrum_zone(bands, shape, parts.leds),
        |plan| spectrum_placed(bands, plan),
    )
}

/// Assembles a controller's full LED array (`controller.leds.len()`
/// entries) zone by zone in zone order, asking `zone_colors(shape, n)` for
/// each zone's `n` LEDs. LEDs not covered by any zone (inconsistent server
/// data) stay black; a controller without zones is one linear zone.
pub fn controller_colors(
    controller: &Controller,
    mut zone_colors: impl FnMut(&ZoneShape, usize) -> Vec<Rgbf>,
) -> Vec<Rgbf> {
    controller_colors_by_zone(controller, |_, shape, n| zone_colors(shape, n))
}

/// [`controller_colors`] that also passes the zone index (`None` for the
/// implicit zone of a controller without zones).
pub fn controller_colors_by_zone(
    controller: &Controller,
    mut zone_colors: impl FnMut(Option<usize>, &ZoneShape, usize) -> Vec<Rgbf>,
) -> Vec<Rgbf> {
    let total = controller.leds.len();
    let mut out = vec![BLACK; total];
    if controller.zones.is_empty() {
        let v = zone_colors(None, &ZoneShape::Linear, total);
        for (o, c) in out.iter_mut().zip(v) {
            *o = c;
        }
        return out;
    }
    let mut offset = 0usize;
    for (index, zone) in controller.zones.iter().enumerate() {
        let n = zone.leds_count as usize;
        let Some(end) = offset.checked_add(n).filter(|e| *e <= total) else {
            break;
        };
        let colors = zone_colors(Some(index), &zone_shape(zone), n);
        for (o, c) in out[offset..end].iter_mut().zip(colors) {
            *o = c;
        }
        offset = end;
    }
    out
}

/// LED index range `[start, end)` of zone `zone` in the controller's LED
/// array, by the same rules as [`controller_colors`]; `None` when the zone
/// does not exist or does not fit.
pub fn zone_range(controller: &Controller, zone: usize) -> Option<(usize, usize)> {
    let total = controller.leds.len();
    let mut offset = 0usize;
    for (index, z) in controller.zones.iter().enumerate() {
        let end = offset
            .checked_add(z.leds_count as usize)
            .filter(|e| *e <= total)?;
        if index == zone {
            return Some((offset, end));
        }
        offset = end;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use kwe_openrgb::{ControllerId, Led, MatrixMap};

    const RED: Rgbf = Rgbf::new(1.0, 0.0, 0.0);
    const BLUE: Rgbf = Rgbf::new(0.0, 0.0, 1.0);

    fn close(a: Rgbf, b: Rgbf) -> bool {
        (a.r - b.r).abs() < 1e-3 && (a.g - b.g).abs() < 1e-3 && (a.b - b.b).abs() < 1e-3
    }

    /// Left half red, right half blue.
    fn split_grid(w: usize, h: usize) -> Grid {
        let cells = (0..w * h)
            .map(|i| if i % w < w / 2 { RED } else { BLUE })
            .collect();
        Grid::new(w, h, cells).unwrap()
    }

    #[test]
    fn grid_validates_and_dims_are_capped() {
        assert!(Grid::new(0, 1, vec![]).is_none());
        assert!(Grid::new(2, 2, vec![BLACK; 3]).is_none());
        assert_eq!(grid_dims(1920, 1080), (64, 36));
        assert_eq!(grid_dims(8, 4), (8, 4));
        assert_eq!(grid_dims(0, 0), (1, 1));
    }

    #[test]
    fn spans_cover_everything_and_are_never_empty() {
        for len in 1..20 {
            for n in 1..40 {
                let mut covered = vec![false; len];
                for i in 0..n {
                    let (a, b) = span(i, n, len);
                    assert!(a < b && b <= len, "len {len} n {n} i {i}");
                    covered[a..b].iter_mut().for_each(|c| *c = true);
                }
                assert!(covered.iter().all(|c| *c), "len {len} n {n}");
            }
        }
        assert_eq!(span(0, 0, 5), (0, 0));
        assert_eq!(span(99, 4, 8), (6, 8), "index clamps");
    }

    #[test]
    fn ambient_linear_follows_horizontal_axis() {
        let g = split_grid(8, 2);
        let out = ambient_zone(&g, &ZoneShape::Linear, 4);
        assert!(close(out[0], RED) && close(out[1], RED));
        assert!(close(out[2], BLUE) && close(out[3], BLUE));
        // More LEDs than columns still maps monotonically.
        let out = ambient_zone(&g, &ZoneShape::Linear, 20);
        assert!(close(out[0], RED) && close(out[19], BLUE));
        assert!(ambient_zone(&g, &ZoneShape::Linear, 0).is_empty());
    }

    #[test]
    fn ambient_single_is_one_colour() {
        let g = Grid::solid(4, 4, RED).unwrap();
        assert_eq!(ambient_zone(&g, &ZoneShape::Single, 3), vec![RED; 3]);
        let g = split_grid(4, 4);
        let c = ambient_zone(&g, &ZoneShape::Single, 1)[0];
        assert!(close(c, Rgbf::new(0.5, 0.0, 0.5)), "{c:?}");
    }

    #[test]
    fn ambient_matrix_maps_cells_and_skips_holes() {
        let g = split_grid(8, 4);
        let shape = ZoneShape::Matrix {
            height: 1,
            width: 3,
            // LED 2 at the left, LED 0 at the right, a hole in the middle.
            cells: vec![2, u32::MAX, 0],
        };
        let out = ambient_zone(&g, &shape, 4);
        assert!(close(out[2], RED));
        assert!(close(out[0], BLUE));
        // LEDs 1 and 3 are not in the map: whole-frame colour.
        assert!(close(out[1], Rgbf::new(0.5, 0.0, 0.5)));
        assert!(close(out[3], out[1]));
        // Out-of-range indexes are ignored, never panic.
        let shape = ZoneShape::Matrix {
            height: 1,
            width: 1,
            cells: vec![7],
        };
        assert_eq!(ambient_zone(&g, &shape, 2).len(), 2);
    }

    #[test]
    fn audio_helpers() {
        let raw = mono_raw(&[1.0, 0.0, f32::NAN, 4.0], &[0.0, 0.0, 0.0, 4.0]);
        assert_eq!(raw, vec![0.5, 0.0, 0.0, 1.0]);
        assert_eq!(window_level(&raw), 1.5);
        assert_eq!(bass_energy(&[]), 0.0);
        let mut b = vec![0.0; 16];
        b[0] = 1.0;
        b[1] = 1.0;
        assert_eq!(bass_energy(&b), 1.0);
        b[0] = 0.0;
        assert_eq!(bass_energy(&b), 0.5);
        assert_eq!(bass_energy(&[0.4]), 0.4);
    }

    /// M1: instant attack, 10 dB/s decay, floor, silence shows black.
    #[test]
    fn auto_gain_attack_decay_floor() {
        let mut g = AutoGain::default();
        assert_eq!(g.peak(), AutoGain::FLOOR);
        // A loud frame (−10 dBFS scale) is full scale at once.
        let loud = vec![0.003f32; 64];
        let out = g.step(0.05, &loud, true);
        assert!(out.iter().all(|v| (*v - 1.0).abs() < 1e-6), "{out:?}");
        assert!((g.peak() - 0.003 * 64.0).abs() < 1e-6);
        // 20 dB quieter: dim at first, full scale again after 2 s.
        let quiet = vec![0.0003f32; 64];
        let first = g.step(0.05, &quiet, true)[0];
        assert!(first < 0.4, "{first}");
        for _ in 0..40 {
            g.step(0.05, &quiet, true);
        }
        assert!(g.step(0.05, &quiet, true)[0] > 0.99);
        // Silence: black, and the reference decays to the floor, no lower.
        assert!(g.step(10.0, &quiet, false).iter().all(|v| *v == 0.0));
        assert_eq!(g.peak(), AutoGain::FLOOR);
        // Near-silence is not amplified to full scale.
        let faint = vec![1.5e-5f32; 64];
        let v = g.step(0.05, &faint, true)[0];
        assert!(v < 0.4, "{v}");
        // Non-finite dt never poisons the reference.
        g.step(f32::NAN, &faint, true);
        assert!(g.peak().is_finite());
    }

    #[test]
    fn spectrum_zones_react_to_bands() {
        let silent = vec![0.0; 16];
        let mut loud_bass = vec![0.0; 16];
        loud_bass[..2].fill(1.0);
        // Single: bass pulse.
        assert_eq!(spectrum_zone(&silent, &ZoneShape::Single, 1)[0], BLACK);
        let c = spectrum_zone(&loud_bass, &ZoneShape::Single, 1)[0];
        assert!(c.max_channel() > 0.99 && c.r > 0.99, "{c:?}");
        // Linear: only the bass end lights.
        let out = spectrum_zone(&loud_bass, &ZoneShape::Linear, 8);
        assert!(out[0].max_channel() > 0.99);
        assert!(out[7].max_channel() < 1e-6);
        // Empty bands → black.
        assert_eq!(spectrum_zone(&[], &ZoneShape::Linear, 3), vec![BLACK; 3]);
    }

    #[test]
    fn spectrum_matrix_draws_bars_from_the_bottom() {
        // 2 columns, 4 rows; column 0 at level 0.5, column 1 silent.
        let shape = ZoneShape::Matrix {
            height: 4,
            width: 2,
            cells: (0..8).collect(),
        };
        let out = spectrum_zone(&[0.5, 0.0], &shape, 8);
        let lit = |r: usize, c: usize| out[r * 2 + c].max_channel();
        assert!(lit(3, 0) > 0.99 && lit(2, 0) > 0.99, "bottom two lit");
        assert!(lit(1, 0) < 1e-6 && lit(0, 0) < 1e-6, "top two dark");
        assert!((0..4).all(|r| lit(r, 1) < 1e-6));
    }

    fn zone(kind: i32, leds: u32, matrix: Option<MatrixMap>) -> Zone {
        Zone {
            name: "z".into(),
            kind,
            leds_min: leds,
            leds_max: leds,
            leds_count: leds,
            matrix,
            segments: Vec::new(),
            flags: 0,
        }
    }

    #[test]
    fn zone_shapes_classify_and_fall_back() {
        assert_eq!(
            zone_shape(&zone(zone_type::SINGLE, 1, None)),
            ZoneShape::Single
        );
        assert_eq!(
            zone_shape(&zone(zone_type::LINEAR, 4, None)),
            ZoneShape::Linear
        );
        assert_eq!(zone_shape(&zone(99, 4, None)), ZoneShape::Linear);
        assert_eq!(
            zone_shape(&zone(zone_type::MATRIX, 4, None)),
            ZoneShape::Linear
        );
        let bad = MatrixMap {
            height: 2,
            width: 2,
            cells: vec![0, 1, 2],
        };
        assert_eq!(
            zone_shape(&zone(zone_type::MATRIX, 4, Some(bad))),
            ZoneShape::Linear
        );
        let good = MatrixMap {
            height: 1,
            width: 2,
            cells: vec![1, 0],
        };
        assert!(matches!(
            zone_shape(&zone(zone_type::MATRIX, 2, Some(good))),
            ZoneShape::Matrix { .. }
        ));
    }

    fn controller(zones: Vec<Zone>, leds: usize) -> Controller {
        Controller {
            id: ControllerId::new(0),
            kind: 0,
            name: "c".into(),
            vendor: String::new(),
            description: String::new(),
            version: String::new(),
            serial: String::new(),
            location: String::new(),
            modes: Vec::new(),
            active_mode: 0,
            zones,
            leds: (0..leds)
                .map(|i| Led {
                    name: format!("{i}"),
                    value: i as u32,
                })
                .collect(),
            colors: Vec::new(),
            flags: 0,
        }
    }

    #[test]
    fn controller_assembly_respects_zone_offsets_and_bad_counts() {
        let c = controller(
            vec![
                zone(zone_type::SINGLE, 1, None),
                zone(zone_type::LINEAR, 3, None),
            ],
            4,
        );
        let out = controller_colors(&c, |shape, n| match shape {
            ZoneShape::Single => vec![RED; n],
            _ => vec![BLUE; n],
        });
        assert_eq!(out, vec![RED, BLUE, BLUE, BLUE]);
        // Zones claiming more LEDs than exist: the overflowing zone is
        // skipped and the array length is exactly the LED count.
        let c = controller(
            vec![
                zone(zone_type::LINEAR, 2, None),
                zone(zone_type::LINEAR, 9, None),
            ],
            3,
        );
        assert_eq!(
            controller_colors(&c, |_, n| vec![RED; n]),
            vec![RED, RED, BLACK]
        );
        // No zones: one linear zone over all LEDs.
        let c = controller(Vec::new(), 2);
        assert_eq!(controller_colors(&c, |_, n| vec![BLUE; n]), vec![BLUE; 2]);
    }

    // -- canvas -------------------------------------------------------------

    use kwe_led_protocol::{Layout, PartRange, Placement};

    const GREEN: Rgbf = Rgbf::new(0.0, 1.0, 0.0);
    const WHITE: Rgbf = Rgbf::new(1.0, 1.0, 1.0);

    /// 8 × 8 quadrants: top-left red, top-right blue, bottom-left green,
    /// bottom-right white.
    fn quadrants() -> Grid {
        let cells = (0..64)
            .map(|i| match (i % 8 < 4, i / 8 < 4) {
                (true, true) => RED,
                (false, true) => BLUE,
                (true, false) => GREEN,
                (false, false) => WHITE,
            })
            .collect();
        Grid::new(8, 8, cells).unwrap()
    }

    fn placed(
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        rotation: u16,
        reverse: bool,
        layout: Layout,
    ) -> Placement {
        Placement {
            device: "0123456789abcdef".into(),
            zone: 0,
            zone_name: "z".into(),
            label: String::new(),
            first: 0,
            count: 0,
            x,
            y,
            w,
            h,
            rotation,
            reverse,
            layout,
        }
    }

    fn whole(rotation: u16, reverse: bool, layout: Layout) -> Placement {
        placed(0.0, 0.0, 1.0, 1.0, rotation, reverse, layout)
    }

    fn ambient(p: &Placement, shape: &ZoneShape, n: usize) -> Vec<Rgbf> {
        ambient_placed(&quadrants(), &plan_zone(p, shape, n))
    }

    fn all_close(got: &[Rgbf], want: &[Rgbf]) -> bool {
        got.len() == want.len() && got.iter().zip(want).all(|(a, b)| close(*a, *b))
    }

    #[test]
    fn placed_single_averages_only_its_rect() {
        // Top-left quarter: pure red, although the frame is four colours.
        let p = placed(0.0, 0.0, 0.5, 0.5, 0, false, Layout::Auto);
        assert!(all_close(&ambient(&p, &ZoneShape::Single, 2), &[RED, RED]));
        // Bottom-right quarter: white. Layout is ignored for single zones.
        for layout in [Layout::Auto, Layout::Line, Layout::Ring] {
            let p = placed(0.5, 0.5, 0.5, 0.5, 90, true, layout);
            assert!(all_close(&ambient(&p, &ZoneShape::Single, 3), &[WHITE; 3]));
        }
        // A one-LED linear zone with a ring layout: the whole rect too.
        let p = placed(0.5, 0.0, 0.5, 0.5, 0, false, Layout::Ring);
        assert!(all_close(&ambient(&p, &ZoneShape::Linear, 1), &[BLUE]));
    }

    #[test]
    fn placed_line_follows_rotation_and_reverse() {
        let top = |rotation, reverse| {
            // Top half only: red left, blue right.
            ambient(
                &placed(0.0, 0.0, 1.0, 0.5, rotation, reverse, Layout::Line),
                &ZoneShape::Linear,
                2,
            )
        };
        assert!(all_close(&top(0, false), &[RED, BLUE]), "0: left→right");
        assert!(all_close(&top(180, false), &[BLUE, RED]), "180: right→left");
        assert!(all_close(&top(0, true), &[BLUE, RED]), "reverse");
        assert!(all_close(&top(180, true), &[RED, BLUE]));
        let left = |rotation, reverse| {
            // Left half only: red top, green bottom.
            ambient(
                &placed(0.0, 0.0, 0.5, 1.0, rotation, reverse, Layout::Auto),
                &ZoneShape::Linear,
                2,
            )
        };
        assert!(all_close(&left(90, false), &[RED, GREEN]), "90: top→bottom");
        assert!(
            all_close(&left(270, false), &[GREEN, RED]),
            "270: bottom→top"
        );
        assert!(all_close(&left(270, true), &[RED, GREEN]));
        // Each LED samples only its slice: 4 LEDs over the bottom row.
        let p = placed(0.0, 0.5, 1.0, 0.5, 0, false, Layout::Line);
        assert!(all_close(
            &ambient(&p, &ZoneShape::Linear, 4),
            &[GREEN, GREEN, WHITE, WHITE]
        ));
    }

    #[test]
    fn ring_leds_start_at_the_rotation_and_go_clockwise() {
        // A 4-LED fan over the whole frame: top, right, bottom, left points.
        let plan = |rotation, reverse| {
            plan_zone(
                &whole(rotation, reverse, Layout::Ring),
                &ZoneShape::Linear,
                4,
            )
        };
        let centres = |plan: &ZonePlan| -> Vec<(f32, f32)> {
            plan.spots()
                .iter()
                .map(|s| match s {
                    Spot::Area { area, .. } => {
                        ((area.x0 + area.x1) / 2.0, (area.y0 + area.y1) / 2.0)
                    }
                    Spot::Hole => panic!("hole"),
                })
                .collect()
        };
        let near = |got: (f32, f32), want: (f32, f32)| {
            (got.0 - want.0).abs() < 0.13 && (got.1 - want.1).abs() < 0.13
        };
        let (top, right, bottom, left) = ((0.5, 0.0), (1.0, 0.5), (0.5, 1.0), (0.0, 0.5));
        let cw = centres(&plan(0, false));
        for (got, want) in cw.iter().zip([top, right, bottom, left]) {
            assert!(near(*got, want), "{cw:?}");
        }
        let ccw = centres(&plan(0, true));
        for (got, want) in ccw.iter().zip([top, left, bottom, right]) {
            assert!(near(*got, want), "{ccw:?}");
        }
        for (rotation, first) in [(90, right), (180, bottom), (270, left)] {
            let c = centres(&plan(rotation, false));
            assert!(near(c[0], first), "{rotation}: {c:?}");
        }
        // Colours: rotation 90 starts on the right edge (between blue and
        // white), the third LED on the left edge (between red and green).
        let out = ambient(&whole(90, false, Layout::Ring), &ZoneShape::Linear, 4);
        // Chroma-weighted: blue 5, white 1 → (1/6, 1/6, 1).
        assert!(
            close(out[0], Rgbf::new(1.0 / 6.0, 1.0 / 6.0, 1.0)),
            "{:?}",
            out[0]
        );
        assert!(
            out[2].r > 0.3 && out[2].g > 0.3 && out[2].b < 1e-3,
            "{:?}",
            out[2]
        );
    }

    #[test]
    fn placed_matrix_rotates_and_mirrors_the_map() {
        // A 1 × 2 map: LED 0 left, LED 1 right.
        let shape = ZoneShape::Matrix {
            height: 1,
            width: 2,
            cells: vec![0, 1],
        };
        let on = |rotation, reverse| ambient(&whole(rotation, reverse, Layout::Auto), &shape, 2);
        // 0°: left / right halves of the whole frame (mean of quadrants).
        let left = Rgbf::new(0.5, 0.5, 0.0);
        let right = Rgbf::new(0.5, 0.5, 1.0);
        let top = Rgbf::new(0.5, 0.0, 0.5);
        let bottom = Rgbf::new(0.5, 1.0, 0.5);
        assert!(all_close(&on(0, false), &[left, right]));
        assert!(all_close(&on(0, true), &[right, left]), "mirrored");
        // 90° clockwise: the row stands up, LED 0 on top.
        assert!(all_close(&on(90, false), &[top, bottom]));
        assert!(all_close(&on(180, false), &[right, left]));
        assert!(all_close(&on(270, false), &[bottom, top]));
        // Mirror first, then turn: reverse + 90° puts LED 0 at the bottom.
        assert!(all_close(&on(90, true), &[bottom, top]));
        // Holes take the rect's colour; `line` ignores the map (LED order).
        let holey = ZoneShape::Matrix {
            height: 1,
            width: 2,
            cells: vec![1, u32::MAX],
        };
        let p = placed(0.0, 0.0, 0.5, 0.5, 0, false, Layout::Auto);
        assert!(all_close(&ambient(&p, &holey, 2), &[RED, RED]));
        let line = ambient(&whole(0, false, Layout::Line), &holey, 2);
        // Line spots use the chroma-weighted average (blue 5, white 1).
        assert!(all_close(
            &line,
            &[left, Rgbf::new(1.0 / 6.0, 1.0 / 6.0, 1.0)]
        ));
    }

    #[test]
    fn sample_boxes_are_clamped_and_never_empty() {
        // Tiny rects in each corner, a ring touching the canvas edges, and
        // more LEDs than grid cells: every box maps to ≥ 1 cell inside.
        let mut plans = vec![
            plan_zone(&whole(0, false, Layout::Ring), &ZoneShape::Linear, 60),
            plan_zone(&whole(90, false, Layout::Line), &ZoneShape::Linear, 300),
        ];
        for (x, y) in [(0.0, 0.0), (0.99, 0.0), (0.0, 0.99), (0.99, 0.99)] {
            plans.push(plan_zone(
                &placed(x, y, 0.01, 0.01, 0, false, Layout::Ring),
                &ZoneShape::Linear,
                8,
            ));
        }
        for (gw, gh) in [(1, 1), (8, 8), (64, 36), (3, 1)] {
            let g = Grid::solid(gw, gh, RED).unwrap();
            for plan in &plans {
                for s in plan.spots() {
                    let Spot::Area { area, .. } = s else { continue };
                    assert!(area.x0 >= 0.0 && area.x1 <= 1.0 && area.y0 >= 0.0 && area.y1 <= 1.0);
                    let ((x0, x1), (y0, y1)) = area.cells(gw, gh);
                    assert!(
                        x0 < x1 && x1 <= gw && y0 < y1 && y1 <= gh,
                        "{area:?} on {gw}x{gh}"
                    );
                }
                assert!(all_close(&ambient_placed(&g, plan), &vec![RED; plan.len()]));
            }
        }
        assert_eq!(unit_span(0.0, 1.0, 0), (0, 0));
        assert_eq!(unit_span(0.25, 0.5, 8), (2, 4), "exact edges do not widen");
    }

    #[test]
    fn placed_spectrum_spreads_one_spectrum_across_the_canvas() {
        // Bass only: a zone on the left third lights, one on the right
        // third stays dark, whatever their own orientation.
        let mut bands = vec![0.0; 16];
        bands[..4].fill(1.0);
        let left = plan_zone(
            &placed(0.0, 0.0, 0.2, 1.0, 270, true, Layout::Line),
            &ZoneShape::Linear,
            3,
        );
        let right = plan_zone(
            &placed(0.8, 0.0, 0.2, 1.0, 0, false, Layout::Line),
            &ZoneShape::Linear,
            3,
        );
        let l = spectrum_placed(&bands, &left);
        let r = spectrum_placed(&bands, &right);
        assert!(l.iter().all(|c| c.max_channel() > 0.99), "{l:?}");
        assert!(r.iter().all(|c| c.max_channel() < 1e-6), "{r:?}");
        // Hue by canvas x: left end blue, right end red (full spectrum).
        let flat = vec![1.0; 16];
        let strip = plan_zone(&whole(0, false, Layout::Line), &ZoneShape::Linear, 8);
        let out = spectrum_placed(&flat, &strip);
        assert!(out[0].b > 0.9 && out[0].r < 0.2, "{:?}", out[0]);
        assert!(out[7].r > 0.9 && out[7].b < 0.2, "{:?}", out[7]);
        // A single-LED zone shows the bands under its rect.
        let single = plan_zone(
            &placed(0.0, 0.0, 0.1, 0.1, 0, false, Layout::Auto),
            &ZoneShape::Single,
            1,
        );
        assert!(spectrum_placed(&bands, &single)[0].max_channel() > 0.99);
        // Matrix: bars rise toward the rect's canvas top, whatever the
        // map's own rotation.
        let shape = ZoneShape::Matrix {
            height: 1,
            width: 4,
            cells: vec![0, 1, 2, 3],
        };
        let half = vec![0.5; 16];
        // Turned 90°: the 4 cells stand in one column, LED 0 on top.
        let bar = spectrum_placed(
            &half,
            &plan_zone(
                &placed(0.0, 0.0, 0.1, 1.0, 90, false, Layout::Auto),
                &shape,
                4,
            ),
        );
        assert!(
            bar[3].max_channel() > 0.99 && bar[2].max_channel() > 0.99,
            "{bar:?}"
        );
        assert!(
            bar[1].max_channel() < 1e-6 && bar[0].max_channel() < 1e-6,
            "{bar:?}"
        );
        assert_eq!(spectrum_placed(&[], &strip), vec![BLACK; 8]);
    }

    #[test]
    fn zone_ranges_and_indexed_assembly_match_controller_colors() {
        let c = controller(
            vec![
                zone(zone_type::SINGLE, 1, None),
                zone(zone_type::LINEAR, 3, None),
                zone(zone_type::LINEAR, 9, None),
            ],
            4,
        );
        assert_eq!(zone_range(&c, 0), Some((0, 1)));
        assert_eq!(zone_range(&c, 1), Some((1, 4)));
        assert_eq!(zone_range(&c, 2), None, "overflowing zone");
        assert_eq!(zone_range(&c, 7), None);
        let mut seen = Vec::new();
        let out = controller_colors_by_zone(&c, |i, _, n| {
            seen.push(i);
            vec![if i == Some(1) { RED } else { BLUE }; n]
        });
        assert_eq!(out, vec![BLUE, RED, RED, RED]);
        assert_eq!(seen, vec![Some(0), Some(1)]);
        let c = controller(Vec::new(), 2);
        assert_eq!(zone_range(&c, 0), None);
        controller_colors_by_zone(&c, |i, _, n| {
            assert_eq!(i, None);
            vec![RED; n]
        });
    }

    // -----------------------------------------------------------------
    // Canvas parts: placements over a sub-range of a zone's LEDs.
    // -----------------------------------------------------------------

    fn parts_of(
        leds: usize,
        shape: &ZoneShape,
        list: &[(Placement, (u32, u32))],
    ) -> (ZoneParts, Vec<Placement>) {
        let placements: Vec<Placement> = list
            .iter()
            .map(|(p, (first, count))| Placement {
                first: *first,
                count: *count,
                ..p.clone()
            })
            .collect();
        let resolved = placements
            .iter()
            .filter_map(|p| Some((p, p.range().resolve(leds)?)))
            .collect();
        (ZoneParts::new(leds, shape, resolved), placements.clone())
    }

    #[test]
    fn two_parts_of_one_zone_map_their_own_leds_and_the_rest_is_unplaced() {
        let g = quadrants();
        // 7 LEDs: 0–1 on the top half (left→right), 2–3 on the left half
        // turned 90° (top→bottom), 4–6 uncovered.
        let (parts, _) = parts_of(
            7,
            &ZoneShape::Linear,
            &[
                (placed(0.0, 0.0, 1.0, 0.5, 0, false, Layout::Line), (0, 2)),
                (placed(0.0, 0.0, 0.5, 1.0, 90, false, Layout::Auto), (2, 2)),
            ],
        );
        let out = ambient_parts(&g, &ZoneShape::Linear, &parts);
        assert_eq!(out.len(), 7);
        assert!(all_close(&out[..4], &[RED, BLUE, RED, GREEN]), "{out:?}");
        // Uncovered LEDs: exactly what an unplaced zone gives them.
        let unplaced = ambient_zone(&g, &ZoneShape::Linear, 7);
        assert_eq!(out[4..], unplaced[4..]);
        // Same in spectrum mode.
        let bands: Vec<f32> = (0..16).map(|i| i as f32 / 16.0).collect();
        let out = spectrum_parts(&bands, &ZoneShape::Linear, &parts);
        let unplaced = spectrum_zone(&bands, &ZoneShape::Linear, 7);
        assert_eq!(out[4..], unplaced[4..]);
        assert_eq!(
            out[..2],
            spectrum_placed(&bands, &parts.parts()[0].1)[..],
            "part 0 by its own x-extent"
        );
        // Order of the placements does not matter; a gap between parts is
        // unplaced too.
        let (gap, _) = parts_of(
            7,
            &ZoneShape::Linear,
            &[
                (placed(0.0, 0.5, 1.0, 0.5, 180, false, Layout::Line), (5, 0)),
                (placed(0.5, 0.0, 0.5, 0.5, 0, false, Layout::Auto), (0, 1)),
            ],
        );
        let out = ambient_parts(&g, &ZoneShape::Linear, &gap);
        let unplaced = ambient_zone(&g, &ZoneShape::Linear, 7);
        assert!(close(out[0], BLUE));
        assert_eq!(out[1..5], unplaced[1..5]);
        assert!(all_close(&out[5..], &[WHITE, GREEN]), "180: right→left");
    }

    #[test]
    fn a_ring_part_starts_at_its_first_led_and_reverse_flips_a_part() {
        let ring = |rotation, reverse| {
            let (parts, ps) = parts_of(
                10,
                &ZoneShape::Linear,
                &[(whole(rotation, reverse, Layout::Ring), (3, 4))],
            );
            assert_eq!(parts.parts().len(), 1);
            let (start, plan) = &parts.parts()[0];
            assert_eq!(*start, 3);
            // n = the part's LED count, not the zone's.
            assert_eq!(*plan, plan_zone(&ps[0], &ZoneShape::Linear, 4));
            plan.clone()
        };
        let first_centre = |plan: &ZonePlan| match plan.spots()[0] {
            Spot::Area { area, .. } => ((area.x0 + area.x1) / 2.0, (area.y0 + area.y1) / 2.0),
            Spot::Hole => panic!("hole"),
        };
        let (x, y) = first_centre(&ring(0, false));
        assert!((x - 0.5).abs() < 0.13 && y < 0.13, "first LED at the top");
        let (x, y) = first_centre(&ring(90, false));
        assert!(x > 0.87 && (y - 0.5).abs() < 0.13, "90: first LED right");
        assert_ne!(ring(0, false), ring(0, true));

        let g = quadrants();
        let line = |reverse| {
            let (parts, _) = parts_of(
                6,
                &ZoneShape::Linear,
                &[(placed(0.0, 0.0, 1.0, 0.5, 0, reverse, Layout::Line), (2, 2))],
            );
            ambient_parts(&g, &ZoneShape::Linear, &parts)
        };
        assert!(all_close(&line(false)[2..4], &[RED, BLUE]));
        assert!(all_close(&line(true)[2..4], &[BLUE, RED]));
        assert_eq!(line(false)[..2], line(true)[..2], "uncovered unchanged");
    }

    #[test]
    fn parts_clamp_go_stale_and_a_whole_zone_part_is_the_placed_zone() {
        let g = quadrants();
        let p = placed(0.0, 0.0, 1.0, 0.5, 0, false, Layout::Line);
        // count past the end: clamped to the end (2 LEDs), not stale.
        let (parts, _) = parts_of(7, &ZoneShape::Linear, &[(p.clone(), (5, 50))]);
        assert_eq!(parts.parts()[0].0, 5);
        assert_eq!(parts.parts()[0].1.len(), 2);
        let out = ambient_parts(&g, &ZoneShape::Linear, &parts);
        assert!(all_close(&out[5..], &[RED, BLUE]));
        // first past the end: stale (resolve gives None), so no part at all.
        assert_eq!(PartRange::new(7, 1).resolve(7), None);
        let (parts, _) = parts_of(7, &ZoneShape::Linear, &[(p.clone(), (7, 0))]);
        assert!(parts.parts().is_empty());
        assert_eq!(
            ambient_parts(&g, &ZoneShape::Linear, &parts),
            ambient_zone(&g, &ZoneShape::Linear, 7)
        );
        // first 0, count 0 = the whole zone = exactly the placed zone,
        // whatever the shape; a part ending at the zone end with first 0
        // too.
        let matrix = ZoneShape::Matrix {
            height: 2,
            width: 3,
            cells: vec![0, 1, 2, 3, 4, 5],
        };
        for shape in [ZoneShape::Linear, ZoneShape::Single, matrix.clone()] {
            for (first, count) in [(0, 0), (0, 6), (0, 99)] {
                let (parts, ps) = parts_of(
                    6,
                    &shape,
                    &[(whole(90, true, Layout::Auto), (first, count))],
                );
                assert_eq!(
                    ambient_parts(&g, &shape, &parts),
                    ambient_placed(&g, &plan_zone(&ps[0], &shape, 6)),
                    "{shape:?} {first} {count}"
                );
            }
        }
        // A part of a matrix zone uses LED index order (a line).
        let (parts, ps) = parts_of(6, &matrix, &[(whole(0, false, Layout::Auto), (0, 3))]);
        assert_eq!(parts.parts()[0].1, plan_zone(&ps[0], &ZoneShape::Linear, 3));
        // A part of a single zone: every LED the whole rect; a 1-LED part
        // of a linear zone too.
        let (parts, _) = parts_of(6, &ZoneShape::Linear, &[(p.clone(), (2, 1))]);
        let out = ambient_parts(&g, &ZoneShape::Linear, &parts);
        let rect_avg = ambient_placed(&g, &plan_zone(&p, &ZoneShape::Single, 1))[0];
        assert!(close(out[2], rect_avg));
        // An empty zone with a whole-zone part: nothing to colour.
        let (parts, _) = parts_of(0, &ZoneShape::Linear, &[(p, (0, 0))]);
        assert_eq!(parts.parts().len(), 1);
        assert!(ambient_parts(&g, &ZoneShape::Linear, &parts).is_empty());
    }
}
