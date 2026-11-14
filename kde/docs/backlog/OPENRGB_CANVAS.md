# OpenRGB device canvas and LED count detection — plan (drafted 2026-11-14)

Follow-up to `OPENRGB_LED.md`. Two deliverables:

- **Part A — Lighting canvas**: place each OpenRGB zone on the wallpaper
  frame, in a new manager tab shown while LED sync is enabled.
- **Part B — LED count detection**: an interactive script that finds how
  many LEDs hang off each resizable controller channel.

Status (2026-11-14, all uncommitted, not packaged or installed):

- Part B D1–D4 built: `scripts/led-count.sh` (Airgoo hub only for now;
  switches every LED off first). Details: `docs/OPENRGB_CLIENT.md` §LED
  count tool. Run by the maintainer on real LEDs; result not recorded here.
- Part A C0–C3 built: protocol (`kwe-led-protocol` `canvas.rs`), worker
  mapping + identify, daemon `led-canvas-v1.json` + `led.canvas.get` /
  `led.canvas.set` / `led.identify`, manager "Lighting" tab. Independent
  review done and its findings fixed; `scripts/smoke-led.sh` section 3b
  covers the daemon + worker + stub path.
- C4 done 2026-11-14 (uncommitted) as **KWE-side parts**, not OpenRGB
  segments: a placement may carry `label`, `first`, `count` and cover an
  LED sub-range of a zone (several non-overlapping parts per zone; identify
  per part), because one hub channel feeds several chained strips and
  OpenRGB segments are not writable through the client. Protocol, worker,
  daemon RPCs, smoke 3b and docs done; manager UI built in parallel.
- Open: C5 (packaging, live check on real devices),
  hand-testing of drag/resize/keyboard in the manager, the identify frame
  that can linger after a reconnect until the takeover dwell passes,
  `scripts/smoke-ui.sh` using the real state/runtime dirs, and the
  32 KiB status-line cap for very large device lists.

## Starting point (verified in code, 2026-11-14)

- Mapping (`crates/kwe-led-worker/src/mapping.rs`): every zone samples the
  whole frame. Single = whole-frame average; linear = left→right columns;
  matrix = OpenRGB's matrix map stretched over the frame. No placement,
  direction or region. Segments are parsed by `kwe-openrgb` and ignored.
- Settings (`crates/kwe-daemon/src/settings.rs`): `led` =
  `{enabled, mode, brightness, rate_hz, disabled_devices}`.
- Worker stdin lines are capped at 4096 bytes
  (`kwe_input_protocol::MAX_MESSAGE_BYTES`). A canvas does not fit in
  `led_config`.
- `led_status` already lists per device up to 16 zones with
  `{kind, leds, matrix [h, w]}` (`ZoneInfo`); status line cap 32 KiB.
- `kwe-openrgb::Client` has no zone resize call. The stub server has none
  either.
- Manager: footer `Kirigami.NavigationTabBar` with Installed / Workshop /
  Settings (`apps/kwe-manager/qml/Main.qml`); LED controls are a section of
  `SettingsPage.qml`, backed by `LedSyncClient`.
- The worker receives one frame path. Which output's frame it is with
  several monitors was not checked — see open question 3.

## Part A — Lighting canvas

### Model

- Canvas = the sampled wallpaper frame, normalised to `0..1` on both axes,
  origin top-left.
- One **placement** per zone (later: per segment):
  - `device`: `device_id` (16 hex, existing id).
  - `zone`: zone index, plus the zone name as a staleness check. A name
    mismatch drops the placement to "unplaced" and reports it.
  - `rect`: `x, y, w, h` in `0..1`, clamped inside the canvas.
  - `rotation`: `0 | 90 | 180 | 270`.
  - `reverse`: bool (LED order).
  - `layout`: `auto | line | ring`. `auto` = today's shape from the zone
    type; `ring` = LEDs on the ellipse inscribed in `rect` (fans).
- No placement = today's behaviour (whole frame). Existing installs see no
  change until something is placed.
- Bounds: at most 256 placements; file at most 64 KiB.

### Mapping rules (worker)

- Single: vivid average of `rect`.
- Line: LED `i` samples its slice of `rect` along the long axis after
  rotation; `reverse` flips the order.
- Ring: LED `i` at angle `start + i/n × 360°` on the inscribed ellipse,
  samples a small box around that point; rotation sets the start angle,
  `reverse` the direction.
- Matrix: the matrix map is laid over `rect` after rotation.
- Spectrum mode (recommended): band = the LED's canvas x position, so
  several devices form one spectrum across the desk. Unplaced zones keep
  today's per-zone spectrum.

### Slices

- **C0 — contracts.** Update `LED_PROTOCOL_V1.md`, `SUPERVISOR_API_V1.md`,
  `UX_DESIGN.md`. No code.
- **C1 — protocol and settings.**
  - `kwe-led-protocol`: `Canvas`/`Placement` types with validation; new
    stdin line `led_canvas {path|null}` (file reference, same rules as
    `led_frame`, because of the 4096-byte line cap); new line
    `led_identify {device, zone, ms}` (bounded, ≤ 5 s).
  - `ZoneInfo`: add `name`, `leds_min`, `leds_max`, `segments` count; check
    the 32 KiB status cap still holds for 32 devices × 16 zones.
  - Daemon: canvas persisted as its own file `led-canvas-v1.json` next to
    `settings-v1.json` (atomic write, isolated repair like the `led`
    record); RPCs `led.canvas.get`, `led.canvas.set`, `led.identify`.
- **C2 — worker mapping.**
  - `mapping.rs`: per-LED sample boxes computed once per (inventory,
    canvas) change, not per tick; `ambient_zone`/`spectrum_zone` take a
    placement.
  - Reload on `led_canvas`; invalid file keeps the previous canvas and
    reports it in `led_status`.
  - `led_identify`: flashes one zone white, everything else dim, then
    resumes.
  - Tests: pure mapping tests (rotation, reverse, ring, clamp), stub-server
    integration test, `smoke-led.sh` case.
- **C3 — manager tab.**
  - New footer tab "Lighting", `visible: ledSync.enabled`; if it is the
    current page when sync is turned off, fall back to Settings.
    `--start-page lighting` for smokes and screenshots.
  - `LightingPage.qml`:
    - Canvas area with the current wallpaper's preview image as the
      background, frame aspect ratio.
    - One draggable, resizable item per placed zone, drawn as its LEDs
      (line, ring or key grid).
    - Side list of devices → zones, with "unplaced" state and a Place
      button.
    - Selected zone: rotation, reverse, layout, Identify, Remove.
    - Reset all; changes saved on release (debounced `led.canvas.set`).
    - Placeholder states: SDK server absent, no devices, paused.
    - Keyboard: arrow keys move, Shift+arrows resize; accessible names.
  - `LedSyncClient`: canvas model, `setPlacement`, `removePlacement`,
    `identify`; polls `led.status` only while the page is shown (same rule
    as Settings).
  - Per-device enable stays in Settings; the Lighting tab links to it.
- **C3b — feedback after release 18 (2026-11-14).** *Done (uncommitted
  at handoff).* Rotation/Ring now turn/square the rectangle (UI geometry
  only); properties nested under the selected row with an expand toggle
  (old separate panel removed); channel names (`zone_names` in the canvas,
  additive, omitted from files and the wire while empty; display only);
  `kwe-lighting-page-test` drives the real page offscreen. Device names
  were not added (they would need their own canvas entries keyed by device
  id; not trivial enough to fold in).
- **C4 — segments.** Placements may name a segment of a zone (one ARGB
  header with several daisy-chained fans). Depends on Part B being usable,
  since segments only make sense with the right LED count.
- **C5 — packaging and live check.** pkgrel bump, `check.sh`, maintainer
  live test: Identify each zone, place, confirm colours follow.

### Out of scope

- Free-angle rotation, 3D layouts, per-LED manual positions.
- Importing OpenRGB Effects / Visual Map plugin layouts.

## Part B — LED count detection script

### Constraint

- Addressable headers (WS2812-style) are one-way: the controller cannot
  count LEDs. OpenRGB reports `leds_min`/`leds_max` and a user-set
  `leds_count`. Detection has to be visual and interactive.
- Zones with `leds_min == leds_max` are fixed; the script only reports
  them.

### Method

- Per resizable zone, binary search on "is anything lit?":
  1. Save the device's mode and the zone's current size.
  2. Resize the zone to `leds_max`; switch to the per-LED mode.
  3. Light a 3-LED window starting at index `mid` at low brightness,
     everything else black. Lit ⇔ count > `mid`.
  4. Ask `y/n`; repeat. About 7–9 questions for a 120–300 LED maximum.
  5. Confirm: last LED green, first LED red — "is the far end green?".
  6. `--apply`: resize the zone to the result. Otherwise restore the
     original size. Always restore the mode, also on Ctrl-C and errors.
- An empty channel (first answer "no" at `mid = 0`) is reported as 0.

### Slices

- **D1 — client.** `Client::resize_zone(id, zone, n)` (SDK
  `RESIZEZONE`, packet 1000) with bounds from `leds_min..=leds_max`,
  re-enumeration afterwards; stub server support; tests. Update
  `OPENRGB_CLIENT.md` and the `THIRD_PARTY.yml` protocol entry.
- **D2 — tool.** `crates/kwe-openrgb/examples/count_leds.rs` (same style
  as `probe`): `--list`, `--device`, `--zone`, `--apply`, `--port`,
  `--yes-i-have-hardware`; one JSON summary line at the end.
- **D3 — wrapper.** `scripts/led-count.sh`:
  - Refuses to run unless the SDK server answers.
  - Takes the affected device out of KWE's sync for the run (adds it to
    `led.disabled_devices` through `settings.set`, removes it on exit via
    `trap`), so the worker's 10 Hz updates do not overwrite the test
    pattern.
  - Runs the tool; prints the per-channel table.
  - Does not start `kwe-daemon`, so `led-guard.sh` is unaffected.
- **D4 — tests.** Scripted answers against the stub server (count 0, 1,
  mid, max; Ctrl-C restore; fixed zones skipped).
- **D5 — later, optional.** "Count LEDs…" wizard on the Lighting tab using
  the same search through a worker control line.

## Open questions for the maintainer

1. **Has LED sync run on real hardware yet?** Notes from 2026-11-06 say
   no, and that OpenRGB 1.1 may speak protocol 6 while the client
   negotiates 1–5. Both parts need the live probe to have passed first.
2. **Resize persistence.** Not verified whether a size set over the SDK
   survives an OpenRGB restart. If it does not, KWE needs a
   `zone_sizes` record that it re-applies on connect. To be checked in D1
   against OpenRGB 1.1.
3. **Several monitors.** Which output's frame feeds the LEDs today, and
   should the canvas be one frame or the whole desktop layout?
   Recommended: one frame for C1–C3, desktop layout later.
4. **Spectrum on the canvas.** Shared spectrum by x position
   (recommended) or keep it per zone.
5. **Tab visibility.** Shown whenever `led.enabled` is on, with a
   placeholder while the SDK server is absent (recommended), or only
   while connected.
