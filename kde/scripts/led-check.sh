#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# LED check window: tick a channel of an OpenRGB device to light it and
# raise / lower its LED count while watching the strips. For advanced
# users; nothing in KWE calls it. The question-and-answer variant is
# scripts/led-count.sh.
#
# Usage: scripts/led-check.sh [--name TEXT] [--device N] [--level 1..255]
#                             [--port N]
#   --name TEXT  device whose name contains TEXT (default: airgoo)
#   --device N   device index instead (see scripts/led-count.sh --list)
#
# A lit channel is white with its first LED red and its last LED green. If
# the count is larger than the real chain, the green end is missing.
#
# Needs OpenRGB running with its SDK server started, and python3 with
# PySide6 or PyQt6. While the window is open, KWE's LED sync is switched
# off through the running daemon (it would overwrite the pattern) and
# switched back on when the window closes. Closing the window switches the
# strips off and restores the device's previous lighting mode; LED counts
# stay as set.
#
# This script talks to real hardware by design and never starts kwe-daemon.

set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

cargo build --quiet -p kwe-openrgb --example led_bench
tool="$PWD/${CARGO_TARGET_DIR:-target}/debug/examples/led_bench"

args=("$@")
has_target=0
for arg in "$@"; do
    case "$arg" in
    --name | --device) has_target=1 ;;
    esac
done
if ((!has_target)); then
    args=(--name airgoo "${args[@]}")
fi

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
            echo "led-check: KWE LED sync switched back on"
        else
            echo "led-check: could not switch KWE LED sync back on; enable it in Settings" >&2
        fi
    fi
}
trap resume EXIT
# Ctrl-C in the terminal reaches the window and its back end too; both
# restore the lighting. The script only has to survive it for the trap.
trap '' INT

if [[ -S "$socket" && -n "$kwe_cli" ]]; then
    if [[ "$(daemon_field settings.get led.enabled)" == "true" ]]; then
        echo "led-check: switching KWE LED sync off while the window is open"
        daemon_call settings.set '{"led":{"enabled":false}}' >/dev/null
        resume_sync=1
        # The worker gives the devices back before it exits (a few seconds).
        for _ in $(seq 1 50); do
            [[ "$(daemon_field led.status worker.running)" == "true" ]] || break
            sleep 0.2
        done
    fi
fi

status=0
python3 scripts/led_check_gui.py --tool "$tool" -- "${args[@]}" || status=$?
exit "$status"
