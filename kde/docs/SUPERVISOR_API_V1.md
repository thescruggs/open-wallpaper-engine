# Renderer supervisor API v1

## Boundary

`kwe-daemon` owns renderer launch, health observation, termination, restart,
and quarantine. The renderer remains an independently killable process and the
display client receives only a validated frame-file path and recovery status.
No renderer command is executed through a shell.

The alpha control transport remains the bounded newline-delimited JSON protocol
documented in `PROTOCOL_V1.md`. These additive methods use version `1`:

- `renderer.start`
- `renderer.status`
- `renderer.stop`
- `renderer.retry`
- `renderer.ack`
- `renderer.input`
- `audio.forward` *(BETA_M1a)*
- `media.state` *(BETA_M1a)*
- `audio.status` *(BETA_M1d)*
- `permissions.get` *(BETA_M2c)*
- `permissions.set` *(BETA_M2c)*
- `permissions.list` *(BETA_M2c)*
- `wallpaper.outputs` *(BETA_M4a)*
- `wallpaper.apply` *(BETA_M4a)*
- `wallpaper.restore` *(BETA_M4a)*
- `wallpaper.assignments` *(BETA_M4a)*
- `settings.get` / `settings.set`
- `occlusion.report` *(F3)*
- `display.power.report` *(F4)*

## Start and retry

`renderer.start` accepts:

```json
{
  "wallpaper_id": "synthetic-canary",
  "content_hash": "sha256-placeholder",
  "width": 960,
  "height": 540,
  "fps": 30,
  "kind": "test",
  "content": "/path/to/content"
}
```

*(M1a: `kind` and `content` replaced the alpha's `scene_path`.)* *(F1: an
optional `"scaling": "aspect"|"fill"|"stretch"` (default `aspect`) is passed
to every renderer as `--scaling`; the video renderer letterboxes/crops/
stretches the clip, the scene renderer maps the declared scene rectangle
onto the canvas by it, web and test accept it for the uniform argv.)*
`kind` names
the renderer family — `test`, `video`, `web`, or `scene` — and defaults to
`test`. `content` is the validated content path: a video file for `video`, a
directory with an `index.html` for `web`, and a scene file for `scene`. Test
takes no content; every other kind requires it, and a kind/content mismatch is
rejected. Content is validated before launch: video runs the static
`preflight_video` (regular non-symlink file, allowlisted container extension
`mp4|webm|mkv|mov|avi|wmv|flv|m4v|ogv`, ≤ 2 GiB), and its rejection reasons
propagate as the `invalid_params` detail; web runs `preflight_web` with no
permission grants (network stays disabled); scene keeps its existing
`preflight_scene`. *(M2c: the web preflight does not consider grants — the
per-wallpaper network grant is applied at spawn, see [Permission
grants](#permission-grants).)* Decode failures and a known duration over 24 h are the
worker's job: `kwe-video-renderer` rejects them with exit 73, folded into the
failure record as `exit_code_73` (an unreadable duration fails open).

Identity components are restricted to 1–128 ASCII letters, digits, `.`, `_`,
and `-`. Frame protocol v1 bounds dimensions and allocation size; FPS is
bounded to 1–240.

`renderer.start` refuses to launch an unchanged quarantined identity.
`renderer.retry` explicitly clears that identity's failure record and starts a
new bounded attempt. A changed content hash naturally receives a new failure
budget. Failure records are scoped to the build that earned them (BETA B4,
`build_id` in `supervisor-v1.json`); a daemon whose own or renderer
binaries changed drops them at load, logging
`event=renderer.quarantine_reset reason=build_changed dropped=N`.

Synthetic `test_fault` parameters are rejected unless the daemon was launched
with `--allow-test-faults`. They are development-only and support
`startup_hang`, `hang`, `corrupt`, `exit`, `ignore_term_hang`, and
`memory_pressure`. The last form also requires a bounded `mib` value.
*(M1a: `stderr_lines` — ask the test renderer to print N diagnostic lines at
startup — is gated by the same flag.)*

## Status

The result contains:

```json
{
  "phase": "live",
  "kind": "test",
  "wallpaper_id": "synthetic-canary",
  "content_hash": "sha256-placeholder",
  "pid": 1234,
  "frame_file": "/run/user/1000/kwe/renderers/frame-1000-1.bin",
  "last_good_file": "/home/user/.local/state/kwe/last-good-a.ppm",
  "sequence": 42,
  "failures": 0,
  "restart_count": 0,
  "forced_kill_count": 0,
  "last_failure": null,
  "last_failure_detail": null,
  "quarantined": false,
  "resource_limits": {
    "address_space_mib": 4096,
    "file_size_mib": 160,
    "open_files": 256,
    "processes": 1024,
    "core_dump_bytes": 0
  },
  "stderr_tail": ["event=renderer.stderr_line index=99"],
  "stderr_dropped_bytes": 0
}
```

*(M1a: `kind`, `stderr_tail`, and `stderr_dropped_bytes` were added;
`resource_limits` now reports the active worker's per-kind budget.)* `kind`
names the supervised renderer family. `stderr_tail` holds at most the newest
64 lines / 16 KiB of renderer diagnostics (newest last) and
`stderr_dropped_bytes` counts bytes evicted from that ring — diagnostics only,
never parsed as commands. `audio_pending`, `audio_coalesced`, `media_pending`,
and `media_coalesced` mirror the pointer counters for the two control streams
below. *(M2c: `audio_grant_dropped` counts audio frames silently dropped
because the active wallpaper has no audio grant — see Permission grants; it is
a lifetime counter, reset on daemon restart, not per worker.)*

Phases are `idle`, `starting`, `canary`, `live`, `restarting`, `awaiting_ack`,
`rolled_back`, `stopped`, and `quarantined`. Stable failure classes are
`startup_timeout`, `frame_timeout`, `invalid_frame`, `process_exit`,
`launch_failed`, `resource_limit`, and `refused` (BETA B4: a candidate's
exit 73/74 before first publish — reported, never restarted, never
counted). `quarantined` (B4) is true when the requested identity's
persisted record is quarantined; a quarantined `renderer.start` leaves the
record's `last_failure`/`last_failure_detail` in the status so the caller
can say why. `scaling` (F1) is the active worker's scaling mode (the
requested one while nothing is live) — the plugin reads it for the frame →
output mapping. `pause_when_covered`, `desktop_covered`, `render_paused`
and `occlusion_detector` (F3) describe the pause-when-covered policy, the
detector's latest verdict and what the active worker was told (see Global
settings → Pause when covered).

The PID/frame/sequence fields always describe the active display source.
Candidate state is separate in `requested_*`, `candidate_pid`,
`candidate_frame_file`, and `candidate_sequence`. During a successful swap,
`previous_pid`, `previous_frame_file`, `display_generation`, and
`awaiting_display_ack` describe the bounded handoff.

The display client acknowledges a mapped generation with:

```json
{"generation": 2}
```

A stale or future generation is rejected without changing process state. A
matching `renderer.ack` commits the candidate's static fallback and reaps the
previous worker. If acknowledgement never arrives, the same action occurs
after the bounded handoff timeout. A new candidate cannot start while a
handoff remains unacknowledged.

## Normalized pointer position

`renderer.input` accepts `generation`, `phase`, `x`, and `y`. The generation
must exactly match the current promoted display generation; phase is `enter`,
`move`, or `leave`; coordinates must be finite normalized values in `0..=1`.
The daemon quantizes coordinates and routes the bounded event only to the
active renderer. Candidates and retired workers receive no input.

*(M1a: the optional `button` field — `primary`, `secondary`, or `middle` —
passes through to the wire `button_event`, which requires a `down`/`up`
phase; phase names `down` and `up` are accepted alongside `enter`/`move`/
`leave`.)*

Status exposes `input_sequence`, `input_ack_sequence`, `input_pending`,
`input_coalesced`, `input_protocol_errors`, `pointer_inside`, `pointer_x`, and
`pointer_y`. Sequence numbers report accepted and renderer-observed events;
coordinates are the quantized unsigned 16-bit values. See
`docs/INPUT_PROTOCOL_V1.md`.

The status path is diagnostic, not a heartbeat from the display client. The
daemon watches frame progression even when no client is connected.

## Permission grants

*(BETA_M2c: daemon-owned per-wallpaper permission grants.)*

The daemon owns each wallpaper's permission record in `permissions-v1.json`,
stored in the private state directory beside `supervisor-v1.json`. A record
grants or denies three capabilities — `network`, `audio`, and `pointer` — as
booleans, all three stored. The file is bounded (≤ 256 records, 1 MiB) and
written atomically; a corrupt file is renamed aside
(`permissions-v1.json.invalid-<unix_seconds>-<unix_nanos>`) and the store
starts empty with a one-time log. Invalid siblings are pruned to the newest
8 (shared `persist` policy), so repeated corruption cannot accumulate
quarantine files without bound. Identity keys follow the same rule as
`renderer.start` (1–128 ASCII letters, digits, `.`, `_`, `-`).

The effective record defaults to the documented policy for every wallpaper
without a record: **network off, audio on, pointer on** (audio was off
until 2026-12-28; maintainer decision: audio response is on unless revoked,
with the global `audio_response` setting above every grant). Pointer stays on
because interactivity is core wallpaper behavior; the pointer grant exists for
future stricter modes and is not enforced yet.

- `permissions.get` `{"wallpaper_id": "..."}` → the effective record,
  `{"granted": {"network": false, "audio": true, "pointer": true}}`
  (defaults when no record exists). An invalid `wallpaper_id` fails with
  `invalid_params`.
- `permissions.set` `{"wallpaper_id": "...", "network": true}` → patch
  semantics: only the provided fields change, the rest keep their current
  values (or the defaults); the answer is the new effective record,
  `{"granted": {...}}`. Unknown fields are rejected, and the store is bounded:
  the 257th record fails with `permissions_failed` naming the safety limit.
- `permissions.list` → `{"grants": {"<wallpaper_id>": {...}}}` — every stored
  record (≤ 256).

### Enforcement

- **Network**: the per-wallpaper network grant is the only path to
  `--allow-network` for the web worker — the M2b per-request `allow_network`
  test hook is removed (the parameter is now rejected as an unknown field). At
  spawn the supervisor appends `--allow-network` only when the wallpaper's
  grant record allows it; without the grant the bwrap sandbox runs
  `--unshare-net` (no access to the network namespace, not even loopback).
  Revocation takes effect on the next `renderer.start` for that identity.
- **Audio**: capture is global — `kwe-audio-worker` keeps running and
  capturing — but the grant gates *delivery*: `audio.forward` frames for the
  active worker's wallpaper without the audio grant are dropped silently
  (latest-wins, bounded-rate logging) and counted in `audio_grant_dropped`
  (see Status). Granting audio resumes delivery immediately; no worker
  restart is needed. That gate covers the `audio_bands` wire only, which
  the OWE scene and web workers ignore: both capture the system audio
  themselves and analyse it with the engine's response analysis (the
  daemon's bands are coarse levels meant for LED sync, far below the 0..1
  range Wallpaper Engine content compares against). Their gate is the
  spawn argv: `--audio-response` is passed only while the global
  `audio_response` setting is on AND the wallpaper holds the audio grant; a
  grant change reaches the wallpaper at its next launch. The global
  `audio_response` setting (below) sits above the grant.
- **Pointer**: pass-through stays enabled by default; the pointer grant is
  reserved for future stricter modes and is not enforced yet.

## Global settings

One daemon-wide record in `settings-v1.json` (same quarantine-on-corrupt
posture as the grant store). Four knobs: whether wallpapers may PLAY sound
(distinct from the per-wallpaper `audio` grant above, which gates delivery
of *captured* system audio to audio-reactive wallpapers), whether
audio-reactive wallpapers may HEAR the system audio at all
(`audio_response`), whether
rendering pauses while a fullscreen application is showing (F3), and whether
it pauses while every display is powered down (F4).

- `settings.get` → `{"audio_output": true|false, "audio_response":
  true|false, "pause_when_covered": true|false, "pause_when_display_off":
  true|false, "led": {...}}` (defaults `true` / `true` / `false` / `false`;
  `led` below).
- `settings.set` `{"audio_output": false}`, `{"audio_response": false}`,
  `{"pause_when_covered": true}`,
  `{"pause_when_display_off": true}` or `{"led": {...partial...}}` (any
  combination) → persists the values and answers the effective record.
  Unknown fields, or a patch naming no knob (an empty `led` object counts as
  none), are rejected (`invalid_params`). An out-of-bounds `led` value
  rejects the **whole** request before anything in it is applied. A record
  written before a knob existed loads with its default.

On load, a file that is not valid JSON, not the expected top-level shape
(unknown top-level key, wrong type for a non-`led` knob) or an unsupported
`schema_version` is quarantined as a whole (renamed `settings-v1.json.invalid-<unix>`,
every knob back to its default). The `led` record is isolated (review fixes
B, R2): an invalid `led` value — out of bounds, unknown mode, unsorted ids,
wrong type — repairs **only** `led`, field by field (review fixes C2, N4):
every individually valid field is kept, every invalid one takes its
default, and `enabled` is kept when it is a bool and is otherwise `false` —
a broken record never turns LED sync (device takeover) on, e.g. after a
downgrade from a daemon that wrote a newer mode. Malformed device ids are
dropped (they cannot name a device), the rest sorted and de-duplicated; a
non-object `led` becomes "off, defaults". One `event=settings.led_reset`
journal line is written and the repaired record is persisted at once, so
the next start is quiet; `settings.get` / `led.status` show the repaired
record, which is what the daemon runs (there is no separate "was reset"
field). Unknown fields inside `led` (a newer daemon's) are ignored.
**Downgrade:** a daemon older than LED sync rejects the `led` key and
quarantines the whole file, so `audio_output` and both pause policies
return to their defaults after a downgrade. Older binaries cannot be fixed
retroactively.

### Enforcement

The supervisor re-reads the store at every spawn (like grants) and appends
`--mute` to **video** and **scene** workers while audio output is disabled —
video selects no audio track at all (`audio=no`, no sink input, no decode
cost); scene silences the engine's sound manager. **Web** workers never
receive the flag: their audio output is always off by policy. Least
privilege rides along: a video worker inherits `XDG_RUNTIME_DIR` (the
PipeWire socket libmpv needs to actually play sound) only while audio
output is enabled; muted video workers, like the test kind, see no session
runtime dir at all. A
`settings.set` that changes the value also respawns the live video/scene
worker through the normal candidate/canary/handoff lifecycle, so the toggle
is immediate; a respawn blocked by a pending display handoff is deferred
(`settings.audio_respawn_deferred`) and the next launch honors the setting.

### Audio response

`audio_response` (default on) is the global switch for audio-reactive
wallpapers. While it is on:

- a **scene** or **web** spawn carries `--audio-response` when the
  wallpaper holds the audio grant; the worker then opens one PipeWire
  capture stream on the default sink's monitor, only while the content
  listens (a scene that binds an audio input; a page with a registered
  `wallpaperRegisterAudioListener` callback) and rendering is not paused
  (`event=renderer.audio_capture state=started|stopped|unavailable`). A
  scene feeds the engine PCM windows; a web worker runs the same response
  analysis and calls the page's listener with 64 left + 64 right values at
  most every 33 ms.

While it is off no renderer hears the system audio: scene and web spawns
omit the flag and `audio.forward` frames stop after the LED tee (not
counted as grant drops). A `settings.set` that changes the value respawns a
live granted scene or web worker through the normal
candidate/canary/handoff lifecycle (deferred behind a pending display
handoff: `settings.audio_response_respawn_deferred`).

### Pause when covered *(F3)*

While `pause_when_covered` is on the supervisor runs `kwe-occlusion-worker`
(resolved beside the daemon, `--occlusion-worker` overrides,
`--no-occlusion-worker` disables; same bounded lifecycle as the audio
worker — own process group, parent-death SIGTERM, three restarts per ten
minutes, then disabled until the setting is toggled). The helper owns the
session-bus name `org.kde.kwe.Occlusion1`, loads the packaged KWin script
(`/usr/share/kde-wallpaper-engine/kwin/kwe-occlusion.js`) through
`org.kde.kwin.Scripting`, and relays each debounced transition (250 ms) as:

- `occlusion.report` `{"outputs": ["DP-1", "HDMI-A-1"], "covered": ["DP-1"]}`
  → answers `renderer.status`. The socket is user-private, so any local
  caller may feed a verdict (the smoke lanes do).

Policy: an output is "covered" when a non-minimized fullscreen application
window on the current desktop/activity sits on it — maximized windows do
**not** count (maintainer decision 2026-09-11: pause only for games/fullscreen
players; KWin also lists the Plasma desktop itself as a full-size "normal"
window, which made any geometry-based rule see the desktop as permanently
covered). The desktop counts as covered only when **every** reported output
is covered (all displays share one renderer) and at least one output was
reported. The effective pause — setting on AND covered — reaches the ACTIVE
worker as one `render_pause` line (`docs/INPUT_PROTOCOL_V1.md`); candidates
render normally through the canary and the promoted worker is synchronized
after promotion. The verdict is dropped (resume) whenever the detector exits,
KWin unregisters, or the setting is switched off, so a dead detector can
never leave the wallpaper frozen. Playlist timers keep running (wall clock).
`renderer.status` carries `pause_when_covered`, `desktop_covered`,
`render_paused` (what the active worker was last told) and
`occlusion_detector` `{enabled, pid, restarts, disabled_reason}`.


### Pause when the displays are off *(F4)*

While `pause_when_display_off` is on — or LED sync consumes the verdict
(`led.enabled` AND `led.off_when_display_off`, see LED sync) — the supervisor runs
`kwe-display-power-worker` (resolved beside the daemon,
`--display-power-worker` overrides, `--no-display-power-worker` disables;
the same bounded lifecycle as the occlusion worker, with its own restart
budget and `event=display_power.*` journal lines). The helper is a
windowless compositor client that reads display power state (DPMS) through
libkscreen and relays each debounced transition (250 ms) as:

- `display.power.report` `{"outputs": ["DP-1", "HDMI-A-1"], "asleep":
  ["DP-1"]}` → answers `renderer.status`.

Policy: an output is "asleep" in DPMS standby, suspend or off. The displays
count as asleep only when **every** reported output is asleep and at least
one output was reported, so a monitor that disconnects entirely when it
powers down (no outputs left) does not pause. An output whose state was
never announced counts as awake. The effective pause is `(pause_when_covered
AND covered) OR (pause_when_display_off AND asleep)`; the worker receives
one `render_pause` line per change of that combined state and keeps
re-publishing its last frame, so the frame watchdog is unchanged and the
last frame is what the display shows on wake. The verdict is dropped
(resume) whenever the helper exits or the setting is switched off.
`renderer.status` carries `pause_when_display_off`, `displays_asleep` and
`display_power_detector`.

### Game mode *(LED sync from the screen)*

With `led.enabled`, `led.game_mode` and a `led.mode` other than `off`, the
supervisor keeps the occlusion helper running (whether or not
`pause_when_covered` is on) and, while every output is covered by a
fullscreen window and the displays are awake, runs `kwe-capture-worker`
(resolved beside the daemon, `--capture-worker` overrides,
`--no-capture-worker` disables; own process group, parent-death SIGTERM,
three restarts per ten minutes, then unavailable until the desktop is
uncovered and covered again).

The helper asks KWin for a region screencast of the whole workspace
(`zkde_screencast_unstable_v1`, pointer hidden), scaled by the compositor
to about 256 pixels wide, at no more than `led.rate_hz` frames a second,
and publishes each PipeWire frame (shared-memory buffers only) into
`<runtime>/capture-<daemon pid>-<n>.bin`, a frame file of
[frame protocol v1](FRAME_PROTOCOL_V1.md). While the helper runs:

- the LED worker's `led_frame` is that file instead of the active
  renderer's, so the canvas layout applies to the screen unchanged;
- the covered desktop no longer sends the LED worker `mode: off`.

The renderer's own pause (`pause_when_covered`) is not affected: game mode
does not keep the wallpaper rendering. When the window leaves fullscreen
the helper is stopped, its file removed, and `led_frame` returns to the
renderer. If the helper is missing, refused by the compositor, or out of
restarts, everything behaves as with `game_mode` off.

`renderer.status` carries `screen_capture`:
`{"wanted": bool, "pid": number|null, "restarts": number, "disabled_reason": string|null}`.

### LED sync *(OpenRGB, slice L3)*

Optional hardware lighting through OpenRGB's SDK server on 127.0.0.1
(plan `docs/backlog/OPENRGB_LED.md`, worker contract
`docs/LED_PROTOCOL_V1.md`). Maintainer decision 2026-11-05: OpenRGB is
optional but used whenever its SDK server runs, so `led.enabled` defaults
**on**; with no SDK server the state is the quiet `server_absent`.

Settings record (`settings-v1.json` key `led`, every field optional on
load and in `settings.set`):

```json
{"enabled": true, "mode": "ambient", "brightness": 100, "rate_hz": 10, "disabled_devices": [], "off_when_display_off": true, "game_mode": false, "white": false, "white_devices": [], "white_temperature": 6500, "full_brightness": false}
```

| Field | Default | Bounds (daemon-side; the worker re-checks) |
|---|---|---|
| `enabled` | `true` | bool — runs/stops `kwe-led-worker` |
| `mode` | `ambient` | `off`, `ambient`, `spectrum`, `ambient+pulse` |
| `brightness` | 100 | 0..=100 (%) |
| `rate_hz` | 10 | 1..=20 |
| `disabled_devices` | `[]` | ≤ 128 device ids (16 lowercase hex, `led.status` `worker_status.devices[].id`); `settings.set` **replaces** the list; stored sorted and unique |
| `off_when_display_off` | `true` | bool — while every display is powered down the driven devices are held at black (worker `blackout`), and resume on wake; keeps the display power helper running while `enabled` |
| `game_mode` | `false` | bool — while a fullscreen window covers every display (and the displays are awake) the lights follow the screen instead of being handed back; see Game mode below. Runs the occlusion helper even with `pause_when_covered` off |
| `white` | `false` | bool — white light hold: while on, `white_devices` are taken out of LED sync and held at steady white (`kwe led-white` toggles it) |
| `white_devices` | `[]` | ≤ 32 device ids (16 lowercase hex); `settings.set` **replaces** the list; stored sorted and unique, kept while `white` is off. Also the devices of `full_brightness` |
| `white_temperature` | 6500 | 2200..=6500 (K) — colour of the white light hold; 6500 is plain full white |
| `full_brightness` | `false` | bool — `white_devices` keep following the wallpaper, each colour raised to full output whatever `brightness` says. Exclusive with `white`: turning one on turns the other off; both `true` in one request is `invalid_params` |

An invalid `led` record in the file is repaired field by field, never
turning `enabled` on (see Global settings above); unknown fields inside it
are ignored. `settings.set
{"led": {"enabled": false}}` stops the worker (SIGTERM / stdin EOF → the
worker restores every device it controlled; 4 s grace, then SIGKILL);
`enabled: true` spawns it with a fresh restart budget. Every spawn passes
`--saved-modes <state_dir>/led-saved-modes.json` (review fixes A): the
worker persists the devices' pre-control modes there before taking a device
over, so a worker that was SIGKILLed / crashed / OOM-killed is cleaned up by
the next one (format and rules in `LED_PROTOCOL_V1.md`). Every other field
reaches the running worker as one merged `led_config` line — no respawn.

White light hold: the worker gets the effective set (`white_devices` while
`white` is on, else empty) as `--white-device ID` flags at spawn and as
`led_config.white_devices` when either setting changes. Pause and blackout
never clear it, and a device in `disabled_devices` is left alone even if
listed. `kwe led-white [on|off|toggle]` (default `toggle`; `--socket`
defaults to `$XDG_RUNTIME_DIR/kwe/daemon-v1.sock`) is the command for a
global shortcut. `white_temperature` goes to the worker as
`--white-temperature` / `led_config.white_temperature`, the effective
full-brightness set (`white_devices` while `full_brightness` is on and
`white` is off) as `--full-brightness-device ID` /
`led_config.full_brightness_devices`.

Daemon flags: `--led-worker <path>` (default `kwe-led-worker` beside the
daemon), `--no-led-worker` (state stays `worker_unavailable` /
`not_configured`), hidden `--led-sdk-port N` (tests/smokes: point the worker
at a stub server; default the worker's 6742). Every script under `scripts/`
that starts a daemon passes `--no-led-worker` or a stub `--led-sdk-port`
(`scripts/check.sh` enforces it); `scripts/dev-run.sh` starts without the
worker unless `KWE_DEV_LED=1` (real devices) or `KWE_DEV_LED_SDK_PORT=<port>`. The worker runs while
`enabled` is on, whether or not a renderer is live (device inventory and the
server state stay available to the UI). Spawn: cleared environment, own
process group, parent-death SIGTERM, `no_new_privs`, stdin/stdout pipes
nonblocking, stderr to the daemon journal, **no** network namespace. Restart
budget: at most 3 restarts per rolling 10 min (1 s apart) — the 4th
unexpected exit inside the window exhausts it — then `worker_unavailable` /
`restart_budget_exhausted` until the setting is toggled or `led.reprobe` is
called. A missing binary (`not_installed`) or one that cannot be executed
(`not_executable`: no execute bit, or EACCES at exec) is a quiet
`worker_unavailable` state, never a strike; `led.reprobe` re-checks it. A
worker silent for 30 s (heartbeat is 5 s) is stopped and restarted (one
strike). Stopping is bounded: SIGTERM, 4 s grace, SIGKILL, and a worker that
is still not reaped 2 s after SIGKILL (uninterruptible sleep) is given up on
with one `event=led.worker.unreaped` line, so neither a supervisor tick nor
daemon shutdown waits forever.

Restore-only pass (review fixes D, R-a): when a worker ended uncleanly
(non-zero exit, signal, wedged, SIGKILLed at the stop grace) and no
successor will adopt the saved-modes file — the restart budget is
exhausted, `led.enabled` was turned off, or the daemon is shutting down
before the respawn — the daemon runs `kwe-led-worker --restore-saved
--saved-modes <file> [--port N]` once (same spawn hardening, stdin and
stdout `/dev/null`). It restores the remembered devices' ORIGINAL modes
under the normal trust rules and never takes a device over
(`LED_PROTOCOL_V1.md` §Remembered modes file). Bounded: SIGKILL after 3 s
(`RESTORE_PASS_LIMIT`; the worker itself ends within ≈ 2.5 s), reaped from
the supervisor tick, never awaited there; at shutdown it is awaited in
place for at most the rest of `stop grace + 0.5 s` counted from the start
of shutdown (when the worker's stop grace began, not after the renderers
stopped; review fixes E) (≥ 0.5 s, ≤ 3 s). It is
never a restart strike, is skipped entirely when no saved-modes file
exists or no worker binary is runnable, and a normal spawn waits for it to
finish or be given up (≤ 5 s: the 3 s limit, then SIGKILL, plus at most
the 2 s kill-reap limit before an unreaped pass is dropped). Log lines: `event=led.worker.restore_pass pid=N
detail=started|finished exit=...|killed_at_limit`. Not surfaced in
`led.status`.

Feeding, all latest-wins and nonblocking (one pending line per stream, a
full pipe never blocks the supervisor thread, audio to the renderer, or
RPCs):

- `led_frame` = the ACTIVE renderer's frame file, `null` while nothing is
  promoted; synced every supervisor tick, so apply, playlist advance,
  restart, rollback and stop all reach it; re-sent after every worker spawn.
- Every `audio.forward` frame that passes the generation gate is teed to the
  worker as the renderer's exact `audio_bands` line — independent of the
  wallpaper's `audio` grant (the grant protects captured audio from
  untrusted wallpaper content; the LED worker is daemon code the user
  enabled). Review fixes B / C2: audio capture runs while `--audio-capture`
  was passed **or** LED sync demands audio (enabled, worker usable, mode
  `spectrum` / `ambient+pulse`, connected to an OpenRGB server, not paused;
  debounced — see BETA_M1d below), and before any renderer was ever
  promoted the capture worker's `generation: 0` frames reach the LED worker
  only (while it runs, in an audio mode, not paused) — so Spectrum works
  without a wallpaper. What renderers receive (superseding C2, R2, since
  2026-12-28): whoever produced the frame and whatever started capture, the
  global `audio_response` setting, the generation gate and the
  per-wallpaper `audio` grant decide. With the setting off no renderer
  receives `audio_bands`, even one holding the grant (test
  `supervisor::tests::audio_response_setting_off_keeps_capture_from_a_granted_wallpaper`);
  a wallpaper whose grant was revoked receives nothing (test
  `supervisor::tests::led_only_audio_never_reaches_an_ungranted_wallpaper`).
- **Pause (orchestrator design choice, flagged for maintainer review):**
  while the effective F3/F4 pause verdict holds — `(pause_when_covered AND
  covered) OR (pause_when_display_off AND asleep)`, whether or not a
  renderer is live — the worker is told `mode: off` (devices go back to the
  user's own lighting); the configured mode is restored when the verdict
  clears. A mode change made while paused is stored and applied on resume.
- **Displays off (maintainer request 2026-11-15):** while every display is
  asleep and `off_when_display_off` is on, the worker is told
  `blackout: true` instead — the lights go off rather than back to the
  user's lighting. Blackout wins over the pause verdict (both usually
  arrive together; the worker gets ONE merged `led_config`, so there is no
  hand-back in between), needs no `pause_when_display_off`, and drops the
  LED audio demand. Mode `off` and disabled devices are left alone.

`led.status` (no params) → always success-shaped:

```json
{"enabled": true, "state": "active", "reason": null, "paused": false,
 "settings": {"enabled": true, "mode": "ambient", "brightness": 100, "rate_hz": 10, "disabled_devices": []},
 "worker": {"available": true, "running": true, "pid": 4242, "stopping": false, "restarts": 0,
            "restart_budget_exhausted": false, "last_exit": null, "status_age_ms": 180,
            "last_restore": null, "status_lines_rejected": 0},
 "worker_status": {"version": 1, "type": "led_status", "seq": 12, "state": "active", "reason": null,
                   "mode": "ambient", "brightness": 100, "rate_hz": 10,
                   "server": {"port": 6742, "reachable": true, "protocol": 5, "server_protocol": 5, "next_probe_ms": null},
                   "frame": {"state": "ok", "sequence": 4711, "width": 1920, "height": 1080},
                   "audio": {"fresh": false, "bands": null},
                   "device_count": 1,
                   "devices": [{"id": "9d0c2b7e5a1f3c44", "name": "Keyboard", "vendor": "...", "serial": "...",
                                "location": "...", "type": 5, "leds": 104, "enabled": true, "controlled": true,
                                "zones": [{"name": "Keys", "type": "matrix", "leds": 104, "matrix": [6, 22]}],
                                "zones_truncated": false}],
                   "devices_truncated": false,
                   "counters": {"ticks": 130, "updates_sent": 256, "update_errors": 0, "frames_read": 130,
                                "connects": 1, "disconnects": 0, "stdin_lines": 3, "stdin_rejected": 0,
                                "stdin_ignored": 0, "audio_frames": 0}},
 "tee": {"audio_sent": 0, "audio_coalesced": 0, "write_errors": 0}}
```

| `state` | `reason` | Meaning / UI |
|---|---|---|
| `disabled` | `null` | setting off |
| `worker_unavailable` | `not_configured` \| `not_installed` \| `not_executable` \| `restart_budget_exhausted` | no worker; "Check again" = `led.reprobe` |
| `starting` | `null` \| `restarting` \| `worker_stopping` | spawned but no status line yet / between restarts / previous worker still restoring |
| `connecting` | `null` | worker's first probe in flight |
| `server_absent` | `null` | **normal**: no SDK server on loopback — "enable OpenRGB's SDK server (SDK Server tab) or run `openrgb --server`" |
| `active` | `null` | driving the enabled devices (`device_count` may be 0; `worker_status.driven_count` = devices driven) |
| `active` | `waiting_for_source` | connected, **no device taken over**: the mode has nothing to show yet (no frame for `ambient`/`ambient+pulse`, no fresh audio for `spectrum`); passed through from the worker |
| `active` | `display_off` | displays asleep: the enabled devices are held at black (`off_when_display_off`) |
| `off` | `paused` \| `null` | connected, devices restored: by the pause verdict, or the user chose mode `off` |
| `degraded` | worker reason (`timeout`, `disconnected`, `io_error`, `protocol_error`, `unsupported_version`, `device_error`, `error`) \| `worker_unresponsive` | re-probing / worker silent ≥ 15 s |

`worker_status` is the worker's latest `led_status` line passed through
(≤ 32 KiB, ≤ 32 devices × 16 zones, strings ≤ 80 chars; schema in
`LED_PROTOCOL_V1.md`) while a worker runs, else `null`. `worker.last_restore`
is the `restore` summary from the last stopped worker's final line.
Errors: `led_unavailable` (no supervisor), `led_failed` (supervisor timeout).

`led.reprobe` (no params, or `{}`; anything else `invalid_params`) →
"Check again", rate-limited to one accepted call per 2 s:

```json
{"accepted": true, "action": "reprobe", "reason": null, "retry_after_ms": null, "status": {...led.status...}}
{"accepted": false, "action": null, "reason": "rate_limited", "retry_after_ms": 1400, "status": {...}}
{"accepted": false, "action": null, "reason": "worker_restarting", "retry_after_ms": 650, "status": {...}}
```

`action`: `reprobe` (the running worker probes the SDK server now and emits
a fresh status line; a no-op while connected) or `respawn` (the worker was
`not_installed` / `not_executable` or out of restarts: the binary is
re-checked and the budget reset). `reason` when not accepted: `disabled`,
`not_configured`, `rate_limited`, `worker_restarting`. `retry_after_ms` is
set for `rate_limited` and (review fixes B, additive) for
`worker_restarting` — the time until the next spawn is due (or the previous
worker's remaining stop grace); `null` otherwise. The new state arrives in a later
`led.status` (poll; ≤ 250 ms worker-side).

`worker_status` passes the canvas C1 additions through unchanged (the
daemon re-serialises the line with the same `kwe-led-protocol` types):
`canvas` `{loaded, placements, stale, error}` and per zone `name`,
`leds_min`, `leds_max`, `segments` (`LED_PROTOCOL_V1.md` §Status).

### Lighting canvas *(canvas C1b)*

Where each OpenRGB zone sits on the sampled wallpaper frame (plan
`docs/backlog/OPENRGB_CANVAS.md` Part A; format and bounds
`LED_PROTOCOL_V1.md` §Canvas file). Stored in its **own** file
`led-canvas-v1.json` in the state directory (beside `settings-v1.json`, not
in the `led` settings record): exactly the protocol encoder's output
(compact JSON + newline, ≤ 64 KiB), written atomically with the shared
state-file helper (0600 file in the 0700 directory, fsync, rename). The
canvas is independent of `led.enabled`: it can be read and edited while LED
sync is off.

- On load a missing file is the empty canvas. A file that cannot be read,
  is not a bounded regular file (symlinks are not followed) or fails
  `decode_canvas_file` (JSON, unknown field, version, any bound) never stops
  the daemon: one `event=led_canvas.reset detail="..."` journal line, the
  file is quarantined like the settings store does
  (`led-canvas-v1.json.invalid-<unix>-<nanos>`, newest 8 kept), and the
  daemon runs with the empty canvas; the next `led.canvas.set` writes a
  fresh file.
- Forwarding: the worker is told the file's absolute path,
  `{"type":"led_canvas","path":"<state_dir>/led-canvas-v1.json"}`, right
  after the `led_frame` line of every spawn (crash restarts included) while
  the canvas has at least one placement, and again after every successful
  `led.canvas.set` (same path = reload). An empty canvas is `led_canvas
  null` to a running worker; a freshly spawned worker gets no canvas line
  then (it starts without a canvas), so installs that never placed a zone
  see no extra traffic. Latest wins, nonblocking, one pending line, like
  `led_frame`. The worker reads the file itself: it runs as the same user
  with no mount/user namespace (see the spawn hardening above), so the
  state directory is readable to it; no copy is made. A path the wire
  cannot carry (non-UTF-8, `.`/`..`) degrades to `null` with
  `event=led.canvas_unencodable`.

`led.canvas.get` (no params, or `{}`; anything else `invalid_params`) →
the persisted, normalised canvas:

```json
{"canvas": {"version": 1, "placements": [
  {"device": "0123456789abcdef", "zone": 0, "zone_name": "Channel A1",
   "label": "", "first": 0, "count": 0,
   "x": 0.0, "y": 0.0, "w": 1.0, "h": 0.1, "rotation": 0, "reverse": false, "layout": "auto"},
  {"device": "0123456789abcdef", "zone": 1, "zone_name": "Channel B7",
   "label": "Back Edge MB", "first": 0, "count": 14,
   "x": 0.0, "y": 0.4, "w": 0.05, "h": 0.3, "rotation": 90, "reverse": false, "layout": "line"}]}}
```

`{"canvas": {"version": 1, "placements": [], "zone_names": []}}` when nothing
is stored. *Zone names* (additive): the answer always carries
`"zone_names"` (possibly `[]`), the user's names for zones
(`[{"device", "zone", "zone_name", "name"}]`, display only;
`LED_PROTOCOL_V1.md` §Canvas file). A daemon older than this (release 18 and
before) answers without the key; a client reads that as no names.
Every placement always carries `label`, `first` and `count` (canvas parts:
a labelled LED sub-range of a zone, `count` 0 = to the end of the zone,
`first: 0, count: 0` = the whole zone; `LED_PROTOCOL_V1.md` §Canvas file),
also when the stored file omits them at their defaults.

`led.canvas.set` `{"canvas": {"version": 1, "placements": [...]}}` →
validates and normalises with `kwe-led-protocol` (`rotation`, `reverse`,
`layout`, `label`, `first`, `count` default to `0`, `false`, `"auto"`, `""`,
`0`, `0` — a client that never sends the part fields gets exactly the
whole-zone behaviour; coordinates up to 0.001 outside the frame are clamped
in), checks the encoded size (≤ 64 KiB), persists,
forwards, and answers the effective canvas in the `led.canvas.get` shape.
The whole canvas is replaced; `placements: []` clears it. `zone_names` may
be absent (= no names, so a set without it clears them too). A daemon
older than zone names rejects the key as an unknown field
(`invalid_params`), so **clients must not send `zone_names` while the list
is empty** — the manager leaves it off the wire then, and an older daemon
keeps accepting every canvas without names. Name errors (`invalid_params`):
empty or > 80-char `name`, zone ≥ 64, a duplicate `(device, zone)`, > 256
entries, unknown fields, or the whole encoding over 64 KiB. Errors:
`invalid_params` (with `detail`) for unknown params or canvas fields,
version ≠ 1, any placement bound (also `label` > 80 chars, `first` > 8191,
`count` > 8192), a duplicate `(device, zone, first)` (`detail` "placement
<i>: duplicate device/zone/first"), overlapping LED ranges of one `(device,
zone)` ("placement <i>: LED range overlaps placement <j> on the same
device/zone"; `count` 0 extends to the end), > 256 placements, or an
encoding over 64 KiB — nothing is written or sent;
`led_failed` when the supervisor did not answer or the atomic write failed
(the stored canvas is unchanged); `led_unavailable` without a supervisor.

`led.identify` `{"device": "<16 hex>", "zone": N, "first": F, "count": C,
"ms": M}` (`ms` optional, default 2000; `first`/`count` optional, default 0
= the whole zone, otherwise a canvas part's LED range with the canvas
meaning, passed through) → sends `led_identify` to the running worker
(flash that zone — or only that LED range of it — white, everything else
dim, then resume — worker behaviour slice C2):

```json
{"sent": true}
```

Bounds are the protocol's (device id, `zone` < 64, `ms` 100..=5000,
`first` ≤ 8191, `count` ≤ 8192);
violations and unknown params are `invalid_params`. It is sent only while
a worker runs, is connected to an OpenRGB server (fresh status line,
`server.reachable`) and is driving (worker state `active`; the worker
ignores identify in mode `off`), for a device not in
`led.disabled_devices`; otherwise
`{"error": "led_unavailable", "reason": "...", "detail": "..."}` with
`reason` `disabled` (`led.enabled` off), `not_configured`
(`--no-led-worker`), `device_disabled` (the device is in
`led.disabled_devices`), `worker_not_running` (unavailable, restarting or
stopping), `not_connected` (e.g. `server_absent`, `connecting`,
`degraded`), `paused` (the F3/F4 pause verdict holds the worker in mode
`off`) or `off` (the configured mode is `off`, or the worker still reports
`off` because a resume has not reached it yet). The checks run in that
order (after `invalid_params`). `led_unavailable` without `reason` still means "no
supervisor"; `led_failed` = supervisor timeout. A newer identify replaces
one still waiting for pipe space. The zone is not checked against the
inventory daemon-side; an unknown zone is the worker's to handle
(`LED_PROTOCOL_V1.md` §`led_identify`).

## Audio and media control

*(BETA_M1a: daemon-side producers/forwarders for the two media wire types.)*

`audio.forward` accepts `generation` and a stereo `frame` of `f32` bands per
channel. Band counts must be exactly 16, 32, or 64 (values finite, `0..=1`):

```json
{
  "generation": 4,
  "frame": {"left": [0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1], "right": [0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1]}
}
```

`media.state` accepts `generation` plus `playback` (`playing`, `paused`, or
`stopped`) and optional `title`, `artist`, `album`, `position_seconds`, and
`duration_seconds` (finite, `0..=86400`):

```json
{
  "generation": 4,
  "playback": "paused",
  "title": "Track",
  "position_seconds": 12.5
}
```

Both are encoded through the versioned protocol types in
`docs/INPUT_PROTOCOL_V1.md` — band counts and value ranges are rejected by the
protocol constructors before any worker message exists. The generation must
match the current promoted display generation exactly (like pointer input).
A stale generation or an absent promoted renderer fails the request with
`{"error": "supervisor_failed", "detail": ...}` (the `detail` names the
reason, e.g. `audio frame display generation is stale or invalid`); retry
only after re-reading `renderer.status` for the current `display_generation`.
Each stream is latest-wins: one pending frame per stream, replaced — not
queued — when the worker pipe is under backpressure, counting into
`audio_coalesced` / `media_coalesced`.

*(M2c: the audio grant gates delivery — see Permission grants. Frames for a
wallpaper whose record denies audio are dropped before they reach the worker
pipe, counted in `audio_grant_dropped`; the worker itself keeps running, and
the ack protocol is unaffected.)*

### BETA_M1d: the daemon's audio capture producer

`kwe-daemon --audio-capture` spawns `kwe-audio-worker` (default
`kwe-audio-worker` beside the daemon executable; `--audio-worker <path>` and
`--audio-capture-node <id>` override the binary and the PipeWire capture
target). The worker is managed like a renderer child — own process group,
`no_new_privs`, parent-death signal, bounded SIGTERM-then-SIGKILL stop — but
with two differences: it is restarted on *any* unexpected exit (at most 3
restarts within a rolling 10-minute window; beyond that it is disabled for the
daemon's lifetime with a one-time log), and it inherits the daemon environment
because PipeWire capture needs the session's `XDG_RUNTIME_DIR`.

**When capture runs (review fixes B, narrowed in C2 / R1).** The worker
runs while `--audio-capture` was passed OR LED sync demands audio (scene
and web workers capture on their own under `--audio-response` and never
start it). LED sync
demands audio while ALL of: `led.enabled` on; a usable LED worker (not
`--no-led-worker`, not `not_installed`/`not_executable`/out of restarts);
mode `spectrum` or `ambient+pulse`; the LED worker reports a reachable
OpenRGB server in state `active` (driving, or `waiting_for_source` — the
bootstrap: Spectrum needs audio to leave it) or `off` outside a pause (the
moment before a resume reaches the worker), with a status line younger than
15 s; and the F3/F4 pause verdict does not hold. The demand **rises at
once** and **falls 10 s** (`led::AUDIO_DEMAND_HOLD`) after its live reason
(connected and not paused) went away, so a connect/disconnect flap or a
quick pause toggle does not restart `pw-record`; a settings change that
removes the need (disabled, non-audio mode, worker unusable) drops it at
the next supervisor tick, without the hold. The supervisor publishes the
demand every tick and the capture service follows it within ~100 ms: it
starts capture when the demand rises and stops it (SIGTERM, 1 s grace,
SIGKILL; no restart strike) when it falls and the flag was not passed. The
default mode `ambient` never captures, and an audio mode with no OpenRGB
SDK server running captures nothing; choosing an audio mode in Settings is
the opt-in. The restart budget applies whatever the reason; once exhausted,
capture stays off for the daemon's lifetime.

Capture is on while any reason holds; `reasons` lists them in the order
`audio_capture_flag`, `led_sync`. The LED worker receives
every capture frame that passes the generation gate (generation 0 while no
renderer was ever promoted; used only in an audio mode). Renderers receive
frames only while the `audio_response` setting is on and the live
wallpaper holds the audio grant — the same rule for the daemon's own
capture and for `audio.forward` frames from any other caller (tests, an
external producer).

`audio.status` (no params) reports:

```json
{"enabled": false, "active": true, "reasons": ["led_sync"], "pid": 1234, "restarts": 0, "disabled_reason": null}
```

`enabled` mirrors the `--audio-capture` flag (unchanged meaning); `active`
(additive) is "capture is wanted now" and `reasons` (additive) says why —
`audio_capture_flag`, `led_sync` (LED sync demands it, including the 10 s
hold after it stopped needing it), or empty when capture is off; `pid` is the
live worker (or `null`); `restarts` counts bounded respawns;
`disabled_reason` is `"too_many_restarts"` once the budget is exhausted.

Producer contract (`kwe-audio-worker`):

- It pushes at most `--max-fps` frames per second (default 30), one request
  per connection, each envelope `{"version":1,"id":N,"method":"audio.forward",
  "params":{"generation":G,"frame":{"left":[...],"right":[...]}}}`.
- The `generation` is learned from `renderer.status` and refreshed whenever a
  push is rejected with `supervisor_failed` (stale generation). While no
  renderer has ever been promoted (`display_generation` 0) the worker re-polls
  `renderer.status` on a bounded interval (500 ms) and, in between, pushes
  its latest frame with `generation: 0` (review fixes B). The daemon accepts
  a generation-0 frame only while `display_generation` is 0 and LED sync
  would use it (worker running, audio mode, not paused): it goes to the LED
  worker alone and the call answers `renderer.status`. Otherwise it is
  rejected as `audio frame display generation is stale or invalid`, and the
  worker backs off to one push per poll interval — it does not spam
  rejections at the daemon (an older daemon's `invalid_params` for
  generation 0 backs off the same way).
- While the daemon runs with `--audio-capture` and no renderer is promoted,
  the daemon converts its own worker's
  `{"error": "supervisor_failed", "detail": "no promoted renderer is
  available for audio forwarding"}` responses into `{"ok": true,
  "result": {"status": "dropped"}}` — a silent latest-wins drop with
  rate-limited daemon logging. Every other caller (and every other failure
  detail, including stale generations) keeps the `supervisor_failed` error
  shape unchanged.
- Worker exit codes: 0 graceful SIGTERM, 74 capture-node resolution failure
  (pw-dump missing/unparsable/no sink), 75 capture failure (pw-record missing,
  failed to start, or died). The daemon's restart policy treats every exit
  while running as unexpected except its own shutdown SIGTERM.

## Wallpaper apply and assignment control *(BETA_M4a)*

The live-apply lane gives clients a bounded transaction that maps an output
name to a catalog wallpaper: validate, start the renderer through the
supervisor, wait (bounded) for promotion to a live phase, persist the
assignment, then switch the Plasma wallpaper plugin via the KDE wallpaper
scripting API. The transaction semantics, exact script templates, store
format, and safe-mode restore contract are documented in
`docs/BETA_M4.md`; this section is the wire contract.

- `wallpaper.outputs` — live output enumeration. No params. Returns
  `{"outputs": [{"name", "screen", "desktop_id", "desktop_index",
  "geometry", "enabled", "connected", "wallpaper_plugin", "config_group",
  "image"}]}`. The enumeration combines one bounded `kscreen-doctor` run
  (geometry/enabled/connected) with one read-only `evaluateScript` probe
  (desktop mapping) and is cached 5 s per call — never indefinitely, and
  the apply transaction always probes fresh.
- `wallpaper.apply` — params `{"output", "wallpaper_id", "kind", "content",
  "width"?, "height"?, "fps"?, "retry"?, "scaling"?}` (`fps` 30 default;
  `retry` false; `scaling` `aspect`). **F1 (2026-08-22):** `width`/`height`
  omitted → the frame canvas is derived from the output's geometry (its own
  aspect, long edge capped at 2560, even pixels, never below 64; no geometry
  → the legacy 960x540); explicit values are used as given, bounded by the
  frame protocol as before. `scaling` is `aspect` (fit, letterbox — the
  pre-F1 behaviour), `fill` (crop to cover) or `stretch`; it is passed to
  the renderer as `--scaling`, reported by `renderer.status` (`scaling`) for
  the display plugin's frame → output mapping, and persisted in the
  assignment (`assignments-v1.json`, additive field, older records read as
  `aspect`). The success result's `applied` record carries `width`,
  `height` and `scaling` as resolved. `kind`/`content` follow the
  `renderer.start` rules; the `test` kind is not assignable. Completes on
  renderer *promotion* (phase `live` or `awaiting_ack`), not on display
  acknowledgement. Success returns the persisted assignment with
  `applied_at_unix_seconds`. `retry: true` (BETA B4) clears this
  wallpaper/content/kind identity's failure record before starting —
  exactly what `renderer.retry` does — for a client that saw
  `apply_quarantined` and wants to try anyway; it never clears anything
  else.
- `wallpaper.restore` — params `{"output"}`. Reverts the saved previous
  plugin/config-group/image, or restores the stock `org.kde.image` plugin
  with the first present stock image when no assignment exists; returns
  `{"output", "mode": "assignment"|"stock", "wallpaper_plugin",
  "image"}`. Always succeeds on a real output.
- `wallpaper.assignments` — the full bounded assignment store. No params.
  Each record: `{"wallpaper_id", "kind", "content", "width", "height",
  "fps", "scaling", "capability_limitations", "applied_at_unix_seconds",
  "previous"}` — `capability_limitations` (SR-1c3) is the tolerated-missing
  capability ids the SR-1c gate found on that apply, `[]` when none or for
  a non-scene kind; see the SR-1c gate section below for how it is set.

Error responses (all fail closed; detail is bounded): `invalid_params`,
`apply_unknown_wallpaper`, `apply_incompatible`, `output_missing`,
`apply_busy` (no detail), `shell_unreachable`, `display_unavailable`,
`apply_failed` (already rolled back), `apply_quarantined`, `service_stale`,
`restore_failed`, and `apply_unavailable` when the daemon has no apply lane.

`apply_quarantined` (BETA B4): the supervisor's persisted record for this
identity is quarantined — `max_failures` strikes under the running build.
Detail: `disabled after N failures under this build; last failure:
<record detail>`. Nothing was started and no shell script ran. Failure
records are scoped to the build that earned them (`build_id` in
`supervisor-v1.json`: daemon version + executable stamp + every renderer
binary's size/mtime); a daemon built differently drops them at load
(`event=renderer.quarantine_reset`), so an upgrade never inherits a ban.
Renderer *refusals* — a candidate exiting 73 (`backend_reject`) or 74
(`no_drawable_content`) before its first publish — are not strikes at all:
the supervisor reports `last_failure: "refused"` with the worker's detail,
schedules no restart, and persists nothing (phase `stopped`, or
`rolled_back` when a previous renderer is live); the apply lane reports
them as `apply_failed` with that detail.

`service_stale` (BETA B4): the daemon's own executable was replaced on disk
after it started (package upgrade without a restart). `wallpaper.apply` is
refused with the restart command in the detail; `health` carries
`service_stale: true`. Nothing else is gated (the playlist lane keeps
running its own applies).

`display_unavailable` is the narrow case where the enumeration never ran
because no display server was in reach — a daemon started before its desktop
session, which cannot enumerate outputs and reports so with an actionable
detail rather than an empty list. The daemon first tries to recover a display
environment from the systemd user manager; this code means that failed too.

**SR-1c: the scene apply gate.** For `RendererKind::Scene` only, `wallpaper.apply`
runs a staged preflight inspection (the same bounded `scene.inspect`
containment `inspect.rs` uses, `InspectConfig` reused verbatim) before
touching the current wallpaper or starting any renderer/canary. Two
capability sets, single-sourced in kwe-core
(`SCENE_CAPABILITIES_IMPLEMENTED`, `SCENE_CAPABILITIES_LIMITATION_TOLERATED`
— see `docs/SCENE_CAPABILITIES.md`), classify the scene's `required`
capability ids:

- Inspection outcome `inventoried`: `missing = required − IMPLEMENTED`,
  split into `blocking = missing − TOLERATED` and
  `limitations = missing ∩ TOLERATED`.
  - `blocking` non-empty → the apply fails CLOSED before anything is
    touched (no renderer starts, the previous wallpaper/assignment is
    untouched) with `apply_incompatible` and `{"missing": [sorted
    blocking ids]}`. This deliberately reuses the same `apply_incompatible`
    wire code the catalog-kind-mismatch case already used (a different
    Rust-level cause, same "this content is incompatible" category from an
    API consumer's point of view).
  - Otherwise the apply proceeds; `limitations` (possibly empty when
    non-empty) rides along on the success result as `"limitations":
    [...]` and is mirrored into that apply's `renderer.status` as
    `capability_limitations`. **SR-1c3 (2026-08-28):** also persisted into
    the assignment record itself (`capability_limitations`, additive
    `#[serde(default)]` field — an old record without it loads with an
    empty list), so `wallpaper.assignments` reports it even for an output
    the daemon has not re-rendered since a restart (SR-1c's own recorded
    open risk, now closed). Rebuilt fresh on every successful apply, never
    merged: a later fully-compatible apply on the same output replaces the
    prior list with an empty one. Assignments themselves are still NOT
    auto-reapplied on daemon start (only the playlist session's own
    restart-restore does that, through the real transaction, which
    recomputes this field the normal way) — the persisted field's job here
    is purely so a client reading `wallpaper.assignments` can show the
    right notice for a wallpaper that is still "assigned" per the store
    even before anything re-renders.
- Inspection outcome `incompatible` (the inspector itself refuses the
  content: parse-error/oversize/unrecognized-input) → also
  `apply_incompatible`, with `{"missing": [], "inspection_reason":
  "<reason>"}`.
- Inspection outcome `unknown` (any reason: timeout, `report-*`,
  inspector unavailable/failed) → the apply **proceeds exactly as
  today** — an infrastructure failure never blocks an apply — with
  `{"inspection": "unavailable", "inspection_reason": "<reason>"}`
  attached to the success result for diagnosability.

Non-scene kinds (`video`, `web`) are entirely untouched: zero behavior
change, no inspection run. There is no inspection cache: a `retry: true`
apply re-runs the gate exactly like a fresh one (a scene's required set
never blanks or degrades because the daemon remembered a prior verdict).

The switch/restore/probe scripts are executed with
`qdbus <service> /PlasmaShell evaluateScript <script>` — no shell, argv
only, bounded 5 s deadline, 64 KiB output caps; the daemon never embeds
wallpaper content in a script, and the pure script builders are
unit-tested for exact strings and escaping.

*(BETA_M4c:)* `--plasma-switch-command <path>` replaces the **whole**
Plasma shell evaluation boundary — enumeration and switch scripts alike —
with `<path> <script>` run through the same bounded machinery (5 s
deadline, 64 KiB caps, no shell, no environment mutation). Integration
smokes stub the boundary with it so no live session is touched; live
enablement (BETA_M4d) leaves it unset and runs the real qdbus.

*(BETA_M4c:)* `--playlist-output <output>` — the output playlist-driven
assignments target. The playlist session drives the same apply transaction
on entry changes (timer advance, policy switch, manual play,
resume-after-restart); there is **no new RPC method** — the output is a
daemon flag, not a client param. When unset, the lane resolves the output
at apply time: the last assigned output whose wallpaper is a member of the
active playlist, else the first enabled and connected output, else
`output_missing`. A failed playlist apply rolls back exactly like
`wallpaper.apply` (renderer stopped if ours, assignment store reverted; the
display freezes on the supervisor's last-known-good frame until the next
successful apply) and backs off exponentially (1 s doubling to a 30 s cap);
while a foreign (user) renderer is live the session yields to it — a `Busy`
from the shared transaction lock or a foreign renderer live after the lock
is a transient yield, never a failure, and clears any armed backoff.

**SR-1c2: the playlist lane runs the same scene capability gate.** The
playlist apply lane (`PlaylistApplyLane::apply_playlist`, driving the
timer/policy-advance/manual-play/restart-restore transaction above) runs
the identical SR-1c gate — single-sourced classification
(`scene_capability_gate` in `apply.rs`) — placed at the same point in the
transaction: the last step before any renderer/wallpaper touch. Only the
refusal's HANDLING differs from `wallpaper.apply`:

- A `blocking`-missing required capability, or the inspector's own
  `incompatible` refusal, is **not** a hard client-facing failure the way
  a direct `wallpaper.apply` gets: the lane returns the same
  `ApplyError::CapabilityGate` (`apply_incompatible`, `{"missing": [...]}`
  or `{"missing": [], "inspection_reason": "<reason>"}`), and the
  playlist session's own fold logic treats it as **skip-and-advance**
  instead of a generic apply failure — the refused entry is recorded
  (`event=playlist.entry_gate_refused wallpaper=<id>
  missing=<comma-separated ids>`) and excluded from the next decision the
  same way a crash-quarantined entry already is (`unavailable_ids` in
  `SessionStatus`), so the playlist advances to the next eligible entry.
  It is never retried with a backoff timer the way a transient apply
  failure is — the gate's answer cannot change on its own between one
  playlist tick and the next, only a rebuilt daemon or an edited scene
  changes it, so retrying on a clock is pointless; re-evaluating the
  playlist (deactivate/reactivate, or a daemon restart) clears the
  exclusion. A refusal never wedges or stops the playlist.
- A `limitations` (tolerated-missing) or `unknown`-outcome (inspector
  timeout/unavailable/failed) result proceeds exactly like
  `wallpaper.apply`: `capability_limitations` rides into the started
  worker's `StartSpec`/`renderer.status` the same way, and the
  `"inspection"`/`"inspection_reason"` notes merge into the (internal,
  not RPC-surfaced) apply result the lane returns to the session worker.

## Lifecycle and recovery

The daemon starts each worker in a new process group with `no_new_privs` and a
Linux parent-death signal. It opens only the configured renderer executable
for the requested kind — a missing kind binary fails the launch closed rather
than falling back to another renderer — and passes bounded arguments directly.
*(M1a: `--content <path>` follows `--fps` for kinds with content.)* The
inherited environment is replaced by a per-kind allowlist: every renderer gets
`PATH=/usr/bin:/usr/sbin:/bin` and its own private `HOME` at
`<daemon runtime dir>/home-<launch_serial>` (created chmod 0700 per launch —
web renderers hold a profile lock under `$HOME`, so a shared `HOME` would
make the canary and active worker contend during handoff); the web kind
additionally inherits the daemon's `XDG_RUNTIME_DIR` (Chromium needs it;
video/scene/test deliberately do not get it). Renderer stderr is piped into a
bounded ring (64
lines / 16 KiB, drained nonblocking per supervisor tick and once more after
exit) and surfaced through `renderer.status`; on an unexpected exit the
drained tail (last 8 lines) is folded into the failure `detail` so crash
diagnostics survive the worker teardown. It cannot grow logs or feed the
control stream. Before exec it also applies finite address-space, output-file,
descriptor, and UID-scoped process ceilings and disables core dumps. Any
failure to install the policy fails the launch.

Per-kind policies replace the alpha's single set: startup timeouts default to
6 s for video, 6 s for scene (two sequential libmpv VideoLayer opens), and 10
s for web (Chromium's cold start); everything else keeps the global 3 s;
resource limits default to the global budget
(address-space 4096 MiB, file 160 MiB, 256 descriptors, 1024 processes) except
web and video. *(M2b:)* web overrides all three — a 131072 MiB virtual
address space, 1024 descriptors, and a 32768-process ceiling — because
Chromium 151's V8 sandbox reserves ~53 GiB of virtual address space per
process at exec, and the DevTools pipe bootstrap fails *silently* (no stderr,
the browser just never answers the pipe) whenever `RLIMIT_AS` sits below a
~98 GiB budget floor; the old 16384 MiB budget SIGTRAPs the browser at exec.
The budget is purely virtual — resident RSS stays ~250 MB per browser process
(measured) — so resident protection comes from the supervisor timeouts and,
at runtime, from the systemd `MemoryMax` of the containing unit. The video
override remains the process ceiling with `--renderer-video-processes`
(default 32768 — the top of the validated range); the web process ceiling
exists because spawning the bwrap sandbox forks a new process tree and the
kernel's `RLIMIT_NPROC` check counts every thread of the uid
(`user->processes`), so the global 1024 ceiling guards the whole desktop, not
the worker, and a normal desktop session commonly runs more than 1024 threads
— libmpv's thread creation then fails with EAGAIN and `mpv_create` hangs in
its failure path, and bwrap's fork fails with EAGAIN the same way (measured).
The scene kind also overrides the process ceiling with
`--renderer-scene-processes` (default 32768) because it may own two libmpv
cores; its file-size ceiling remains 160 MiB, matching bounded package-video
extraction. Per-renderer protection comes from `RLIMIT_AS` plus the supervisor timeouts
(startup/frame/handoff), not from `NPROC`. The daemon flags
`--renderer-video-startup-timeout-ms`, `--renderer-web-startup-timeout-ms`,
`--renderer-web-address-space-mib`, `--renderer-web-open-files`,
`--renderer-video-processes`, `--renderer-web-processes`, and
`--renderer-scene-processes` tune these; `--renderer-scene-startup-timeout-ms`
tunes the scene load budget;
frame timeouts and the canary stay global. *(M2b:)* web renderers also take
`--renderer-web-heartbeat-ms` (default 5000) and
`--renderer-web-heartbeat-max-failures` (default 3): the worker probes the
page's renderer main thread every interval and exits 73 after consecutive
failures, so a page wedged after first paint cannot hide behind the keepalive
re-publication forever (docs/BETA_M2.md §5.3). Per-kind renderer binaries default
to `kwe-<kind>-renderer` beside the daemon executable (`--renderer-video`,
`--renderer-web`, `--renderer-scene` override; `--renderer` keeps meaning the
test kind).

Before promotion, the daemon requires at least three advancing frames across a
bounded canary interval. A failed candidate is restarted and quarantined
without replacing a healthy active source. On promotion, the old source remains
available until display acknowledgement. Failure before acknowledgement
restores the old worker and retains its static fallback.

On process termination, the daemon sends `SIGTERM`, waits for a bounded grace period,
escalates the entire worker process group to `SIGKILL`, and reaps the child.
Automatic restarts use a bounded delay and failure count. The default third
equivalent failure persists a quarantine record and prevents another launch.

The state file is `supervisor-v1.json`, capped at 1 MiB and 256 identities in a
private state directory. *(M1a: identity keys are kind-qualified
`wallpaper_id:content_hash:kind` so a failing video cannot quarantine the same
id/hash under web or scene; pre-M1a records keyed `wallpaper_id:content_hash`
still match on lookup and migrate onto the qualified key on the next failure.)*
The latest acknowledged stable BGRA frame is converted to a bounded
P6 PPM still and atomically stored in alternating `last-good-a.ppm` and
`last-good-b.ppm` slots. The JSON state pointer changes only after the inactive
slot is complete, so the previously acknowledged still survives an interrupted
commit. These static files remain usable across daemon restart and do not
depend on the live mmap.

## Scene inspection *(draft, SR-0b/SR-0c/SR-1a/SR-1b)*

*(`docs/SR0.md` SR-0b/SR-0c and `docs/SR1.md` SR-1a/SR-1b: a one-shot,
daemon-supervised scene inventory inspector. Full wire format, stream caps,
and the `scene-inspection-v1` schema are `docs/REPORT_PROTOCOL_V1.md`,
frozen by SR-1a; this section covers only the `scene.inspect` RPC surface.
Names/the schema version and the known-key tables `inventory.rs` uses to
tell an unrecognized `scene.json` field from a recognized one (SR-2's typed
IR becomes the eventual authority) may still change pre-SR-1 freeze of the
RPC itself — see the breaking-change note below.)*

- `scene.inspect` `{"path": "/absolute/path/to/scene"}` → the inspector's
  validated `scene-inspection-v1` record verbatim. `path` must be a
  non-empty absolute path — a relative or empty path fails `invalid_params`
  before the daemon touches its inspector configuration.
- **SR-1b breaking change of the draft RPC surface** (allowed pre-SR-1
  freeze): the record's `"schema"` field is now `"scene-inspection-v1"`,
  not SR-0c's `"scene-feature-inventory-v0"` — any RPC consumer matching on
  the literal schema string must update. The record also gains
  `"capabilities_schema"` and a nullable `"backend"` field (see
  `docs/REPORT_PROTOCOL_V1.md`'s v0 → v1 mapping table). Every other field
  is unchanged.
- The daemon spawns `kwe-scene-inspector --input <path> --max-wall-ms <ms>
  --report-fd 3` under the same containment `renderer.start` gives every
  renderer worker: a private per-launch `HOME` (0700, removed on every exit
  path), `env_clear()` plus the shared `{HOME, PATH}` allowlist,
  `setpgid(0, 0)`, `PR_SET_PDEATHSIG` SIGKILL, a parent-pid check,
  `PR_SET_NO_NEW_PRIVS`, and the scene renderer kind's resource limits
  (never less contained than the renderer it stands in for). Unlike a
  renderer worker this is one bounded blocking call, not a supervised
  long-lived process: stdin is closed, stdout/stderr/the report FD are
  drained under a wall-clock deadline (default 10 s,
  `--inspector-wall-timeout-ms`), and the child is always reaped before the
  RPC answers.
- **The report itself now arrives over a dedicated report FD, not stdout**
  (`docs/REPORT_PROTOCOL_V1.md`, SR-1b): the daemon creates a pipe, dup2's
  the write end onto fd 3 in the child's `pre_exec` (before exec — see that
  document's "Report FD convention" section for the full ownership/closing
  rules), and reads exactly one `scene-inspection-v1` frame back through
  `kwe-report-protocol`'s `FrameReader`. stdout is still piped and drained
  (bounded, same cap as before) purely so a misbehaving or pre-SR-1b
  inspector binary cannot deadlock on a full pipe — its content is never
  parsed as the result anymore.
- `scene.inspect` is single-in-flight: the daemon runs at most one
  inspection at a time, on a dedicated thread, so it never blocks the
  single-threaded accept loop or any other RPC (`renderer.status`,
  `wallpaper.apply`, the pointer/audio relays) for the up-to-30-s duration
  a slow or hung inspection can take. Param validation (the `path` checks
  above) still answers inline and immediately. A `scene.inspect` that
  arrives while another is already running answers `inspector-busy`
  immediately instead of queuing or running a second inspector process;
  the gate clears as soon as the in-flight inspection's result is known,
  so the next call after that runs a real inspection again.
- Every non-success path answers a typed `{"outcome": "unknown", "reason":
  "..."}` result instead of an RPC-level error, so `scene.inspect` itself
  always succeeds (`"ok": true`) once its input validates — the record's own
  `outcome`/`reason` fields carry the result:
  - `inspector-unavailable`: no inspector binary configured, it failed to
    spawn, or the report pipe itself could not be created.
  - `inspector-busy`: another inspection is already in flight (see above).
  - `timeout`: the wall-clock deadline expired; the inspector's whole
    process group is SIGKILLed and reaped.
  - `report-oversize`: stdout OR the report FD exceeded its bound — the
    report FD's bound is `kwe-report-protocol`'s own stream caps
    (`MAX_TOTAL_PAYLOAD_BYTES` plus every frame's header bytes,
    `docs/REPORT_PROTOCOL_V1.md`); a report this large means the child
    misbehaved.
  - `inspector-failed`: a nonzero exit (report bytes ignored entirely in
    this case); carries a bounded (512-byte, lossy-UTF8) `stderr_tail`.
    This is also how an inspector binary that predates `--report-fd`
    resolves: it rejects the unknown flag with a clap usage error (exit 2,
    message on stderr), landing here with that usage error visible in
    `stderr_tail` (the version-skew window between an old inspector and a
    new daemon — daemon and inspector ship in the same package, so this is
    only a partial-upgrade window; SR-1d builds the fuller old/new matrix).
  - `report-missing` (SR-1b): the child exited 0 but its report stream
    contained zero `scene-inspection-v1` frames — either nothing at all, or
    only frames of a kind this daemon does not act on (an `Unknown` kind, or
    `scene-render-report-v1` before it has its own consumer).
  - `report-duplicate` (SR-1b): two or more `scene-inspection-v1` frames
    arrived in one stream — the codec itself does not adjudicate this
    (`docs/REPORT_PROTOCOL_V1.md`: "duplicate-kind policy ... is daemon
    policy, not codec"); this is that policy.
  - `report-malformed` (SR-1b): the report stream failed a codec-level check
    (bad magic/flags/reserved, a truncated frame, a stream-cap violation) or
    its `scene-inspection-v1` payload failed `validate_inspection` (wrong
    schema, a missing/wrong-typed field, or a digest mismatch); carries a
    bounded (256-byte) `detail` naming the specific failure plus the
    `stderr_tail`.
  - `parse-error` (SR-0c): the content hashed successfully but its
    `scene.json` (the file itself, or the package's `scene.json` entry) is
    not valid JSON, or — packages only — no `scene.json` entry could be
    located or read at all (`bounds.limits_hit` then also carries
    `pkg-no-scene-json`), or the entry exceeds the 16 MiB descriptor cap
    (`pkg-scene-json-oversize`).
  - On success, the record's own `outcome` is `inventoried` (hashed and
    inventoried successfully) or `incompatible` (unrecognized input, the
    input exceeded the inspector's own byte cap, or `parse-error` above).
    SR-0c (object-family only — see `docs/SR0.md`; materials are a
    follow-up slice) fills an `inventoried` record's `required`/`detected`/
    `unknown` from a bounded raw walk of `scene.json`'s `objects[]` array:
    `detected` names each capability found (`scene.layer.image`,
    `scene.layer.video`, `scene.layer.text`, `scene.particle`,
    `scene.layer.sound`, `scene.lighting`, `scene.effects`, plus
    `scene.package` for a package whose `scene.json` entry read
    successfully — even when its content then failed to parse) with a count
    and a bounded, sorted sample of logical object ids; `required` is the
    subset of those capabilities carried by at least one *active* object (no
    `visible` field, `visible: true`, or a property-bound `visible` value —
    WE's user-property convention, resolved later by SR-11) — except
    `scene.package`, which `required` always carries for a package whose
    entry read successfully: the container format is unconditionally
    required to render a pkg scene at all, independent of any object's
    visibility; `unknown` counts every root/object key and shape this pass
    does not recognize, never silently dropping one, with its own bounded
    sample list. Every list has a `truncated` flag and the walk itself is
    bounded (4096 objects, a wall-clock deadline checked periodically),
    both surfaced through `bounds.limits_hit` (`objects-cap`, `timeout`)
    exactly like the other caps above.
- No renderer worker state is touched by `scene.inspect`; it shares nothing
  with the active/candidate worker the rest of this document describes.

## Workshop *(Steam Workshop browsing)*

Worker-side contract (envelope, operations, error codes, item shape):
`docs/WORKSHOP_PROTOCOL_V1.md`. The daemon stays network-free: every
`workshop.*` call spawns `kwe-workshop-worker` once (hardened one-shot:
cleared environment with a private HOME, own process group, no-new-privs,
address-space/file-size/open-files/core limits, 40 s wall clock then
SIGKILL of the group, 4 MiB response cap).

- Timing: `workshop.*` calls are answered off the accept thread on the same
  connection and may take up to 45 s (40 s worker clock plus overhead);
  clients use a 60 s deadline. Every other method is unaffected.
- One operation per family may be in flight: `auth` (status, begin, poll,
  sign_out), `query`, `details`, `previews`, `mutation` (subscribe,
  unsubscribe). A second concurrent call in a family answers
  `{"error":"busy"}`; other families still run.
- Methods (params and results as in the protocol document, section 2):
  `workshop.auth.status` (`{worker_available, signed_in, account_name}`),
  `workshop.auth.begin` (`{challenge_url, poll_interval_ms, expires_in_ms}`),
  `workshop.auth.poll` (`{state, challenge_url, account_name}`),
  `workshop.auth.cancel` (`{}`), `workshop.auth.sign_out`
  (`{signed_in:false}`), `workshop.query`, `workshop.details`,
  `workshop.previews`, `workshop.subscribe`, `workshop.unsubscribe`.
- The pending sign-in (client id, request id, current challenge, deadline)
  lives in daemon memory only. `begin` replaces it, `poll` without one
  answers `no_pending_login`, a poll after the deadline answers state
  `expired` without contacting the worker, `signed_in`/`expired` and
  `cancel`/`sign_out` clear it, `challenge_changed` updates it.
- Errors: `{"error":CODE,"detail":string}`. Daemon codes: `busy`,
  `no_pending_login`, `invalid_params` (checked before any spawn: ids are
  1-20 digits and not 0, `page >= 1`, at most 60 preview items, bounded
  string lengths, at most 32 tags, unknown fields rejected),
  `worker_unavailable` (binary missing), `worker_failed` (spawn failure,
  timeout, oversize or unparsable output, non-zero exit). Worker codes
  (`signed_out`, `offline`, `timeout`, `rate_limited`, `steam_error`,
  `protocol`, `bad_request`, `internal`) pass through; `detail` is capped.
- Auth request and response bodies are never logged; the daemon never reads
  the worker's state directory (`<state dir>/steam`, previews in
  `<state dir>/workshop-previews`).
- Automatic catalog rescan: after a successful subscribe/unsubscribe, and
  whenever `steamapps/workshop/appworkshop_431960.acf` or
  `steamapps/appworkshop_431960.acf` of any discovered library changed
  modification time or size since the last scan (stat only, checked at most
  once every 2 s), the next `catalog` call performs the same rescan as
  `rescan` before answering.
- `kwe-daemon --workshop-worker PATH` overrides the worker binary (default:
  `kwe-workshop-worker` beside the daemon).
- `catalog` items carry `workshop_update_available` and `stats` carries
  `update_available` (W5, additive; derivation in
  `docs/WORKSHOP_PROTOCOL_V1.md` section 3).

## Current limits

- The generated and video renderers are the production-shaped workers
  exercised here; web and scene binaries arrive in later milestones. Video
  content validation is path-level in the daemon but decode-level in
  `kwe-video-renderer` (exit 73 on unreadable media), and the video lane runs
  end-to-end in `scripts/smoke-video.sh` including a deterministic pixel
  oracle (docs/BETA_M1.md, M1e acceptance).
- The packaged systemd unit bounds aggregate memory, swap, CPU, and task usage
  (raised in M1a to fit daemon + audio worker + Chromium);
  GPU-specific budgets and a stable seccomp allowlist remain later hardening
  work.
- The M1e Plasma display bridge consumes this local JSON contract in isolated
  staging/offscreen tests but is not installed or enabled on the live desktop;
  no D-Bus interface is exposed yet.
- The alpha status/ack exchange still uses the local JSON socket; a future
  stable display contract may move this control path to D-Bus.
