# `kwe-openrgb` — OpenRGB SDK client contract (L0+L1)

Minimal synchronous client for the OpenRGB SDK network protocol, used by the
planned `kwe-led-worker` (L2). Plan: `docs/backlog/OPENRGB_LED.md`.
Provenance: `THIRD_PARTY.yml` entry `openrgb-sdk-protocol` (independent
implementation from the published protocol description; no OpenRGB or
third-party client code copied or adapted). Std-only networking, no new
dependencies, `#![forbid(unsafe_code)]`.

## Reach

- Loopback only. `ClientConfig` has a `port` and **no address**; the client
  always dials `127.0.0.1:<port>` (default 6742). The SDK protocol has no
  authentication, so a remote address must be impossible to express.
- Must run only in a separate worker process, never in the daemon's
  request path or in `plasmashell`.

## Protocol versions

- Client range `PROTOCOL_MIN=1` ..= `PROTOCOL_MAX=5` (OpenRGB 0.5 through
  1.0rc1-format). Negotiated = `min(server, 5)`; a server reporting 0, or
  not answering the version request within `io_timeout` (the published
  rule: silence means protocol 0), is refused with `UnsupportedVersion`.
- Protocol 6 (unique controller ids, mode/LED `value` removed, per-zone
  modes) is not spoken; a v6 server is expected to answer at the
  negotiated version. Packets newer servers send unprompted (server
  name/flags, ACKs, update signals) are drained and ignored.
- Target: `openrgb 1.1-1.1` (CachyOS, build 2026-10-17) is installed on the
  development machine (the plan said 1.0rc3). Its SDK server was off, so
  the live check is **pending** — run the probe below once it is on.

## Packet subset

| Id | Name | Direction | Use |
|---|---|---|---|
| 40 | REQUEST_PROTOCOL_VERSION | req/reply | negotiation |
| 50 | SET_CLIENT_NAME | client only | `client_name` (≤64 bytes) |
| 0 | REQUEST_CONTROLLER_COUNT | req/reply | enumeration (`u32` count; extra bytes ignored) |
| 1 | REQUEST_CONTROLLER_DATA | req/reply | name, vendor, description, version, serial, location, type, modes + active mode, zones (type, LED counts, matrix map, segments v4+, flags v5+), LEDs, colours, controller flags v5+ |
| 100 | DEVICE_LIST_UPDATED | server push | marks ids stale |
| 1000 | RESIZEZONE | client only | LED count of a resizable zone: `i32` zone index, `i32` new size (LED count tool only; the LED worker never sends it) |
| 1100 | SETCUSTOMMODE | client only | switch to per-LED mode (server picks direct/custom) |
| 1050 | UPDATELEDS | client only | whole-device colours |
| 1051 | UPDATEZONELEDS | client only | one zone's colours |
| 1101 | UPDATEMODE | client only | restore the remembered mode (echoes the server's mode block, incl. `value`) |

Wire facts assumed (not stated in the published text; **unverified until
the live probe**): little-endian integers; colour = R, G, B, pad;
`data_size` fields count themselves (the parser only requires
`data_size <= payload`, so a server that excludes the field still parses).

## Public API (what the LED worker calls)

- `Client::connect(&ClientConfig) -> Result<Client>` (negotiate + name)
- `client.refresh() -> Result<&[Controller]>`; `controllers()`,
  `controller(id)`, `needs_refresh()`, `is_connection_lost()`,
  `protocol_version()`, `server_protocol_version()`
- `client.poll_events() -> Result<PollOutcome>` — non-blocking drain; call
  each tick/idle
- `client.take_control(id)` — remember current mode once, `SetCustomMode`,
  re-read the controller
- `client.update_leds(id, &[Rgb])`, `client.update_zone_leds(id, zone, &[Rgb])`
  — count must match exactly
- `client.saved_modes()`, `client.take_saved_modes()`,
  `client.adopt_saved_modes(Vec<SavedMode>)` *(added in L2)* — export the
  remembered pre-control modes from a lost connection and seed them into the
  next one, so a reconnect to a server whose devices are still in per-LED
  mode does not re-save that mode as the "previous" one. No I/O; adopt keeps
  the first entry per `DeviceKey` and stays capped at 128.
- `client.saved_revision()`, `client.saved_present_count()` *(review fixes
  C1)* — change counter of the remembered set; remembered entries whose
  device is listed now.
- `client.update_mode(id, index, &Mode)`, `client.restore(id) -> Result<bool>`,
  `client.restore_all() -> Vec<RestoreReport>` (best effort; matches devices
  by `DeviceKey {name, vendor, serial, location}`, re-enumerates first if
  the list changed)
- Types: `Controller`, `ControllerId`, `DeviceKey`, `SavedMode`, `Zone`, `zone_type`,
  `MatrixMap`, `Segment`, `Led`, `Mode`, `Rgb` (`parse_hex`, `Display`)
- Every device-targeting call first drains pending server packets, so a
  queued device-list update is seen before a stale index is used.
- Restore is explicit; `Drop` does no I/O (it would block on a dead peer).

## Bounds

| Bound | Default / cap |
|---|---|
| connect timeout | 250 ms |
| io timeout (one request/reply, one write) | 1000 ms; per-packet deadline, so a byte-dripping server still times out |
| whole `refresh` | 5 s budget |
| configurable timeouts | 1 ms ..= 30 s |
| packet payload | 4 MiB (checked from the header before reading; buffer grows in 64 KiB steps as bytes arrive) |
| controllers | 128 |
| zones / controller | 64 |
| LEDs, colours, LED display names / controller | 8192 |
| modes / controller | 128 |
| colours / mode | 256 |
| segments / zone | 64 |
| matrix cells / zone | 16384 (`height*width` must equal the payload) |
| string length | 4096 bytes (NUL incl.); invalid UTF-8 replaced |
| unrelated packets skipped while waiting for one reply | 4096 (`MAX_SKIPPED_PER_REPLY`; the per-reply deadline bounds time) |
| unrelated packets drained per poll | 64 |
| remembered modes | 128 |
| retained bytes per enumeration (estimate) | 16 MiB (`MAX_ENUMERATION_BYTES`) |

Every count is also checked against the bytes left in the payload before
anything is allocated.

## Error taxonomy (`kwe_openrgb::Error`)

| Variant | Meaning | Connection after |
|---|---|---|
| `ServerAbsent {port}` | connection refused — the normal state; report quietly, re-probe slowly | n/a |
| `Timeout {op}` | deadline expired (connect/read/write/enumerate) | lost |
| `Disconnected` | peer closed/reset, or used after loss | lost |
| `Io {op, kind}` | other socket error | lost |
| `BadMagic` | header without `ORGB` | lost |
| `PacketTooLarge {size, max}` | header size over cap | lost |
| `TooManyUnsolicited {max}` | reply never arrived among other packets | lost |
| `Malformed {what}` | framed packet whose contents do not parse | usable |
| `LimitExceeded {what, value, max}` | a count/length over its cap | usable |
| `UnsupportedVersion {server, min, max}` | negotiation refused | n/a (connect fails) |
| `DeviceListChanged` | ids stale; call `refresh()` | usable |
| `UnknownController(i)` / `DeviceGone` / `ModeGone` / `InvalidArgument(..)` | caller-side (`DeviceGone`/`ModeGone`: restore only; `ModeGone` forgets the remembered mode, `DeviceGone` keeps it — review fixes C1) | usable |

`Error::is_server_absent()` and `Error::is_connection_lost()` classify.
No path panics on server input (mutation and truncation tests).

## Test helper and diagnostics

- `kwe_openrgb::stub` (feature `stub`; always on in the crate's own tests):
  `StubServer::start(StubConfig)` on an ephemeral loopback port; records
  every packet (`received()`), keeps per-controller state (active mode,
  colours), `notify_device_list_updated()`, `set_controllers()`, and
  `Fault` injection (no version reply, bad magic, oversized header,
  truncated-then-close, inner length overflow, garbage, huge controller
  count, stall, drip-feed). `sample_controller()` /
  `sample_matrix_controller()` build synthetic devices.
- `cargo run -p kwe-openrgb --example probe -- [--port N] [--timeout-ms N]
  [--set-color RRGGBB --hold-ms N]` — one JSON line (≤64 KiB): `status`
  (`ok` / `server_absent` / `error`), `reachable`, `server_protocol`,
  `negotiated_protocol`, controller inventory; with `--set-color`, paints
  every device, holds (≤10 s), restores the previous modes, reports each.
  Exit 0 ok, 3 server absent, 1 error, 2 usage.
- `cargo run -p kwe-openrgb --features stub --example stub_server -- [--port N]
  [--resizable MAX]` — prints `{"port":N}`, runs until stdin EOF, then
  prints the received packet ids, client names, and final active modes (for
  smoke scripts). `--resizable MAX` makes the strip's first zone resizable.

## LED count tool (2026-11-14)

An addressable header cannot report how many LEDs are plugged in, so the
count is found by asking a person. For advanced users; nothing in the
daemon, worker or manager uses it.

- `Client::resize_zone(id, zone, leds)` — validates `leds_min..=leds_max`
  and the per-controller LED cap, sends `RESIZEZONE`, re-reads the
  controller, and fails with `Error::ResizeNotApplied` when the server
  still reports another size. Returns the controller id (re-found by key +
  occurrence when the server re-lists its devices).
- `kwe_openrgb::count::count_zone` — grows the zone to its maximum (or
  `Options::limit`), lights a short white window (default 3 LEDs at level
  64) and narrows by binary search on "is any LED lit?". The first window
  starts at LED 0, so an empty channel costs one answer. A non-zero count
  is confirmed with a red first / green last LED. Afterwards — also on
  error or abort — the pattern is blanked and the zone gets its old size
  back, or the confirmed count with `Options::apply`.
- `scripts/led-count.sh [--list] [--device N] [--zone N] [--apply]
  [--limit N] [--level N] [--window N] [--port N] [--json]` builds and runs
  `examples/count_leds.rs` with `--name airgoo` (only the Airgoo hub is
  counted for now; the tool itself takes any `--name TEXT`). Before the
  first question every LED on every OpenRGB device is switched off — each
  device is taken over and painted black, and on the devices under test
  each resizable zone is briefly grown to its maximum, painted black and
  shrunk back, so LEDs beyond the current size go dark too. All devices
  get their previous mode back at the end. It switches the running daemon's `led.enabled`
  off for the run and back on afterwards, restores each device's previous
  mode, and handles `q` / Ctrl-C by restoring first. `--list` is
  read-only. Exit 0 done, 1 error, 2 usage, 3 server absent, 130 stopped.
- `count_leds --name TEXT --set ZONE=LEDS [--set ...]` (the tool itself, not
  the script) sets zone sizes on one device without counting or changing
  any lighting. OpenRGB 1.1 writes sizes set over the SDK to its
  `Configuration.json` (seen 2026-11-14), so they survive a restart.
  OpenRGB sends no device-list update for a resize made by another client:
  a running KWE LED worker keeps its old LED counts until LED sync is
  switched off and on (`led.reprobe` does not re-enumerate while connected).
- `scripts/led-check.sh [--name TEXT] [--device N] [--level N] [--port N]`
  opens a window (`scripts/led_check_gui.py`, PySide6 or PyQt6) with one
  row per zone of one device (default: name contains "airgoo"): a tick box
  that lights the zone (white, first LED red, last LED green) and −10 / −
  / + / +10 around its LED count, plus "one channel at a time", all on /
  off, brightness and "revert counts". The window drives
  `examples/led_bench.rs` over stdin/stdout JSON lines; that back end holds
  the device in per-LED mode, sends whole-device frames, darkens LEDs past
  the new end before a shrink, and on exit switches the strips off and
  restores the previous mode (sizes stay as set). KWE's LED sync is off
  while the window is open, as with `led-count.sh`.
- Evidence: unit tests against the stub (every count from 0 to the
  maximum, apply / unconfirmed / abort, fixed zones, limit) and a
  read-only `--list` against OpenRGB 1.1 (negotiated protocol 5,
  2026-11-14). The interactive count has not been confirmed on real LEDs
  (a first run with per-zone updates lit nothing; whole-device updates
  since).

## Changes in review fixes C1 (2026-11-06)

- **`DeviceGone` keeps the remembered mode.** `Error::drops_saved_mode()`
  is now true for `ModeGone` only. A device missing from the list at
  restore time (OpenRGB rescan, USB replug, OpenRGB still detecting after a
  restart) is usually back seconds later; forgetting it left the device
  frozen on the per-LED colours. `restore` / `restore_all` report it
  (`retained: true`) and keep it; once the device is listed again, still in
  the recorded control mode, a restore applies it (`drop_stale_saved_modes`
  forgets it if it came back in another mode). Test
  `device_missing_at_restore_is_kept_and_restored_when_back`.
- **All-black Direct is never re-sent.** `mode_to_save` / `take_control`
  remember no colours when the device is in `Direct` with every colour
  black (a fresh OpenRGB without a profile reports exactly that while the
  hardware shows its own effect), and `restore` skips an all-black colour
  list from older entries: the restore re-selects `Direct` only, leaving
  the last colours sent. Test `all_black_direct_origin_is_not_repainted_black`.
- `saved_revision()` (changes exactly when the remembered set changes, so
  a caller persisting it can skip re-encoding) and `saved_present_count()`
  (entries whose device is listed now). Test `saved_revision_tracks_changes_only`.
- `drop_stale_saved_modes` documents its limit: a device still in the
  recorded control mode cannot be told from one the user put into their own
  `Direct` lighting since; callers adopting entries from another process
  must judge their provenance first (the LED worker: boot id + liveness,
  `LED_PROTOCOL_V1.md`).

## Changes in review fixes A (2026-11-06)

- **Restore never discards a remembered mode on a transient error.**
  `restore(id)` / `restore_all()` forget an entry only after a successful
  restore or `Error::drops_saved_mode()` (`DeviceGone`, new `ModeGone`);
  every other failure (lost connection, timeout, a device-list change that
  persists after one re-enumerate + retry) keeps it, and
  `RestoreReport::retained` says so. Before, the entry was removed before
  the attempt (reviewer: 300/300 lost under a notification storm; here 42/60
  storm runs exercised the keep path, 0 lost).
- `restore_all_until(stop)`: stops starting restores when `stop()` is true
  (entries not attempted stay remembered, unreported).
- `SavedMode` gained `occurrence` (controllers with an identical
  `DeviceKey` are remembered/restored separately, by list order), `colors`
  (current LED colours, only when the remembered mode is `Direct` —
  `Mode::is_direct()`; restore re-sends them after `UpdateMode` when the
  LED count still matches) and `control: Option<ControlMode>` (the per-LED
  mode observed right after `SetCustomMode`). `RestoreReport` gained
  `occurrence` and `retained`.
- `mode_to_save(id)` (what `take_control` would remember, so a caller can
  persist it before the switch), `slot(id)`, `has_saved_mode(id)`,
  `drop_stale_saved_modes()` (forgets adopted entries whose device is
  present but no longer in the recorded control mode: the user changed it).
- `take_control` **refuses** (sends nothing) when the current mode cannot
  be remembered: no valid active mode (`InvalidArgument`) or 128 already
  remembered (`LimitExceeded {what: "remembered modes"}`).
- New bound `limits::MAX_ENUMERATION_BYTES` = 16 MiB: estimated in-memory
  size of all controllers parsed by one `refresh`
  (`Controller::approx_heap_bytes`); over it → `LimitExceeded {what:
  "enumeration bytes"}` (connection stays usable, list empty). A hostile
  loopback listener could otherwise make one refresh retain 128 × 4 MiB.
  A large real setup is well under 1 MiB.
- Stub: `Fault::StallAfterCustomMode(d)` (slow-but-alive server).

## Changes in L2 (2026-11-05)

- Additive: `SavedMode` is public; `saved_modes()`, `take_saved_modes()`,
  `adopt_saved_modes()` (see above), with a unit test
  (`saved_modes_carry_across_connections`).
- Fix: waiting for a reply skipped at most 64 unrelated packets, so a server
  that ACKs every update and was still behind when a request was sent (500
  ACKed updates, then `take_control`) failed with `TooManyUnsolicited` —
  observed as an intermittent failure of the existing
  `acks_and_notifications_are_drained_not_fatal` test (1 of 3 runs on
  unmodified HEAD `7129f14`). The skip cap is now `MAX_SKIPPED_PER_REPLY = 4096`;
  the per-reply deadline still bounds the time. 15/15 runs green after.
