#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Counts the LEDs on each resizable OpenRGB zone (addressable headers).
#
# An addressable header cannot report how many LEDs are plugged in, so this
# is interactive: a few LEDs light up, you answer whether you can see any,
# and about seven answers per channel give the count. For advanced users;
# nothing in KWE calls it.
#
# Usage: scripts/led-count.sh [--list] [--device N] [--zone N] [--apply]
#                             [--limit N] [--level 1..255] [--window 1..16]
#                             [--port N] [--json]
#   --list    show devices and zones only (read-only)
#   --apply   keep each confirmed count as the zone's size in OpenRGB
#   (all options: crates/kwe-openrgb/examples/count_leds.rs)
#
# Only the Airgoo ARGB hub is counted for now. During a run every LED on
# every OpenRGB device is switched off, so only the test LEDs are lit.
#
# Needs OpenRGB running with its SDK server started. While counting, KWE's
# LED sync is switched off through the running daemon (it would overwrite
# the test pattern ten times a second) and switched back on afterwards.
# The device's previous lighting mode is restored when the run ends, also
# after `q` or Ctrl-C.
#
# This script talks to real hardware by design and never starts kwe-daemon.

set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

cargo build --quiet -p kwe-openrgb --example count_leds
tool="${CARGO_TARGET_DIR:-target}/debug/examples/count_leds"

read_only=0
for arg in "$@"; do
    case "$arg" in
    --list | -h | --help) read_only=1 ;;
    esac
done

socket="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/kwe/daemon-v1.sock"
kwe_cli="$(command -v kwe || true)"
resume_sync=0

daemon_call() {
    local params='{}'
    if (($# >= 2)); then
        params="$2"
    fi
    "$kwe_cli" daemon-call --socket "$socket" --method "$1" --params "$params"
}

# Prints the value at a dotted path of the call's `result` (true/false/...).
daemon_field() {
    daemon_call "$1" 2>/dev/null | python3 -c '
import json, sys
value = json.load(sys.stdin).get("result", {})
for key in sys.argv[1].split("."):
    value = value.get(key) if isinstance(value, dict) else None
print(json.dumps(value))' "$2" 2>/dev/null || echo null
}

resume() {
    if ((resume_sync)); then
        resume_sync=0
        if daemon_call settings.set '{"led":{"enabled":true}}' >/dev/null 2>&1; then
            echo "led-count: KWE LED sync switched back on"
        else
            echo "led-count: could not switch KWE LED sync back on; enable it in Settings" >&2
        fi
    fi
}
trap resume EXIT
# The tool handles Ctrl-C itself (it restores the lighting first); the
# script only has to survive it so the trap above still runs.
trap '' INT

if ((!read_only)) && [[ -S "$socket" && -n "$kwe_cli" ]]; then
    if [[ "$(daemon_field settings.get led.enabled)" == "true" ]]; then
        echo "led-count: switching KWE LED sync off for the run"
        daemon_call settings.set '{"led":{"enabled":false}}' >/dev/null
        resume_sync=1
        # The worker gives the devices back before it exits (a few seconds).
        for _ in $(seq 1 50); do
            [[ "$(daemon_field led.status worker.running)" == "true" ]] || break
            sleep 0.2
        done
    fi
fi

# For now only the Airgoo ARGB hub is counted (other devices are still
# switched off during the run so only the test LEDs are lit).
status=0
"$tool" --name airgoo "$@" || status=$?
exit "$status"
