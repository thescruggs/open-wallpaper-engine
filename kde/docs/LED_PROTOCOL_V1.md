# LED worker protocol v1 (`kwe-led-worker`)

Contract between `kwe-daemon` (slice L3, `crates/kwe-daemon/src/led.rs`) and the isolated
OpenRGB LED sync worker (slice L2). Everything an integrator needs is here;
the code is `crates/kwe-led-worker` (binary + library) and the wire types are
`crates/kwe-led-worker/protocol` (package `kwe-led-protocol`). Plan:
`docs/backlog/OPENRGB_LED.md`. SDK client: `docs/OPENRGB_CLIENT.md`.

## Where the types live (and why)

- `kwe-led-protocol` (nested crate, serde only, no I/O, no network code) owns
  the stdin control lines, the stdout status lines, `device_id`, and every
  bound below. The daemon depends on **this crate only**, so no OpenRGB/LED
  code is linked into the daemon (`docs/backlog/OPENRGB_LED.md`
  §Architecture).
- `kwe-input-protocol` is **not** widened: renderers never see LED lines. The
  worker accepts the existing renderer `audio_bands` line byte-for-byte, so
  the daemon can tee the exact line it already writes to the renderer.

## Process model

- One process per daemon, no children, no `unsafe` beyond one SIGTERM/SIGINT
  handler install (same pattern as `kwe-audio-worker`).
- Network: TCP to `127.0.0.1:<port>` only (the client has no address field).
  **Do not run it in a private network namespace** — loopback there is not
  the host's loopback and OpenRGB would look permanently absent.
- Needs no environment variables, no `HOME`, no display; works under
  `env_clear()`.
- Recommended spawn (clone `audio.rs`): `setpgid(0,0)`, `PR_SET_PDEATHSIG =
  SIGTERM` (SIGTERM, not SIGKILL, so devices get restored), parent-pid check,
  `PR_SET_NO_NEW_PRIVS`; stdin = pipe (control), stdout = pipe (status),
  stderr = inherited (bounded diagnostics).

## Command line

| Flag | Default | Bounds | Meaning |
|---|---|---|---|
| `--port N` | 6742 | 1..=65535 | OpenRGB SDK port on 127.0.0.1 |
| `--mode M` | `ambient` | `off \| ambient \| spectrum \| ambient+pulse` | initial mode |
| `--brightness N` | 100 | 0..=100 | initial brightness cap, % |
| `--rate-hz N` | 10 | 1..=20 | initial LED update rate |
| `--frame PATH` | none | absolute, ≤4096 B, no `.`/`..` | initial frame file |
| `--disable-device ID` | none | 16 lowercase hex; repeatable | initially disabled device |
| `--white-device ID` | none | 16 lowercase hex; repeatable, ≤32 | device held white from the start (§White hold) |
| `--white-temperature K` | 6500 | 2200..=6500 | colour temperature of the white hold |
| `--full-brightness-device ID` | none | 16 lowercase hex; repeatable, ≤32 | device driven at full brightness from the start (§Full brightness) |
| `--blackout` | off | | start in blackout (displays asleep; see `led_config.blackout`) |
| `--probe` | | | print one `led_probe` JSON line and exit (below) |
| `--timeout-ms N` | 1000 | 1..=30000 | `--probe` I/O timeout (enumeration additionally ≤ 2 s) |
| `--saved-modes PATH` | none | absolute, ≤4096 B, no `.`/`..` | persist remembered device modes (below); without it they live in memory only |
| `--standalone` | off | | development: stdin EOF does not stop |
| `--restore-saved` | off | requires `--saved-modes` | one bounded restore-only pass over the saved-modes file, then exit 0 (below; review fixes D) |
| `--synthetic-audio` | off | | development: internal 32-band test audio (2 Hz bass pulse + sweeping peak) at the real pipeline's level (loudest band `0.06 / bands`, as −20 dBFS noise through `analyze_stereo`) |
| `--duration-s N` | none | 1..=3600 | stop (and restore) after N s |
| `--backoff-min-ms N` (hidden) | 1000 | 50..=60000 | first re-probe delay |
| `--backoff-max-ms N` (hidden) | 60000 | ≥ min, ≤60000 | re-probe delay cap |
| `--takeover-dwell-ms N` (hidden) | 1000 | 0..=60000 | tests: source present this long before takeover |
| `--min-retake-ms N` (hidden) | 5000 | 0..=60000 | tests: minimum time from a release to the next takeover |
| `--silence-release-ms N` (hidden) | 3000 | 100..=60000 | tests: sustained silence after which `spectrum` releases |

The daemon should pass the initial settings as flags (no startup race) and
use stdin lines for every later change. Usage errors exit 2 before anything
is opened.

Development run without the daemon (any OpenRGB or the stub):

```bash
cargo run -p kwe-openrgb --features stub --example stub_server   # prints {"port":N}
kwe-led-worker --port N --standalone --synthetic-audio \
    --mode ambient+pulse --frame /path/to/frame.bin --duration-s 10
```

## Exit codes

| Code | When |
|---|---|
| 0 | SIGTERM/SIGINT, `led_stop`, stdin EOF (not `--standalone`), `--duration-s` elapsed — always after the bounded restore |
| 1 | could not start its stdin thread (resource exhaustion) |
| 2 | usage error |
| `--probe`: 0 / 3 / 1 / 2 | reachable / server absent / other error / usage |
| `--restore-saved`: 0 / 2 | always 0 (nothing to do, unreachable, done) / usage |

An absent, refusing, stalling, or misbehaving OpenRGB server is **never** an
exit: it is a status. A non-zero exit or a signal death is a real crash and
may count toward L3's restart budget; a 0 exit after `stdin_eof` is the
daemon's own doing.

## stdin: control lines (daemon → worker)

NDJSON, one JSON object per line, ≤ **4096 bytes** including the newline
(`kwe_led_protocol::MAX_LINE_BYTES`, the renderer input cap). Encoders:
`encode_config`, `encode_frame`, `encode_canvas`, `encode_identify`,
`encode_status_request`, `encode_reprobe`, `encode_stop`; the worker decodes
with `decode_control`.

```json
{"version":1,"type":"audio_bands","sequence":4,"left":[...16|32|64 floats 0..1],"right":[...]}
{"version":1,"type":"led_config","mode":"ambient+pulse","brightness":60,"rate_hz":15,"disabled_devices":["0123456789abcdef"]}
{"version":1,"type":"led_frame","path":"/run/user/1000/kwe/frames/worker-7.bin"}
{"version":1,"type":"led_frame","path":null}
{"version":1,"type":"led_canvas","path":"/home/u/.config/kwe/led-canvas-v1.json"}
{"version":1,"type":"led_canvas","path":null}
{"version":1,"type":"led_identify","device":"0123456789abcdef","zone":2,"ms":1500}
{"version":1,"type":"led_identify","device":"0123456789abcdef","zone":2,"first":7,"count":12,"ms":1500}
{"version":1,"type":"led_status_request"}
{"version":1,"type":"led_reprobe"}
{"version":1,"type":"led_stop"}
```

| Type | Semantics |
|---|---|
| `audio_bands` | The renderer line from `kwe-input-protocol`, unchanged and validated by its own decoder. Latest wins; `sequence` is ignored. Fresh for 500 ms, then treated as "no audio". A frame whose **window level** — the sum of its mono raw bands `mean(l, r)` — is below **6.4e-4** (≈ −56 dBFS) is **silence** (review fixes D, M1; see §Audio levels) unless sound has started (≥ 6.4e-4 present for the 1 s takeover dwell) — it then continues down to **3.2e-4** (≈ −62 dBFS; review fixes E, R2): fresh but not a source. |
| `led_config` | Every field optional; a present field replaces the current value, absent keeps it. `mode` ∈ `off`, `ambient`, `spectrum`, `ambient+pulse`; `brightness` 0..=100; `rate_hz` 1..=20; `disabled_devices` (≤128 ids) **replaces the whole set** (`[]` enables all); `blackout` (bool, *additive*): while `true` and the mode is not `off`, every enabled device is taken at once (no source, no dwell) and eased to black, then held there at keepalive rate with no frame reads — status `active` + reason `display_off`; `false` resumes the mode (still driving if its source is live, otherwise the devices are released). In mode `off` a blackout takes nothing. `white_devices` (≤32 ids, *additive*) **replaces the whole set** of devices held white (`[]` ends every hold; §White hold). `white_temperature` (2200..=6500 K, *additive*) is the colour of that white. `full_brightness_devices` (≤32 ids, *additive*) **replaces the whole set** of devices driven at full brightness (§Full brightness); the daemon never sends it and `white_devices` both non-empty, which keeps the line under the cap. Unknown fields or out-of-range values reject the whole line (nothing applied). |
| `led_frame` | The active renderer's frame file; `null` = no renderer live. Absolute UTF-8 path ≤4096 bytes, no NUL, no `.`/`..` components. Existence is not required (checked per tick). |
| `led_canvas` | *Canvas C1.* The canvas file to (re)load (§Canvas file) — a path, because a canvas does not fit the 4096-byte line; `null` = no canvas (every zone samples the whole frame). Same path rules as `led_frame` (`validate_canvas_path`). Sending the same path again means "reload": the daemon sends it after every atomic rewrite. *Worker (C2):* read once per line (§Canvas file), never per tick; a status line follows as soon as the rate limit allows. |
| `led_identify` | *Canvas C1.* Flash zone `zone` (< 64) of device `device` (a device id) white for `ms` (100..=5000) ms, everything else dim, then resume. `device`, `zone`, `ms` required. *Parts:* optional `first` (≤ 8191) and `count` (≤ 8192) pick an LED sub-range of the zone, same meaning as in §Canvas file (`count` 0 = to the end; both absent or 0 = the whole zone). `encode_identify(device, zone, range, ms)` writes them only for a sub-range (`PartRange::WHOLE` gives the line above unchanged). Semantics: §Identify (C2). |
| `led_status_request` | Emit a status line as soon as the rate limit allows (≤250 ms). |
| `led_reprobe` | While not connected: probe now and reset the backoff (e.g. the UI's "Retry"). No-op while connected. |
| `led_stop` | Restore devices and exit 0 (same path as SIGTERM). |

Daemon-side rules:

- Write with the renderer discipline: nonblocking, one pending line per
  stream, latest wins. Control lines are idempotent "set" messages, so a
  replaced pending `led_config` must be **merged** (or re-sent whole), never
  dropped; `ConfigPatch::merge` does that. Audio may simply be replaced.
- Lines of other known renderer types (`pointer_position`, `media_state`,
  `render_pause`, ...) and future types with a numeric `version` are
  **ignored** and counted (`stdin_ignored`); they are not errors.
- Rejected lines (oversized, not JSON, invalid UTF-8, wrong `version`, bad
  values, missing `version`) are dropped and counted (`stdin_rejected`); the
  worker never exits on input. An oversized line is skipped up to its newline
  without being buffered (worker memory stays ≤ 4096 + 8192 bytes for
  input).
- Inside the worker everything is latest-wins too: config patches are
  merged, the frame path and audio are replaced, so no queue can build.
- **stdin EOF stops the worker** (restore, exit 0). Closing the pipe is
  therefore a valid way to stop it.

## stdout: status lines (worker → daemon)

Only `led_status` lines are written to stdout (diagnostics go to stderr).
Each line is one JSON object ≤ **32 KiB** including the newline
(`MAX_STATUS_LINE_BYTES`); decode with `kwe_led_protocol::decode_status`.

Emission policy (rate-limited and bounded):

- immediately at start, before the first probe (`state: "connecting"`), so
  the daemon knows within milliseconds that the worker runs; then whenever a
  *material* field changes
  (anything but `seq`, `counters`, `server.next_probe_ms`, `frame.sequence`),
  on `led_status_request`, and at least every **5 s** (heartbeat with fresh
  counters);
- never more than one line per **250 ms** (≤ 4 lines/s);
- written by a dedicated thread through a one-slot latest-wins buffer: if the
  daemon does not read, unread lines are replaced, the worker never blocks
  and never queues;
- a final line with `state: "stopped"` before exit (flush bounded to 300 ms).

Reader guidance for L3 (same shape as the supervisor's ack reader): read
nonblocking, keep at most 32 KiB of an unterminated line (discard beyond),
keep only the **latest** complete line and answer `led.status` from it; a
heartbeat older than ~15 s while the process lives means it is wedged.

```json
{"version":1,"type":"led_status","seq":12,"state":"active","reason":null,
 "mode":"ambient","brightness":100,"rate_hz":10,
 "server":{"port":6742,"reachable":true,"protocol":5,"server_protocol":5,"next_probe_ms":null},
 "frame":{"state":"ok","sequence":4711,"width":1920,"height":1080},
 "audio":{"fresh":true,"bands":64},
 "device_count":2,
 "devices":[{"id":"9d0c2b7e5a1f3c44","name":"Keyboard","vendor":"...","serial":"...","location":"...",
             "type":5,"leds":104,"enabled":true,"controlled":true,
             "zones":[{"name":"Keys","type":"matrix","leds":104,"leds_min":104,"leds_max":104,"segments":0,
                       "matrix":[6,22]}],"zones_truncated":false}],
 "devices_truncated":false,
 "canvas":{"loaded":true,"placements":3,"stale":0,"error":null},
 "counters":{"ticks":130,"updates_sent":256,"update_errors":0,"frames_read":130,"connects":1,
             "disconnects":0,"stdin_lines":3,"stdin_rejected":0,"stdin_ignored":0,"audio_frames":394}}
```

| Field | Meaning |
|---|---|
| `seq` | +1 per emitted line; a gap means the reader missed lines the worker replaced while unread (harmless: every line is a full snapshot) |
| `state` | see below |
| `reason` | `null`, or for `degraded`: `timeout`, `disconnected`, `io_error`, `protocol_error`, `unsupported_version`, `device_error`, `error`; for `active`: `waiting_for_source` (connected, nothing driven), `display_off` (blackout: devices held at black); on the final `stopped` line: `signal`, `led_stop`, `stdin_eof`, `duration` |
| `driven_count` | devices this worker is sending colours to now; 0 while waiting for a source, in mode `off`, and while not connected. *Additive (review fixes A)*: decodes as 0 from an older worker |
| `mode`, `brightness`, `rate_hz` | the settings in effect |
| `server.reachable` | connected right now |
| `server.protocol` / `server_protocol` | negotiated version / the server's own highest (while connected) |
| `server.next_probe_ms` | while not connected: time to the next probe |
| `frame.state` | `none` (no path), `ok`, `absent` (no file), `invalid` (bad header, truncated, symlink, not a regular file), `busy` (writer mid-publish on every attempt, or nothing published yet) |
| `frame.sequence/width/height` | of the last accepted snapshot |
| `audio.fresh`, `audio.bands` | an `audio_bands` line arrived within 500 ms; its band count |
| `audio.silent` | fresh frames arrive but carry no sound for the last 500 ms (the §Audio levels rule: sound starts at window level 6.4e-4 ≈ −56 dBFS and, once present for the 1 s dwell, continues down to 3.2e-4 ≈ −62 dBFS — review fixes E; review fixes D — was "every `sqrt(band)` < 0.05", which called −20 dBFS music silent). With `waiting_for_source` in `spectrum`: `fresh:true, silent:true` = nothing is playing; `fresh:false` = no audio frames at all. *Additive (review fixes C1)*: decodes as `false` from an older worker |
| `device_count` | controllers the server reported |
| `devices[]` | ≤32 listed; `devices_truncated` when more exist or the line had to shrink. `id` is the key for `disabled_devices`; display strings are cut to 80 chars; ≤16 zones per device (`zones_truncated`). Zone `type` ∈ `single`, `linear`, `matrix`, `unknown`; `matrix` = `[height, width]` |
| `devices[].zones[]` | `name` (cut to 80 chars — the value a canvas `zone_name` is compared with), `type`, `leds` (current count), `leds_min` / `leds_max` (OpenRGB resize range; equal = fixed size), `segments` (segment count, protocol 4+, else 0), `matrix`. Zone index = position in the list. *Additive (canvas C1)*: `leds_min`, `leds_max`, `segments` decode as 0 from an older worker |
| `canvas` | *Canvas C1.* `{loaded, placements, stale, error}`: a canvas file is in use; its placement count; placements whose `device`/`zone`/`zone_name` match no live zone (ignored, the zone samples the whole frame); last load failure (≤80 chars, previous canvas kept) or `null`. *Additive*: decodes as `{"loaded":false,"placements":0,"stale":0,"error":null}` from an older worker. *Worker (C2):* `stale` is evaluated against the live inventory and is 0 while not connected |
| `enabled` | not in `disabled_devices` |
| `controlled` | the worker switched it to its per-LED mode (and will restore it) |
| `white` | white hold: the device is in `white_devices` and white was sent to it. *Additive*: absent when `false`, decodes as `false` from an older worker |
| `restore` | final line only: `{attempted, restored, failed, timed_out}` |

Size cap: if a line does not fit, zone lists are dropped first, **one
device at a time from the end of the list** (`zones_truncated: true`, the
first devices keep theirs), then devices from the end
(`devices_truncated`). With 80-char strings everywhere and 32 devices × 16
zones about 5 devices keep their zones; with realistic names (≈20 chars)
the first ≈13 devices keep all 16. Typical setups fit whole.

### States

| State | Meaning | UI hint (L4) |
|---|---|---|
| `connecting` | first line only, before the first probe finished | spinner |
| `server_absent` | connection refused on loopback — **normal and quiet** | "OpenRGB SDK server is not running — enable it in OpenRGB (SDK Server tab) or run `openrgb --server`" |
| `active` | connected + enumerated; enabled devices are driven (zero devices is still `active`, `device_count: 0`) | device list |
| `active` + reason `waiting_for_source` | connected, but nothing is driven: the mode has no source (no valid frame for `ambient`/`ambient+pulse`; for `spectrum` no fresh audio, or ≥ 3 s of silence — see `audio.silent`), or a source is present but still inside the takeover dwell / minimum retake interval (Sink). Devices keep their own lighting; anything taken earlier was released | "waiting for a wallpaper / for audio" |
| `off` | connected, mode `off`: every device restored, no LED packets | "Paused" |
| `degraded` | connection dropped or refused for another reason (`reason`); re-probing | reason text + Retry (`led_reprobe`) |
| `stopped` | final line only | — |

`state` reflects the connection; `off` replaces `active` only while
connected. With mode `off` and no server the state is `server_absent`
(`mode` says `off`). Probing continues in mode `off` so the device
inventory stays available to the UI.

### Device ids

`device_id(name, vendor, serial, location)` = FNV-1a 64 over the four
strings joined by NUL, as 16 lowercase hex digits (pinned by a unit test),
**with `location` hashed as empty when the device reports a non-empty
serial** (review fixes A). Persist these in settings (`led.disabled_devices`).

- Stable across processes, restarts, and controller re-ordering (OpenRGB
  indexes are not stable).
- With a serial: also stable across replug/reboot.
- Without a serial the id includes `location`, **minus the number of a
  `/dev/hidrawN` node** (`HID: /dev/hidraw21` hashes as `HID:
  /dev/hidraw`): the kernel numbers those nodes in plug order, so the
  number changes on replug/reboot. Other locations are hashed as reported
  and can still move the id.
- Ids stored before the hidraw number was dropped (full location) are
  recognised by `is_legacy_device_id`; once the worker reports the device,
  the daemon rewrites them in `led-canvas-v1.json` and
  `led.disabled_devices` (`event=led.ids_migrated`). A legacy canvas id is
  left alone when the canvas already has placements under the current id.
- Units with the same name, vendor and serial (or, serial-less, the same
  hidraw-less location) share one id: disabling one disables all of them. Internally
  the worker still drives, remembers and restores each controller
  separately (full key + occurrence in list order).
- Changed from the L2 derivation for devices with a serial; nothing had
  shipped, but a stored id for such a device no longer matches.

## Canvas file

*Canvas C1 (contract; daemon persistence C1b, worker mapping C2).* Places
OpenRGB zones on the sampled wallpaper frame. Written by the daemon
(atomically), read by the worker from the path in `led_canvas`. Types and
codec: `kwe_led_protocol::canvas` (`Canvas`, `Placement`, `Layout`,
`decode_canvas_file`, `encode_canvas_file`, `CanvasError`).

```json
{"version":1,"placements":[
 {"device":"0123456789abcdef","zone":0,"zone_name":"Channel A1",
  "x":0.0,"y":0.0,"w":1.0,"h":0.1,"rotation":0,"reverse":false,"layout":"auto"},
 {"device":"0123456789abcdef","zone":1,"zone_name":"Channel B7",
  "label":"Back Edge MB","count":14,"x":0.0,"y":0.4,"w":0.05,"h":0.3,
  "rotation":90,"reverse":false,"layout":"line"},
 {"device":"0123456789abcdef","zone":1,"zone_name":"Channel B7",
  "label":"Top Edge MB","first":14,"x":0.1,"y":0.0,"w":0.6,"h":0.05}]}
```

*Parts* (KWE-side sub-ranges of a zone): one hub channel (OpenRGB zone)
often feeds several chained strips, so a placement may cover only LEDs
`first .. first+count` of its zone and carry a display `label`. A
placement without these fields is the whole zone, exactly as before.

- One JSON object (UTF-8) ≤ **64 KiB** (`MAX_CANVAS_FILE_BYTES`), on
  decode and encode; unknown fields are rejected (object and placements).
  The encoder writes compact JSON plus a newline, in struct field order,
  and **omits `label`, `first` and `count` while they hold their defaults**
  (`""`, 0, 0), so a canvas of whole-zone placements is byte-identical to
  one written before parts existed. (The serde shape of `Placement` — what
  `led.canvas.get`/`set` answer — always carries all three.) A full canvas
  of 256 whole-zone placements with 80-char ASCII names fits (≈ 60 KiB);
  256 parts with 80-char names, 80-char labels and 4-digit ranges do not
  (≈ 89 KiB; ≈ 69 KiB even with empty labels, so a shorter label cap would
  not help) and are refused (`TooLarge`), as are very long non-ASCII names;
  128 such parts fit (≈ 44 KiB).
- `version` = 1 (`CANVAS_VERSION`). `placements` may be absent or empty:
  no placement = every zone samples the whole frame (behaviour without a
  canvas).
- Coordinates are normalised to the frame: `0..=1` on both axes, origin
  top-left. A zone with no (or a stale) placement samples the whole frame.

| Field | Rule |
|---|---|
| `device` | a device id (16 lowercase hex, §Device ids) |
| `zone` | zone index < 64 (`MAX_ZONE_INDEX`) |
| `zone_name` | ≤ 80 chars; staleness check: must equal the live zone's `name` as cut in `led_status`, otherwise the placement is stale (counted in `canvas.stale`, ignored). Empty = wildcard: matches the zone by `device` + `zone` alone, never stale on its name (the manager sends `""` when it does not know the name) |
| `x`, `y`, `w`, `h` | finite; `x`, `y` in `0..=1`; `w`, `h` ≥ 0.01 (`MIN_PLACEMENT_SIZE`); `x+w ≤ 1`, `y+h ≤ 1`. Values up to 0.001 (`PLACEMENT_EPSILON`) outside are accepted and clamped in by shifting the rect (its size is kept) |
| `rotation` | degrees clockwise, `0`, `90`, `180` or `270`; default 0 |
| `reverse` | reverse the LED order; default `false` |
| `layout` | `auto` (the zone type's shape), `line` (along the long axis after rotation), `ring` (ellipse inscribed in the rect, fans); default `auto` |
| `label` | *parts:* display only, ≤ 80 chars (Unicode scalar values, `MAX_LABEL_CHARS`); default `""` |
| `first` | *parts:* zero-based index of the part's first LED within the zone, ≤ 8191 (`MAX_PART_FIRST`); default 0 |
| `count` | *parts:* LEDs in the part, ≤ 8192 (`MAX_PART_COUNT`); **0 = from `first` to the end of the zone**; default 0. `first: 0, count: 0` = the whole zone |

- ≤ 256 placements (`MAX_PLACEMENTS`), parts included. Several placements
  per `(device, zone)` are allowed; within one `(device, zone)` the LED
  ranges `[first, first+count)` must not overlap (`count: 0` extends to
  infinity, so a whole-zone placement excludes any other part of that
  zone) and `(device, zone, first)` is unique. Errors (`CanvasError`):
  `placement <i>: duplicate device/zone/first`, `placement <i>: LED range
  overlaps placement <j> on the same device/zone` (`<j>` < `<i>`, the
  earlier one), `placement <i>: label longer than 80 chars`, `placement
  <i>: first must be at most 8191`, `placement <i>: count must be at most
  8192`.
- *Zone names* (optional, display only): `zone_names` is a list of the
  user's names for zones (an OpenRGB "channel"), independent of placements
  — a zone may be named whether it is placed, split or neither:

  ```json
  "zone_names":[{"device":"0123456789abcdef","zone":1,"zone_name":"Channel B7","name":"Motherboard edge"}]
  ```

  | Field | Rule |
  |---|---|
  | `device` | a device id (16 lowercase hex) |
  | `zone` | zone index < 64 |
  | `zone_name` | ≤ 80 chars; the zone's OpenRGB name when it was named, same staleness rule as a placement's (`""` = wildcard). A stale entry is kept unchanged; the manager then shows the OpenRGB name until the user renames the zone again |
  | `name` | the user's name, 1..=80 chars (Unicode scalar values, `MAX_ZONE_NAME_CHARS`) |

  Unique per `(device, zone)`, ≤ 256 entries (`MAX_ZONE_NAMES`), unknown
  fields rejected; errors `zone name <i>: …`, `zone name <i>: duplicate
  device/zone`, `more than 256 zone names`. Absent = empty; **the encoder
  omits `zone_names` while it is empty**, so a canvas without names is
  byte-identical to one written before names existed (release 18 files
  load and re-encode unchanged). Names count against the 64 KiB cap like
  everything else (256 names with 80-char ASCII names fit alone, ≈ 56 KiB;
  beside a full canvas they do not and the canvas is refused,
  `TooLarge`). The worker decodes and ignores them: they change no mapping
  and no `canvas.stale` count, and a canvas holding only names is
  "empty" (`led_canvas null`).
- Any violation rejects the whole file (`Canvas::validate`, error names the
  placement index). The worker then keeps its previous canvas and reports
  the error in `canvas.error` (C2).
- Worker read (C2, `src/canvas.rs`): one `open(O_RDONLY|O_NOFOLLOW|
  O_NONBLOCK|O_CLOEXEC)` per `led_canvas` line, regular files only, at most
  64 KiB + 1 bytes read, closed at once; no directory restriction beyond
  the path rules (same as `led_frame`). Failures (`canvas file: not
  found` / `symlink` / `not a regular file` / `open failed` / `read
  failed`, size, or the decoder's `CanvasError` text) keep the previous
  canvas (or none) and set `canvas.error`; a successful load clears it;
  `null` clears canvas and error.
- Resolution (C2): a placement applies to **every** listed controller whose
  settings id is `device` (identical units share an id), at zone index
  `zone`, when the name matches (above). Placements that apply to no zone
  are `stale`; such zones — and every unplaced zone — keep the whole-frame
  mapping. *Parts:* the range is resolved against the live zone (`leds` =
  L, `PartRange::resolve`): `first ≥ L` → that part is stale (counted,
  ignored; exception: `first` 0 always resolves, to nothing on an empty
  zone, as a whole-zone placement did); `first + count > L` → clamped to
  the end (not stale); `count` 0 → `L − first`. The `zone_name` rule is
  unchanged. Re-resolved on connect, on every re-enumeration and on every
  `led_canvas`, not per tick. A disabled device's placements are not
  stale (the device is listed); they just are not driven.

## `--probe`

One line ≤ 64 KiB, read-only (connect, negotiate, enumerate; no device
packets):

```json
{"version":1,"type":"led_probe","port":6742,"client_protocol":{"min":1,"max":5},
 "status":"ok","reachable":true,"server_protocol":5,"negotiated_protocol":5,
 "device_count":2,"devices":[ ...same objects as status devices[]... ]}
```

Bounded for `kwe diagnose` (which kills it at 5 s): connect 250 ms, version
exchange `--timeout-ms` (1 s), enumeration ≤ 2 s → ≈ 3.3 s worst case.

`status` ∈ `ok` (exit 0), `server_absent` (exit 3, `reachable:false`),
`error` (exit 1, with `reason` and `error` text). Same top-level fields as
the `kwe-openrgb` `probe` example, except the inventory is `devices` in the
status-line shape (with `id`) instead of the example's `controllers`, so a
daemon parses one device shape.

## Behaviour

### Connection (OpenRGB is optional)

- Probe at start, then on failure with a doubling backoff from
  `--backoff-min-ms` (1 s) capped at `--backoff-max-ms` (60 s). Refused
  connections are `server_absent`; logged only on the state *transition*,
  never per probe.
- Per-operation bounds: connect 250 ms, one request/reply 500 ms, whole
  enumeration 1.5 s. Any error on connect/enumerate, and any
  connection-losing error mid-run (timeout, reset, protocol error), drops the
  connection → `degraded` with a truthful `reason` → first re-probe after
  `backoff-min`, then the doubling backoff; once probes are refused it
  settles into quiet `server_absent`.
- While not connected the worker does no LED work and **reads no frame
  file**; its main loop sleeps until the next probe, the 5 s status
  heartbeat, or a control line / termination signal (which wake it at once).
  Measured (release build, all threads, 10 s): 6 voluntary context switches
  disconnected, 14 in mode `off`, 44 connected and waiting for a source —
  was 201 in each case (50 ms polling).
- A tick that connects does not drive: driving starts on the next tick.
- The server's device-list-changed notification triggers a re-enumeration;
  per-device errors (`device_error`) are counted and logged (rate-limited)
  without dropping the connection.

### Sink

- **Nothing is taken over without a source** (review fixes A). The mode
  must have something real to show: a valid frame snapshot for `ambient` /
  `ambient+pulse`; for `spectrum`, fresh audio **with sound** — silent
  frames are not a source (review fixes C1: capture runs whenever an audio
  mode is selected and — since C2 — the worker is connected and not paused,
  so frames arrive in silence too, and spectrum used to
  paint every device black for as long as nothing played). Until then the
  state is `active` + `waiting_for_source`, `driven_count: 0`, and no
  device packet is sent. `ambient+pulse` with a frame but stale audio, or
  without sound, drives steady ambient (eased in, see §Modes and mapping).
- When the source goes away the last colours are held, then every device is
  **released**: its remembered mode restored exactly as for mode `off`
  (never driven to black). Hold: 2 s after the last valid frame (ambient
  modes); for `spectrum`, 2.5 s after the last audio frame, or **3 s of
  silence** while frames keep arriving (a gap between songs or sentences is
  shorter: it does not release, the spectrum just shows the quiet).
- **Hysteresis** (review fixes C1, R4). Takeover needs the source present
  **continuously for 1 s** (dwell: a frame read within the last 0.5 s, or
  a frame with sound within the last 0.5 s), and **not sooner than 5 s
  after the last release**. While a source is present but either wait is
  running, nothing is sent and devices are left exactly as they are. Mode
  `off` and a vanished source still release at once/after the hold. A
  `led_config` that changes the mode between two non-`off` modes, or
  enables a device, skips the 5 s once (the dwell still applies); `off` →
  a mode does **not** (the daemon's pause path is exactly that, and must
  stay bounded). Effect: a flapping source or a fullscreen app toggling
  the pause costs at most one take/release cycle per ≈ 5 s + hold (the
  review's 0.6 s-on/3 s-off reproducer: 3 cycles in 20 s instead of 6;
  pause toggled every 3 s: 4 instead of 7). Resuming after a long pause is
  prompt: 1 s.
- All controllers by default; `disabled_devices` excludes by `id`. A device
  is taken into its per-LED mode (`SetCustomMode`) on first use; its previous
  mode is remembered first — a device whose current mode cannot be
  remembered (no valid active mode, or 128 already remembered) is not taken
  at all.
- One `UpdateLEDs` (whole device) per enabled device per tick at most.
  Unchanged colours are not re-sent, except a keepalive every 2 s.
- One tick starts device operations (take-over, restore) for at most 0.5 s
  and stops between devices on a stop request; the rest continue next tick
  (round-robin, no device starves).
- Disabling a controlled device at runtime restores its previous mode at the
  next tick; it then receives no packets at all.
- Mode `off` restores every device at the next tick; the worker stays alive
  (and connected).
- A restore that fails for any reason other than "that mode no longer
  exists" **keeps** the remembered mode (retried next tick, carried across a
  dropped connection, persisted); a device-list change during a restore is
  answered with one re-enumeration and one retry. Gone mode: reported
  (`event=led.update_error ... op=restore`) and forgotten.
- **A device missing from OpenRGB's list** (rescan, USB replug, OpenRGB
  still detecting after its restart) is **kept** (review fixes C1, N3;
  it used to be forgotten and stayed frozen on the wallpaper colour):
  logged once, persisted in the saved-modes file, carried to a successor.
  When it is listed again, still in the recorded per-LED mode, it is
  restored at the next tick unless the worker is driving it (then it is
  switched again, its original still remembered); listed in another mode,
  it is forgotten (the user or the hardware changed it). A device that is
  no longer listed is no longer `controlled` and not counted in
  `driven_count`. Bounded by the 128-entry cap and, across processes, by
  the file's boot/freshness rule.
- Remembered modes **survive a dropped connection**: when the server returns
  with devices still in the worker's per-LED mode, the originals are restored,
  not the per-LED mode (`Client::adopt_saved_modes`). An adopted entry whose
  device is present but no longer in the per-LED mode the worker switched it
  to (recorded at take-over) is forgotten (logged): the user changed the
  lighting since, and restoring would overwrite that.
- A device whose current mode is already OpenRGB's per-LED `Direct` (no
  remembered entry) is remembered as `Direct` **plus its current colours**;
  restore re-selects Direct and re-sends those colours. There is no better
  "previous" to know: Direct has no stored lighting of its own, it shows
  whatever was last sent (e.g. an OpenRGB profile). The name is the
  protocol-level signal: `SetCustomMode` itself selects the mode by that
  name; mode flag bit meanings are not in the published protocol text.
- **All-black Direct is not re-sent** (review fixes C1, R6). A freshly
  started OpenRGB with no profile loaded commonly reports `Direct` with an
  all-zero colour buffer while the hardware still shows its firmware
  effect. Such a device is still taken over, but its colours are not
  remembered and the restore only re-selects `Direct`. **What the user
  sees:** while driven, the wallpaper colours; after release (or stop), the
  **last wallpaper colours, frozen** — not black, and not the firmware
  effect either: the SDK protocol offers no way to hand a device back to
  firmware control. A faithful restore needs lighting OpenRGB knows about:
  a non-Direct mode, or a loaded OpenRGB profile (whose Direct colours are
  remembered). A deliberate all-black Direct lighting is indistinguishable
  and is likewise left on the last wallpaper colours.

### Remembered modes file (`--saved-modes`)

- Written **before** the first `SetCustomMode` for a device (the device is
  skipped that tick if the write fails), rewritten whenever the remembered
  set changes (take-over records the observed per-LED mode; restores remove
  entries), and **removed** once every remembered mode is restored. So the
  file is always a superset of the devices left in the per-LED mode.
- Adopted on start (before the first connection) like modes carried across
  a dropped connection — **only when trusted** (review fixes C1, N2):
  the file's `boot_id` equals the current kernel boot id
  (`/proc/sys/kernel/random/boot_id`) **and** its mtime is within **60 s**
  of now. The mtime is the writer's liveness: a worker refreshes it every
  **5 s** while the file exists (`futimens`, content untouched — no
  per-tick writes). An untrusted file (`earlier_boot`, `unknown_boot` — a
  file of an older worker without `boot_id` —, or `stale`) is forgotten
  whole with one line (`event=led.saved_modes detail=forgotten
  reason=<why> entries=N`) and removed; its devices are left alone.
  Matched by `DeviceKey {name, vendor, serial, location}` + occurrence.
  Then, as before, an entry whose device is listed in another mode than
  the recorded per-LED one is forgotten (the user changed it); entries
  whose mode no longer exists are dropped after a restore reports it;
  entries for devices not listed are kept (above).
- Why 60 s: the daemon respawns a crashed worker after 1 s; systemd
  restarts a killed daemon after 2 s (`RestartSec`) + start-up; a wedged
  worker (no status for 30 s, so possibly no touch either) is SIGTERMed,
  SIGKILLed after the 4 s grace and respawned 1 s later (≈ 35 s since its
  last touch); plus the 5 s touch interval. A logout/login or reboot is
  normally longer, and a reboot also changes the boot id.
- Atomic: `.<name>.tmp` in the same directory (`O_NOFOLLOW`, 0600), fsync,
  `rename`. ≤ 8 MiB: if larger, Direct colours are dropped first (the mode
  is still restored), then entries.
- Versioned JSON: `{"version":1,"type":"kwe_led_saved_modes",
  "boot_id":"<uuid>"|null,"entries":[{"name","vendor","serial","location",
  "occurrence","index","mode":{...every OpenRGB mode field...,
  "colors":"rrggbb..."},"colors":"rrggbb...","control":{"index","name"}|null}]}`.
  `boot_id` is additive (C1); older workers ignore it, and their files
  (without it) are not trusted.
- Written only when the remembered set changed (review fixes C1, R5: it
  was re-encoded every tick). Encoding is one linear pass: the worst case
  (128 hostile entries at every cap) takes 12 ms in a release build
  (470 ms debug), was ≈ 1.2 s release.
- Missing = nothing to restore. Corrupt, oversized, foreign version/type,
  symlink, or not a regular file: ignored with **one** log line
  (`event=led.saved_modes detail=ignored reason=...`) and removed (the next
  write replaces it) — never a crash, never an exit.
- Without the flag (standalone/dev) remembered modes live in memory only
  and a SIGKILLed worker leaves its devices in the per-LED mode.
- **Restore-only pass** (`--restore-saved --saved-modes PATH`, review
  fixes D, R-a): the daemon runs it when a worker ended uncleanly and no
  successor will adopt the file (restart budget exhausted, LED sync
  disabled, or daemon shutdown before the respawn). Same trust rules as
  adoption (same boot, writer alive within 60 s; untrusted = forgotten and
  removed, devices left alone). It connects once (connect 250 ms, version
  exchange ≤ 0.5 s, enumeration bounded by what is left of its budget),
  forgets entries the user evidently replaced, restores every listed
  remembered device, and rewrites the file to hold what is left (removed
  when empty; untouched when nothing changed). It starts operations only
  within **2 s** of its start (`RESTORE_SAVED_BUDGET`), so it ends within
  ≈ 2.5 s; the daemon SIGKILLs it at 3 s. It never sends `SetCustomMode`
  or `UpdateLEDs`, never touches the file's mtime as a liveness mark, and
  is a quiet exit 0 with no file (no connection at all) or with OpenRGB
  unreachable (file left untouched, one `event=led.restore_saved
  detail=unreachable reason=server_absent kept=N` line). Its only other
  stderr lines are `event=led.restore_saved detail=done restored=N
  forgotten=N kept=N`, `detail=forgotten reason=<why>`, or
  `detail=ignored reason=<why>`. No stdout.
- Known limits (what the user sees):
  - **Inside the 60 s window** a user's brand-new Direct lighting (an
    OpenRGB profile or Effects-plugin effect applied right after the worker
    died) cannot be told from our leftovers: the successor restores the
    mode the device had before the takeover, replacing that new lighting.
    The user re-applies it (or their profile) once.
  - **Outside the window, or after a reboot**, leftovers are forgotten: a
    device the dead worker left in Direct keeps showing the **last
    wallpaper colours, frozen**, (since review fixes D the daemon's
    restore-only pass closes the crash-loop / disable / shutdown cases
    inside the window; this remains for a daemon that itself died, e.g.
    SIGKILL or OOM, and was not restarted within 60 s), until the user picks lighting in OpenRGB
    (or a profile loads). If LED sync then takes that device over, it
    remembers those frozen colours as the "previous" lighting.
  - A device missing from the list at stop (`enabled:false`, daemon stop)
    stays remembered in the file; it is restored only if a worker runs
    within 60 s when it comes back — otherwise, as above, it stays frozen
    on the wallpaper colour until the user changes it.
  - After an unclean death without the file (or with a file the user
    deleted) the next worker remembers what it finds.
  - Remembered modes carried across a dropped OpenRGB connection *inside
    one worker* are not aged: when OpenRGB returns with a device in the
    recorded per-LED mode, the original is restored even if a Direct
    profile was loaded by OpenRGB's restart.

### Stop and restore

On SIGTERM, SIGINT, `led_stop`, or stdin EOF the main loop is woken at once
(signals are taken by a dedicated `sigwait` thread, so the loop can sleep
until its next deadline). A tick in progress checks the stop request between
connect and enumerate, between devices, and before restoring, so at most
**one** bounded OpenRGB operation is still in flight (≤ 1.5 s: one
enumeration; a request/reply is ≤ 0.5 s). Then every remembered mode is
restored on a helper thread bounded to **1.5 s** (with no live connection
but remembered modes it makes one bounded reconnect attempt first; the
saved-modes file then holds exactly what is still unrestored), the final
`stopped` line is written (flush ≤ 300 ms), and it exits 0.

A tick interrupted by the stop does not persist the saved-modes file (the
restore path writes it; it is already a superset of the devices in the
per-LED mode, since it is written before each switch), so no encode of the
remembered set runs outside the 1.5 s restore deadline; with nothing to
restore the stop only removes a leftover file (one unlink).

**Documented worst case: 3.35 s** (1.5 + 1.5 + 0.3 s + scheduling slack);
L3's 4 s SIGTERM grace covers it. Measured: 70 ms with a server stalling
its replies, 452 ms with a slow server taking over 24 devices at 400 ms
each (was 9.66 s before review fixes A), < 0.5 s idle with no server
(integration tests; bound asserted 3.35 s / 0.5 s).

### Ambient source

- Read only while connected and the mode is `ambient` or `ambient+pulse`,
  once per tick (never faster than `rate_hz`; 4 Hz while waiting for a
  source).
- **Open per tick, no mapping.** Each tick: `open(O_RDONLY|O_NOFOLLOW|
  O_CLOEXEC|O_NONBLOCK)`, `fstat` (regular file, ≥64 B, ≤512 MiB, size must
  equal the header's), seqlock read with `pread`, `close`. Rationale: a held
  descriptor would pin a replaced/quarantined renderer's file (up to
  512 MiB of tmpfs) after the daemon unlinks it and keep sampling a dead
  frame; a mapping would expose the worker to SIGBUS when a renderer
  truncates its file. Measured cost of the whole worker with a 1920×1080
  frame published at 30 fps: **≈0.1 % of one core at 10 Hz** (10 ms CPU in
  10 s), ≈0.3 % at 20 Hz in `ambient+pulse`, RSS ≈4.3 MB (release build,
  `--synthetic-audio` on; see the L2 handoff). An integration test asserts
  no descriptor on the frame directory is held between ticks.
- Seqlock: read the 64-byte header (validated like `kwe-frame-protocol`);
  odd generation → retry; sample; re-read the 8-byte generation; accept only
  equal even values; at most 4 attempts per tick, else `busy`. Generation 0
  (nothing published) is `busy`. An unchanged generation on the same inode
  skips the pixel reads.
- Sampling: a ≤ 64×36 grid (≤ 2304 cells). Each cell is the mean of its box
  of the frame: every pixel of its columns, on up to 4 rows spread over its
  rows, one `pread` per row (≤ 144 row reads, ≤ 144 × width × 4 bytes, only
  when the generation moved). A single point sample per cell reads a wallpaper
  of thin bright lines on black as black. BGRA premultiplied → RGB as
  composited over black.
- Missing / invalid / cleared (`led_frame null`) source: the last colours
  are **held for 2 s**, then the devices are **released** (see Sink; the
  L2 fade to black is gone). A frame-path switch keeps the held grid, so a
  wallpaper switch does not blink. A replaced file (new inode) is picked up
  on the next tick.

### Modes and mapping (pure functions in `src/mapping.rs`, `src/color.rs`)

| Zone type | `ambient` | `spectrum` |
|---|---|---|
| single | chroma-weighted average of the frame (weight `1 + 4·chroma`) | bass pulse: value = bass energy, hue 270°→0° as energy rises |
| linear | LED *i* = chroma-weighted average of its share of the columns, left→right, full height | LEDs spread across the bands, hue blue (bass) → red (treble), value = band level |
| matrix | each cell = mean of its box of the grid; LEDs absent from the map take the frame colour | one bar per column, lit from the bottom, top cell partial |
| other/unknown, or matrix without a usable map | treated as linear | treated as linear |

- Audio bands: auto-gained (§Audio levels), then `sqrt(raw · bands / peak)`
  per band (perceptual lift), `0..=1`; bass energy = mean of the lowest
  eighth of those bands (≥ 2).
- `ambient+pulse`: ambient colour × `0.5 + 0.5·bass` while sound plays
  (review fixes D: was `0.2 + 0.8·bass`, which sat near-dark between
  beats): the colours stay between **50 % and 100 %** of plain ambient —
  measured with real-level fixtures: beats of −20 dBFS bass over a
  −40 dBFS bed swing red 173..233 of 255, steady −10 dBFS music sits at
  238..248. Without sound (a silent frame by the §Audio levels rule, or
  no fresh audio) the factor **eases to 1** (plain ambient) with the pulse
  release time constant, 0.25 s, at once — review fixes E (R4): a pause
  or a track end never dips the colours and never snaps back; each step
  into steady ambient is ≤ `0.5 × (1 − e^(−dt/0.25 s))` (≤ 0.091 per tick
  at 20 Hz; measured 0.009–0.011 after −10 dBFS music). Was: a pause
  pulled them to the 50 % floor, then after 3 s they jumped to 100 %
  with the 30 ms attack.
### Canvas mapping (C2, `plan_zone` / `ambient_placed` / `spectrum_placed`)

A placed zone samples only its rect (per-LED boxes precomputed per
inventory/canvas change, mapped to grid cells per tick: inside the grid,
never empty). Rotation is clockwise and gives the direction of the first
LED:

| Zone / layout | Placement |
|---|---|
| single type, or any zone of 1 LED (any layout) | chroma-weighted average of the whole rect |
| linear + `auto`, any zone + `line` | LED *i* = slice *i* of the rect along the direction: 0° first LED at the left (left→right), 90° at the top (top→bottom), 180° at the right, 270° at the bottom; `reverse` flips the LED order. A matrix zone with `line` ignores its map and uses LED index order |
| any zone + `ring` | LED *i* at `start + i/n·360°` on the ellipse inscribed in the rect, clockwise (`reverse`: counter-clockwise); start 0° = top, 90° right, 180° bottom, 270° left. Each samples a box of ¼ × the rect's width × height around its point, clamped to the canvas. A matrix zone with `ring` uses LED index order |
| matrix + `auto` | the matrix map laid over the rect, mirrored left↔right first when `reverse`, then turned clockwise by `rotation`; each cell = mean of its box; LEDs absent from the map take the rect's chroma-weighted average |

- *Parts* (`ZoneParts`, `ambient_parts` / `spectrum_parts`): each part
  applies its rect, rotation, `reverse` and layout to its own LEDs only,
  with *n* = the part's LED count — line slices, ring positions (the
  part's first LED at the top for rotation 0, clockwise; `reverse`
  counter-clockwise), spectrum by x — exactly as a whole zone above, over
  the sub-range. A part that is not the whole zone of a matrix zone uses
  LED index order (as `line`/`ring` on a matrix zone); single-type zones
  and 1-LED parts take the whole rect. LEDs of the zone no part covers
  keep the unplaced mapping computed for the **whole** zone (LED *i* of
  *n* samples its whole-frame slice / band): their output equals an
  unplaced zone's for those LEDs. A whole-zone part is the placed zone,
  byte-identical.
- `spectrum`, placed zones: one spectrum across the canvas. An LED shows
  the mean of the bands under its box's x-extent (x = 0 bass → 1 treble)
  with the hue of its x-centre (blue → red), so several devices form one
  spectrum; matrix cells draw bars lit from the bottom of the rect (canvas
  orientation, whatever the map rotation) upwards, top cell partial; LEDs
  absent from the map stay dark. Unplaced zones keep the per-zone spectrum
  above unchanged.
- `ambient+pulse`: the pulse applies on top of the canvas-mapped ambient.
- No canvas, an empty one, or a zone without a (valid) placement: output
  byte-identical to the mapping without a canvas.

### Identify (C2)

- `led_identify` is ignored (one log line) while not connected, in mode
  `off`, for a disabled device, or when no listed controller with that id
  has that zone index (the daemon refuses the first three before sending:
  `led.identify` reasons `not_connected`, `paused`/`off`,
  `device_disabled` in `SUPERVISOR_API_V1.md`); a new one replaces a running one; mode `off` ends
  it. Counted from receipt; the tick rate is `rate_hz` (and a tick lands at
  the end) while it runs.
- For `ms`: the zone's LEDs (on every unit with that id) — or, with
  `first`/`count`, only that LED range of the zone (resolved like a canvas
  part: clamped to the zone's end; a `first` past the end on every unit =
  ignored like an unknown zone) — are white at the current brightness; every other LED the worker sends to is shown at
  **10 %** of its normal colour. Smoothing keeps running underneath, so
  normal output resumes seamlessly.
- While driving: all enabled devices stay driven as usual (dimmed). A
  release the source would trigger meanwhile waits until the identify ends.
- Without a source (waiting, or the source went away during it): only the
  target device(s) are taken over — through the normal take-over path
  (remembered mode persisted first, restored on stop) — and the rest of the
  target device is dark. Takeover dwell and minimum retake do not apply.
  When it ends, the devices are released exactly as the waiting state does
  (even if a source is present but still inside the dwell/retake waits),
  which counts as a release for the minimum retake.
- While it runs, status `reason` is `null` and `driven_count` counts the
  devices being sent colours.

### White hold

`led_config.white_devices` / `--white-device`: devices used as room light
(e.g. WiZ bulbs) that the user wants back on plain white without stopping
LED sync for everything else. The daemon sends the effective set
(`led.white_devices` while `led.white` is on, else `[]`).

- Checked on every connected tick, **whatever the mode, the source, the
  pause and the blackout** (mode `off` included): each listed device that
  is not disabled and not yet done is switched to its per-LED mode
  (`SetCustomMode`), sent the white of `white_temperature` (6500 K, the
  default, is 255, 255, 255; warmer lowers green and blue, red stays 255;
  not scaled by `brightness`), and left there. Status `devices[].white` is
  then `true`.
- Sent **once** per hold, temperature and connection (again after a reconnect); no
  keepalive. A change made to the device elsewhere afterwards is not
  fought.
- The device is **outside the sink** while listed: never driven, never
  blacked out, not `controlled`, not counted in `driven_count`; an
  identify of it lights nothing.
- White becomes the device's **own lighting**: a mode remembered for it is
  forgotten (not restored — also dropped from the saved-modes file), so no
  release, mode `off`, stop or successor worker changes it.
- A device in `disabled_devices` is never touched, listed or not.
- Ending the hold (id removed) sends nothing: the device stays white until
  the sink takes it (the minimum retake interval is skipped once, the 1 s
  dwell applies). It is then remembered as `Direct` + white, so the next
  release gives white back, not the mode it had before the hold.
- Bounds: one request/reply (≤ 0.5 s) per device, at most 0.5 s of new
  operations per tick, stop checked between devices; a device whose send
  fails is tried again after 2 s (`event=led.update_error ... op=white`).

### Full brightness

`led_config.full_brightness_devices` / `--full-brightness-device`: devices
used as room light that should be bright but keep the wallpaper's colours.
They stay in the sink (source, takeover, release, blackout and identify
rules unchanged); only the last step differs, per LED, after smoothing:

- `ambient`, `ambient+pulse`: the colour is scaled until its brightest
  channel is 255 (hue and saturation kept). `brightness` and the pulse do
  not apply, so the device is steady. Below 4 % signal it fades to white:
  black has no hue to keep, and noise is not amplified.
- `spectrum`: the level is the content, so only the `brightness` cap is
  lifted.

### Audio levels (review fixes D, M1)

`kwe_core::audio::analyze_stereo` (renderer path, unchanged) divides each
band's Hann-windowed |sample| sum by the **whole** window length, so the
bands of one window add up to its mean weighted |x| ≈ **0.43 × RMS** for
noise-like music, whatever the band count or window length; one band is
that divided by the band count — about 100× below `0..1`. Measured through
`analyze_stereo` (2048 samples, 64 bands): window level 4.3e-4 at −60 dBFS,
1.4e-3 at −50, 4.3e-3 at −40, 4.3e-2 at −20, 0.43 at 0 dBFS; loudest raw
band of −20 dBFS noise ≈ 0.0009, of a full-scale sine ≈ 0.0075–0.01. (The
"bands" are time slices of the window, not frequencies: see the backlog's
open items.) The worker therefore:

- **Silence** = window level `Σ mean(l, r)` < **6.4e-4** (≈ −56 dBFS):
  digital silence, dither and noise-floor hiss (≤ −60 dBFS) are silent;
  quiet-but-audible music (≥ −50 dBFS) is sound. **Level hysteresis**
  (review fixes E, R2): once sound has started — frames ≥ 6.4e-4 present
  (one within 500 ms) continuously for the takeover dwell, 1 s, the test
  a `spectrum` takeover makes — following frames stay sound down to
  **3.2e-4** (≈ −62 dBFS: −62 dBFS noise 3.3–3.6e-4,
  tone 3.1–3.3e-4), until one falls below it or the frames stop for
  more than 500 ms; until then a frame below 6.4e-4 is silence. This one
  rule drives `audio.silent`, the `spectrum` source and its 3 s silence
  release, the auto-gain, and the pulse. Hiss that never stays at or
  above −56 dBFS for the dwell (−58 dBFS, or −56.5 dBFS blipping over
  it) never takes over; quiet tonal music swelling
  ±10 dB around −48 dBFS (troughs −58 dBFS, 4.8–5.3e-4) no longer
  releases in its troughs (was 9 take/release cycles in 3 min);
  digital silence and −65 dBFS hiss (≤ 2.6e-4) still release after
  3 s. Cost: hiss between ≈ −62 and −56 dBFS that follows sound keeps it
  going (spectrum stays taken over, shown dim; `ambient+pulse` does not
  go steady — computed ≈ 60 % for −60 dBFS hiss at the gain floor).
- **Automatic gain** for display: a running peak of `max(raw) × bands`
  with **instant attack**, **decay 10 dB/s**, and a **floor of 6.4e-3**
  (the loudest band of −37 dBFS noise). Display band = `sqrt(clamp(raw ×
  bands / peak, 0, 1))`, used by the spectrum zones and the bass pulse. A
  silent frame shows black and lets the peak decay. Consequences: the
  loudest recent band is full scale at any playback volume; a passage
  20 dB quieter than the one before is back at full scale within **2 s**
  (30 dB within 3 s; the regression test asserts ≥ 60 % within 3 s of a
  −10 → −30 dBFS drop); between beats (≤ 0.5 s) the reference falls
  ≤ 5 dB, so beats still read as beats; material just above the silence
  floor peaks at ≈ 37 % instead of being amplified to full brightness;
  −40 dBFS noise: loudest display band ≈ 93 % per frame (peak 99 %),
  brightest spectrum LED ≈ 85 % (216/255, below).
- Measured brightest channel in `spectrum` (brightness 100, stub devices,
  real `analyze_stereo` fixtures): −20 dBFS noise 232/255, −20 dBFS bass
  tone 207, −10 dBFS 232, −40 dBFS noise 216, −40 dBFS bass 207; no
  takeover/release cycle over a simulated minute at −40/−20/−10 dBFS.
  Before the fix: −20 and −40 dBFS never took over, −10 dBFS painted
  ≤ 13/255 and flapped around the threshold.

- Smoothing (exponential, per LED): ambient τ = 0.25 s; spectrum attack
  30 ms / release 200 ms; pulse attack 30 ms / release 250 ms.
- Brightness cap applied last (linear scale of the sRGB bytes).
- Ticks are scheduled from the actual tick start (`next = now + 1/rate`),
  so a late tick never causes a catch-up burst. Rate changes apply at once.

## Bounds summary

| Bound | Value |
|---|---|
| stdin line | 4096 B; oversized lines skipped to newline unbuffered |
| status line | 32 KiB; ≤ 4/s; heartbeat 5 s |
| devices listed / zones per device / text | 32 / 16 / 80 chars |
| disabled ids | 128 |
| canvas file | 64 KiB; ≤ 256 placements (parts included); zone index < 64; rect ≥ 0.01, epsilon 0.001; label ≤ 80 chars; `first` ≤ 8191, `count` ≤ 8192; ≤ 256 `zone_names`, name 1..=80 chars |
| identify | 100..=5000 ms; others dimmed to 10 % |
| rate | 1..=20 Hz; ≤ 1 UpdateLEDs per device per tick |
| frame grid | 64×36 samples, ≤ 36 row reads, 4 seqlock attempts |
| OpenRGB I/O | connect 250 ms, request 500 ms, enumerate 1.5 s; client caps in `OPENRGB_CLIENT.md` |
| probe backoff | 1 s doubling to 60 s |
| restore on stop | 1.5 s; final flush 0.3 s; SIGTERM → exit ≤ 3.35 s |
| device operations per tick | started within 0.5 s; stop checked between devices |
| idle ticks | none while disconnected (sleep to next probe); 4 Hz waiting for a source; 1 Hz in mode `off` |
| hysteresis | takeover dwell 1 s; ≥ 5 s from a release to the next takeover (one user mode switch / device enable skips it); spectrum silence release 3 s (sound starts at window level 6.4e-4 ≈ −56 dBFS, continues down to 3.2e-4 ≈ −62 dBFS) |
| audio gain | running peak: instant attack, 10 dB/s decay, floor 6.4e-3 (`max(raw) × bands`) |
| restore-only pass | operations started within 2 s, exits ≈ ≤ 2.5 s; daemon SIGKILLs at 3 s |
| saved-modes trust | same boot id + mtime within 60 s; liveness touch every 5 s while the file exists |
| remembered-modes file | ≤ 8 MiB, ≤ 128 entries |
| stderr | token bucket: burst 20 lines, then 1 per 6 s, `suppressed=N` appended; lines ≤ 512 chars; control characters escaped (server strings cannot forge lines) |

## stderr diagnostics

`event=led.<name> key=value ...`, rate-limited as above. Events:
`led.state` (state/reason transitions only), `led.frame` (frame-state
transitions), `led.update_error`, `led.stdin_rejected`, `led.restore` (only
when a restore failed or timed out), `led.saved_modes` (file ignored /
adopted / forgotten whole with `reason=earlier_boot|unknown_boot|stale` /
write failed / stale entry forgotten), `led.canvas` (`detail=loaded
placements=N` / `rejected kept=<bool> reason=...` / `cleared`),
`led.identify` (`detail=ignored`), `led.fatal`. A remembered device
missing from the list is logged once (`op=restore reason=device_error
kept=true`) until it is restored or listed again. Device names
are logged with `{:?}` quoting.

## Tests

`cargo test -p kwe-led-worker -p kwe-led-protocol` — unit tests for the
mapping/smoothing/brightness math, the seqlock sampler (stable, unchanged,
absent, replaced, truncated, hostile header, symlink, odd generation), the
bounded stdin reader, the latest-wins writer, the log limiter, and the wire
types; integration tests (`tests/worker.rs`) run the real binary against the
`kwe-openrgb` recording stub server on ephemeral ports with synthetic frame
files: ambient on single/linear/matrix zones, spectrum from audio lines,
rate bound (UpdateLEDs counted over a measured window), disabled device gets
no packets and runtime toggle, restore on SIGTERM / stdin EOF / `led_stop` /
mode off, server absent then appearing (one log line), server dying and
returning (original modes kept), protocol error and stalled server →
`degraded`, frame missing / replaced / truncated / switched / cleared,
garbage and oversized stdin, `--probe`, and a CPU regression guard.
Review fixes A added: no source never takes or blanks a device (all three
modes), source appearing/vanishing (driven → released), SIGKILL then the
next worker with the same `--saved-modes` restores the originals, file
adopted without a source / corrupt file ignored with one line, SIGTERM
during a slow take-over of 24 devices (bound 3.35 s), idle context switches
with no server (≤ 30 in 4 s), and a newline in a device name cannot forge a
log line; `src/saved.rs` unit tests (atomic 0600 round trip, every unusable
file kind, size bound).
Review fixes C1 added engine tests on a virtual clock (`src/engine_tests.rs`,
real default timings, stub I/O): silence releases spectrum instead of
painting black (gap < 3 s keeps driving; `audio.silent`), ambient+pulse is
steady in silence, flapping source and pause toggling bounded, a user mode
switch skips the retake interval once, a device missing at release / at
stop is restored when back (in process and by a successor), untrusted
leftovers (earlier boot, stale) leave new Direct lighting alone while fresh
ones are restored, the saved set is encoded only on change; `saved.rs`
tests for provenance judging, liveness touch, linear worst-case encode;
integration tests: stale / foreign-boot leftovers with the real binary,
`kill_absent`, flapping audio end to end. The integration helper scales the
hysteresis timings (dwell 150 ms, retake 400 ms, silence 600 ms) through
the hidden flags; the daemon tests and `scripts/smoke-led.sh` run the
defaults.
Review fixes E added engine tests: quiet tonal music swelling ±10 dB
around −48 dBFS is ≤ 1 takeover and 0 releases over 3 simulated minutes;
`ambient+pulse` through a 2 s pause and a track end never dips below its
level at the pause start (tolerance 0.02) nor steps more than 0.1 per
tick; −58 dBFS hiss never takes over. Daemon: the shutdown restore pass
budget is measured from `begin_shutdown`.
Canvas C1 added protocol tests (`kwe-led-protocol`): canvas file example
and defaults, empty canvas, round trip, every placement bound (device,
zone, name length in chars, non-finite, range, minimum size, overflow,
rotation), duplicates, 256-placement cap, epsilon clamp, file size cap and
unknown fields, a full ASCII canvas fits 64 KiB; `led_canvas` path rules
and `led_identify` bounds (decode and encode); status from an older worker
without `canvas` / zone `leds_min`/`leds_max`/`segments`; `canvas.error`
cut; 32 devices × 16 zones fits by dropping the fewest zone lists from the
end.
Canvas C2 added worker tests: mapping (`src/mapping.rs`) — rect-only
sampling, line in each rotation and reversed, ring positions per rotation
and direction, matrix rotation/mirror and holes, `line` on a matrix,
clamped never-empty boxes (tiny rects, edges, more LEDs than cells),
spectrum by canvas x and matrix bars, zone ranges; `src/canvas.rs` file
reads (missing, symlink, directory, oversized, bad version); engine tests
on the virtual clock — rect vs stale (renamed zone, unlisted device) vs
wildcard name and status counts, an empty or cleared canvas byte-identical
to none tick for tick, a bad file keeps the previous canvas with
`canvas.error`, identify while driving (white at brightness 50, others at
10 %, replaced, resumes, never released), identify without a source (only
the target taken, given back, the other device untouched; ignored for
unknown zone/device, disabled device, mode `off`, not connected), an
identify ending inside the retake wait still releases; integration tests
with the real binary — canvas load / invalid rewrite kept / reload with a
stale placement / `null`, and identify without a source end to end.
