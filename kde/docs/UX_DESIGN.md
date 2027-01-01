# User experience design

## Product standard

The application should feel native to Plasma rather than like a Windows or web
application transplanted onto KDE. Follow the KDE Human Interface Guidelines,
Kirigami conventions, Breeze styling, the active color scheme, the system font,
the user's icon theme, localization, accessibility settings, and reduced-motion
preference.

KDE's HIG summarizes the desired balance as simple by default and powerful when
needed: <https://develop.kde.org/hig/>. Kirigami supplies responsive pages,
cards, actions, form layouts, and settings components:
<https://develop.kde.org/docs/getting-started/kirigami/>.

Do not visually clone Wallpaper Engine. Preserve familiar concepts and
workflows while expressing them with native KDE controls and terminology.

## Design philosophy: content first, quiet chrome

Adopted 2026-12-29 (maintainer delegated the decisions; review and plan in
`docs/backlog/UI_REVIEW.md`). Six rules, in priority order when they
compete. Every UI change is checked against them.

1. **Everyone can use it.** Every task works by keyboard alone with a
   visible focus indicator; every control has a name, role and state; text
   is at least 4.5:1 and meaningful graphics 3:1 in any colour scheme;
   nothing important is hover-only, tooltip-only or colour-only; text
   follows the system font size. (WCAG 2.2 AA is the floor.)
2. **The wallpaper is the interface.** Artwork gets the space and the
   colour. Chrome is neutral: no permanent notices, no development notes,
   no boxes around things that space can group. Colour in chrome means
   something (accent for selection and focus, semantic colours with an icon
   for status).
3. **One primary action per view.** It is the only highlighted button and
   sits next to what it acts on. Other actions are plain; rare or
   destructive ones live in an overflow menu, and destructive ones are
   marked and confirmed with verb-labelled buttons.
4. **Native to Plasma.** Kirigami and Qt Quick Controls components, theme
   colours, system font, icon theme, `Kirigami.Units` for every size and
   duration. A control is custom only when no standard one fits, and then it
   carries the full keyboard and accessibility contract.
5. **Plain words, one term per concept.** Daemon values never reach a
   label; `WallpaperSelection.qml` maps them. Errors say what happened and
   what to do, with raw detail behind Details. KDE HIG capitalisation:
   Title Case for buttons, tabs, headings, menu items and dialog titles;
   sentence case for sentences, help text, tooltips, placeholders,
   checkbox/switch/radio labels and status. Glossary: *Library* (installed
   wallpapers), *Workshop*, *playlist*, *channel* (an OpenRGB zone),
   *strip* (part of a split channel), *Favorite*, *Reset* (back to the image
   wallpaper).
6. **Space and type carry the hierarchy.** Three text levels: headings
   (`Kirigami.Heading`), body, and secondary (`SecondaryLabel`: small font,
   full colour, never opacity). Spacing: `smallSpacing` inside a group,
   `largeSpacing` between groups and at page edges. Reading text is capped
   near 36 grid units wide.

Decisions that follow from these (they supersede older text below where the
two differ):

- **Destinations**: Library, Workshop, Playlists, Lighting (while LED sync
  is on), Settings. Playlists is its own destination (rule 2: it no longer
  sits above the artwork). Displays and Activity remain future work.
- **Navigation**: `Kirigami.NavigationTabBar` above the content on desktop,
  below it on mobile (rule 4, KDE HIG).
- **Cards**: artwork, title, one secondary line (most urgent state, else
  the type). No border at rest; hover and selection are neutral tints; the
  compatibility state is shown on a card only when it needs attention
  (anything other than Compatible or Expected to work) and always in the
  details and the accessible description.
- **Grids** are one Tab stop (`CardGrid.qml`): arrows move, Return/Space
  activates, Shift extends a range, F toggles Favorite.
- **Details** open beside the grid when the window is wide and as their own
  page when it is narrow, so Apply is always reachable.
- **Lighting**: an unsplit channel has one name (the channel name); strip
  names exist only for split channels.
- **Strings**: `qsTr` with `%n` plurals and a bundled English plural
  catalogue; a `QTranslator` is installed so translations can be added.

## Information architecture

Primary destinations:

1. **Library** — installed Workshop and local wallpapers (the tab was
   labelled "Installed" until 2026-12-29).
2. **Workshop** — browse, filter, subscribe, and monitor downloads.
3. **Playlists** — create, reorder, schedule, and assign collections.
4. **Displays** — per-output wallpaper, span/clone/group, and saved profiles.
5. **Activity** — downloads, renderer events, compatibility tests, and recent
   automatic recoveries.
6. **Settings** — playback, quality, audio/input permissions, storage,
   backends, shortcuts, and diagnostics.

Diagnostics should be easy to reach but should not dominate healthy everyday
use. Safe mode must be available from both the UI and CLI.

## Core workflows

### First run

1. Welcome and explain ownership/content boundaries in one short page.
2. Auto-detect Steam and all libraries; let the user correct paths.
3. Run GPU, renderer, PipeWire, and Plasma integration checks.
4. Install/enable the thin Plasma package only with explicit confirmation.
5. Render a synthetic canary, verify fallback recovery, then show the Library.

Each check shows `Ready`, `Limited`, or `Action needed`, with a short reason and
one primary action. Advanced logs stay collapsed.

### Library and Workshop

- Responsive thumbnail grid on wide windows; compact list alternative.
- Persistent search with chips for type, installed/subscribed, compatibility,
  audio, interaction, resolution/aspect, tags, and backend.
- Stable sorting and selection when metadata or downloads update.
- Cards show title, preview, type, installation state, and a text/icon
  compatibility badge. Hover is supplementary; every action works by keyboard.
- Installed and Workshop items use the same details page and property editor.
- Subscription and downloads expose progress, pause/cancel when supported, and
  an offline state without blocking access to installed content.

### Wallpaper details

Use a responsive master/detail layout:

- large preview with play/pause, mute, interaction test, and safe canary action;
- title, author, Workshop link, type, tags, content/update state;
- primary **Apply** action with display/profile target next to it;
- generated native editors for user properties, with Reset, Save preset, and
  unsaved-change indication;
- clear compatibility summary followed by expandable feature-level details;
- quarantine/recovery history with **Test again** and **Export report** actions.

Applying an untested or partially compatible wallpaper invokes a canary, not a
frightening generic confirmation dialog. Only permissions or known material
risk require confirmation.

### Playlists and displays

- Playlist editing supports drag-and-drop plus keyboard Move up/down actions.
- "All" is built in: it always holds every installed wallpaper, so it shows
  its playback settings and its entries but no Add, Delete, reorder, or
  remove controls, and it is not offered where a wallpaper is added to a
  playlist. Custom playlists sit after it.
- Show total duration, transition, shuffle/repeat behavior, and unavailable or
  quarantined entries before save.
- Display overview mirrors the physical layout reported by Plasma and identifies
  outputs by stable connector/EDID-derived identity, friendly name, scale, and
  orientation.
- Saved profiles are snapshots of per-display wallpaper/playlist assignments.
- Hotplug does not silently overwrite a saved profile; show the proposed mapping.

### Recovery

When a wallpaper fails, keep the desktop usable and show a passive notification:

`“Seascape was stopped after the renderer failed. The previous wallpaper was restored.”`

Offer **Details** and **Test again**; never show raw signals or stack traces as
the primary message. Repeated failures add a `Quarantined` badge and explain
what will permit another automatic test (content, renderer, driver, or settings
change).

### LED sync (Settings, OpenRGB slice L4)

OpenRGB is optional (maintainer, 2026-11-05): LED sync is on by default and
used whenever OpenRGB's SDK server answers on loopback. Without it the
section is calm information, never an error. The section has an enable
switch, a mode picker (Ambient / Spectrum / Ambient + pulse, each with a
one-line description; the switch covers "off", so Off is not a picker entry
— a daemon whose stored mode is `off` shows "Off" until another mode is
chosen), a brightness slider (0–100 %, steps of 5), an update-rate spin box
(1–20 Hz) and one row per detected device (name, vendor, LED count) with
two checkboxes beside the name: "Sync" and "White light".
Light modes (maintainer, 2027-01-01): "White Light" and "Full Brightness"
(wallpaper colours at full output) are checkable entries at the top of the
gallery's More menu, shown while LED sync is on, with an entry that opens
this section. Both act on the devices checked "White light" and turn each
other off; without any they are disabled and the entry reads "Choose
Lights…". The same two switches and the white temperature slider (2200–6500
K, warm to cool) are in this section.
Layout (UI pass, 2026-12-29): Settings and LED sync share one centred
reading column capped at 36 grid units. Each control has one short line of
help under it; longer background sits behind "More About This". A rejected
write shows in the page header, so it is seen wherever the page is
scrolled. Counts use plural forms ("1 device found" / "9 devices found").
`led.status` is polled every 3 s only while Settings is visible and its
window is not minimised (review fixes C2).

Every state has an icon and text:

| Daemon state | Icon | Text | Action |
|---|---|---|---|
| `disabled` | stop | LED sync is off — turn it on to light up OpenRGB devices | — |
| `worker_unavailable` / `not_installed` | warning | The LED sync helper is missing; reinstalling restores it | Check again |
| `worker_unavailable` / `not_executable` | warning | The LED sync helper cannot be started (not executable); reinstalling restores it | Check again |
| `worker_unavailable` / `restart_budget_exhausted` | warning | The helper kept stopping and was paused | Check again |
| `worker_unavailable` / `not_configured` | information | Not available in this session (`--no-led-worker`) | — |
| `starting`, `connecting` | spinner | Starting LED sync… / Restarting… / Restoring your lighting… / Looking for OpenRGB… | — |
| `server_absent` (normal) | information | OpenRGB's SDK server is not running; LED sync is optional; OpenRGB → SDK Server → Start Server, or `openrgb --server`; connects by itself | Check again |
| `active` / `waiting_for_source` | information | Connected to OpenRGB — waiting for a wallpaper (ambient modes) / waiting for audio (spectrum; also shown while nothing is playing — silent audio is not a source); devices keep their own lighting until then; M found | — |
| `active` | success | Syncing N devices with OpenRGB (N = worker `driven_count`; estimated from the list for an older worker); M found; SDK protocol version | — |
| `off` / `paused` | pause | Paused while a fullscreen app covers the desktop or the displays are off | — |
| `off` / none | stop | Mode is Off; devices keep their own lighting (also while a pause verdict holds: the row follows `reason`, not the raw `paused` flag — review fixes C2) | — |
| `degraded` | warning | LED sync is having trouble: reason in plain words; keeps retrying | Check again |

Giving lighting back (review fixes C1): devices return to the lighting they
had before LED sync took them over. That needs lighting OpenRGB knows about —
a non-Direct mode (Static, Rainbow, …) or a loaded OpenRGB profile. A device
that was only showing its firmware effect while OpenRGB reported Direct with
no colours (OpenRGB just started, no profile) cannot be handed back to the
firmware over OpenRGB's SDK: it keeps the last wallpaper colours until the
user picks lighting in OpenRGB. Devices are not taken over again sooner than
5 s after being given back, and a source must be present for 1 s first, so a
flickering source or fullscreen toggling cannot make them blink.

"Check again" calls `led.reprobe`; while the daemon's rate limit runs (and
for 2 s after an accepted call) the button is disabled, never an error; while
the helper restarts it is disabled for the daemon's `retry_after_ms` (1 s
when an older daemon sends none).
Audio hint (review fixes C2): system audio capture starts by itself for the
audio modes while LED sync is connected to OpenRGB and not paused (not for an
audio mode with no SDK server, and it stops 10 s after a pause or a
disconnect). While connected (`active`) in `spectrum` or `ambient+pulse`, an
information message explains missing sound in two ways, from the worker's
`audio` block: fresh but silent frames → "Nothing is playing right now"
(Spectrum lights up as soon as sound plays / Ambient + pulse shows steady
wallpaper colours); no fresh frames → "No audio is reaching LED sync right
now" (capture may still be starting, or could not capture the audio output;
until audio arrives Spectrum stays dark and Ambient + pulse shows steady
wallpaper colours). No wallpaper is needed. Not shown in other states.
An older daemon without `led.*` shows "LED sync needs
a newer wallpaper service"; an unreachable daemon shows that the state is
unknown and is re-checked while the page is open. A rejected write shows a
warning with the daemon's reason and the controls return to the daemon's
values.

### Lighting tab (OpenRGB canvas, slice C3)

A "Lighting" destination in the tab bar (`LightingPage.qml`) is shown only
while LED sync is enabled; turning sync off while the tab is open falls back to Settings.
`--start-page lighting` opens it for smokes and screenshots.

- **Canvas**: the wallpaper frame at its aspect ratio (the most recently
  applied assignment's frame size, 16:9 otherwise), with that wallpaper's
  catalog preview as the background, or a neutral grid when there is none.
  Each placed zone is a rectangle drawn as its LEDs: a row of dots (line), a
  ring (fan), a key grid (matrix) or a block (single-type or 1-LED zone,
  whatever its layout — the worker lights the whole rect). A line follows
  the worker's mapping exactly: the rotation picks the axis (0°/180°
  horizontal, 90°/270° vertical, whatever the rectangle's aspect) and the
  first LED's end (left/top/right/bottom); reverse flips the order. A ring
  starts at the top/right/bottom/left for 0/90/180/270° and runs clockwise
  (reverse: counter-clockwise). The first LED is drawn larger in the
  positive colour, the second tinted, and a ring carries a short arrow from
  the first LED in its running direction, so "starts at the top, goes
  clockwise" is verifiable at a glance. A strip (part) draws only its own
  LEDs. Labels sit inside roomy rectangles, in the middle of a ring, and
  outside thin strips so they never hide the first LED; other strips of the
  selected zone are outlined. Drag to move, drag the corner handle to
  resize; both clamp to the frame (minimum 1 %). Changes are saved on
  release through a debounced whole-canvas `led.canvas.set`; a save answer
  arriving mid-drag is held until release, and pending edits are sent
  (bounded, 1.5 s) when the manager quits.
- **Side list** (bottom on narrow windows): devices → channels (zones) →
  strips. A channel shows the user's channel name (else its whole-zone
  label, else OpenRGB's zone name) as its title, with OpenRGB's name below
  when the title differs, then type, LED count and "Placed"/"Not placed"
  in text; "Place" adds a default rectangle for the zone's shape. Every
  channel row, placed or not, has a "Rename channel…" button: a small
  dialog (prefilled, Return applies) with Rename / Reset name / Cancel.
  Names are stored in the canvas (`zone_names`), independent of placements
  and splits, and kept for unplugged devices. Canvas labels and accessible
  names fall back strip label → channel name (+ LED range for a strip) →
  "Device — OpenRGB zone name"; the split dialog's title uses the channel
  name. A name given to a zone OpenRGB now lists under another name is
  stale: the OpenRGB name is shown and the entry is kept until renamed.
- **Properties nested in the list** (since 2026-11-14): the selected
  channel or strip shows its properties directly under its row; there is
  no separate panel. Selecting a row — in the list or by clicking it on
  the canvas — expands its properties and scrolls the row into view; the
  selected row's chevron toggle (a real button announced as expanded /
  collapsed) collapses and expands them without deselecting; other rows
  stay collapsed, and a new selection always opens expanded. A placed
  channel or strip shows the properties below; an unplaced channel shows
  "Not placed" with Place, Split into strips…, Rename channel… and
  Identify; a split channel's own row shows its strips summary with Edit
  strips…, Merge into one, Rename channel… and Identify. Selecting on the
  canvas keeps the keyboard focus on the canvas (arrows move, Shift+arrows
  resize); selecting in the list keeps it in the list. The strip rows of a
  channel are rebuilt only when its set of strips changes, so an open
  panel survives every edit and save answer. A split zone shows "N strips" and lists
  its strips indented, each with its label (fallback: zone name plus the
  range), its 1-based LED range ("LEDs 8–19") and "Placed" / "Placed,
  shortened to the zone" / "Ignored by LED sync"; LEDs in no strip are
  named under them ("LEDs 20–28: in no strip (whole wallpaper)").
  Selection is shared with the canvas.
  Devices excluded in Settings say so; per-device enable stays in Settings,
  linked from the tab.
- **Strips (parts)**: one OpenRGB zone (an ARGB hub channel) can feed
  several chained strips. "Split into strips…" (linear zones with more
  than one LED) opens a dialog of rows: name, first LED, last LED — 1-based
  and inclusive, as people count LEDs ("1–7", "8–19") — with add/remove
  row, live per-row validation (overlap with a named row, ends after the
  zone's last LED, last before first; Apply disabled until valid) and a
  "Rest of the zone" hint for LEDs in no row. Apply replaces the zone's
  strips: a strip whose first LED is unchanged keeps its rectangle,
  rotation, order and shape; a new one gets a default rectangle below the
  previous strip, never exactly on top of another placement. A row that
  ran "to the end" and still reaches the last LED keeps count 0; one row
  covering every LED is the whole zone again. "Merge into one zone" (on
  the split zone itself) returns to one whole-zone placement with the
  lowest strip's rectangle. A strip is identified by (device, zone, first
  LED); the client refuses overlaps, out-of-bound ranges, more than 256
  placements and cuts names to 80 code points before anything is sent,
  with a readable reason instead of a failed save. A whole-zone placement
  without a name is sent without `label`/`first`/`count`, so a daemon from
  before parts keeps accepting such layouts.
- **Properties of a placed strip or channel**: name (the label; empty =
  channel name), LEDs (read-only, e.g.
  "LEDs 8–19 of 19", with "Split into strips…"/"Edit strips…"), rotation
  (0/90/180/270°), shape (Auto / Line / Ring; replaced by "One block" text
  for single-type zones and 1-LED zones or strips), reverse LED order, a
  Direction line in words ("First LED at the top, then clockwise."),
  Identify (`led.identify`, flashes the zone — or only the strip's range —
  ~2 s; only while connected and not paused, and disabled with an
  explanation for a device excluded in Settings), Remove (a strip's LEDs
  then take the whole wallpaper; "Edit strips…" adds it back). Selecting a
  split zone itself lists its strips and the LEDs in none, with "Edit
  strips…", "Merge into one zone" and Identify for the whole zone. The
  controls are set from the placement whenever it changes (never left on a
  binding a user activation could break), and the canvas draws rotation,
  order and shape straight from the model (only the rectangle is held
  during a drag). *The rectangle follows the choice* (UI geometry only; the
  worker's mapping is unchanged): choosing a rotation on the other axis
  (0/180° ↔ 90/270°) turns a rectangle that runs along the old axis — its
  on-screen width and height swap about its centre, so a strip keeps its
  on-screen length and thickness (clamped inside the frame); choosing Ring
  makes the rectangle a square on screen with side ≈ the strip's on-screen
  length ÷ π (at least 8 % of the frame height, at most what fits),
  centred on the old one; going back from Ring to Line/Auto gives a strip
  about as long as the ring's circumference along the rotation's axis
  (capped to the frame). A rectangle already about the target shape is
  kept. A line whose rectangle runs the other way than its rotation's axis
  (after a manual resize) still shows a small hint ("The LEDs run across
  the short side — rotate to run them along it") with a one-click Rotate
  (0↔90°, 180↔270°) that keeps the rectangle; rotation is never changed
  silently. The Rotation and Shape boxes ignore the mouse wheel, so
  scrolling the list never edits a strip. "Reset all…" asks for
  confirmation first (channel names are kept).
- **Stale placements**: the worker's `canvas.error` (layout file not
  loaded, previous kept) and `canvas.stale` (beyond the placements of
  devices that are not connected) are shown as warnings above the canvas.
  A placement whose stored zone name differs from the listed zone at that
  index (names compared cut to 80 code points, like the worker), or whose
  index is beyond the device's complete zone list, gets a warning border and
  icon, says so in its accessible name, and its nested properties offer
  "Re-link to this zone" (rewrites `zone_name` of every strip of the zone).
  A strip that starts at or beyond the zone's current LED count is stale
  too ("starts at LED 11, but the zone has only 10 LEDs now"); one that
  only reaches past the end gets a mild information icon and hint ("LED
  sync drives the 5 that exist"), not the warning.
- **Keyboard** (UI pass, 2026-12-29): the canvas is one Tab stop from
  outside. Inside it, Tab / Shift+Tab and Page Down / Page Up walk the
  placements, arrows move the selected one by 1 % of the frame,
  Shift+arrows resize it, Delete removes it and Escape deselects (focus
  then leaves with the next Tab). The keys are listed in a caption under
  the canvas. The focus ring is drawn outside the frame. List rows are Tab
  stops and scroll into view when focused.
- **Vocabulary and grouping** (UI pass, 2026-12-29): the words are
  "channel" (an OpenRGB zone) and "strip" (a labelled LED range of one);
  "zone" no longer appears in the interface or in LED error text. A channel
  that is not split has one name, shown once. Each row leads with its
  state ("Placed · Linear · 10 LEDs"). A device's unplaced channels sit in
  a collapsed "Not placed (N)" group. Page-wide actions ("Choose Synced
  Devices in Settings", "Reset All…") are in the page header.
- **Undo**: Remove and "Merge into One" show a passive notification with
  Undo instead of asking first; "Reset All…" still asks.
- **Canvas drawing**: LED dots and labels use scheme colours with a halo,
  so they stay readable over any wallpaper preview and in light and dark
  schemes; labels are moved so they never overlap; the resize handle has a
  24 px target.
  Every control has an accessible name (strips include their label and
  range); placed zones and strips read out their position, size and
  direction.
- **States**: loading, older daemon (no `led.*`, or no `led.canvas.*` —
  "every device takes the colours of the whole wallpaper"), unreachable,
  canvas read failure (Try again), SDK server absent (Check again), looking
  for OpenRGB, paused, connected with no devices, degraded. Paused with
  devices listed keeps the canvas editable under an information message.
  Canvas and Identify failures show a warning with the daemon's reason; a
  rejected write returns the canvas to the daemon's copy.
- Placements of devices that are not connected are kept (and counted in a
  note); only Remove or Reset all drops them. Edits are refused until the
  canvas has been read once, so the manager never overwrites a canvas it has
  not seen. `led.status` is polled every 3 s only while the tab is visible;
  an unchanged answer notifies nothing (the device list keeps its scroll and
  focus). The tab's visibility follows `led.enabled`, read once at startup
  and again when the daemon socket appears or the catalog reconnects after
  an unreachable start (no extra poll).

## Compatibility language

Use consistent states everywhere:

- **Compatible** — exercised automatically on this backend/hardware.
- **Expected to work** — required features are implemented but this exact item
  has not completed a canary here.
- **Partial** — usable with named missing or altered behavior.
- **Incompatible** — a required capability is unavailable.
- **Quarantined** — this content hash repeatedly failed on this system.
- **Unknown** — insufficient metadata or no matching capability evidence.

These states require an icon and text, never color alone. A details popover
shows backend, last test, hardware context, and missing capability IDs.

## Native KDE integration

- Use `KConfig`-compatible settings exposure where practical and KDE standard
  shortcuts/actions.
- Integrate notifications through the desktop notification service and open the
  relevant Activity/details page from the notification.
- Expose playback and active wallpaper state over D-Bus for KRunner, scripts,
  and future Plasma widgets.
- Use portals or KDE file dialogs for user-selected files and directories.
- Respect power profiles, session lock, idle state, color scheme, locale,
  fractional scale, output rotation, and reduced motion.
- Never hide or replace Plasma desktop icons; the wallpaper stays beneath the
  containment.

## Accessibility and quality gates

- Full operation with keyboard only; predictable focus order and visible focus.
- Accessible names/descriptions for icon-only actions, previews, badges, and
  progress indicators.
- Screen-reader announcements for download completion, apply/rollback, and
  quarantine without announcing every frame or progress tick.
- No information encoded only by color, animation, hover, or sound.
- Test Breeze Light/Dark, high contrast, custom accent colors, 100/125/150/200/
  250% scale, long translations, RTL layout, touch, and reduced motion.
- Avoid modal-dialog chains. Preserve user selection and scroll position after
  updates, errors, navigation, and window resize.
- UI remains responsive while scanning the 92-item local baseline and a
  10,000-item synthetic catalog; image decode and metadata work never block the
  GUI thread.
- Visual regression tests cover the six primary destinations and every standard
  state: loading, empty, offline, degraded, permission-required, and failure.

