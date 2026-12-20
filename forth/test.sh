#!/bin/sh
#***************************************************************
# Headless test for the Neo6502 Forth. Runs the emulator with
# dummy SDL drivers and checks the boot self-test result on the
# debug port (stderr). A temporary storage directory is provided
# via 'path:' so the SAVE/LOAD self-test can run. After the
# self-test the Forth enters its interactive loop, so the emulator
# is still running at timeout (exit 124 = OK).
#***************************************************************
set -e
cd "$(dirname "$0")"

FW=../../neo6502-firmware
TIMEOUT=5

command -v 64tass >/dev/null 2>&1 || { echo "error: '64tass' not found" >&2; exit 1; }
test -x "$FW/bin/neo"         || { echo "error: emulator not found at $FW/bin/neo" >&2; exit 1; }

64tass --mw65c02 --nostart -D TESTBOOT=1 --list forth.lst --labels forth.lbl --vice-labels --map forth.map --output=forth.neo forth.asm

LOG=$(mktemp /tmp/opencode/neo6502_forth.XXXXXX)
STORAGE=$(mktemp -d /tmp/opencode/forthst.XXXXXX)
trap 'rm -f "$LOG"; rm -rf "$STORAGE"' EXIT

rc=0
timeout "$TIMEOUT" env SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy \
    "$FW/bin/neo" forth.neo@800 cold "path:$STORAGE" >"$LOG" 2>&1 || rc=$?

if [ "$rc" -ne 124 ]; then
    echo "FAIL: emulator exited early with code $rc (expected it to still run)" >&2
    cat "$LOG" >&2
    exit 1
fi

if ! grep -q "FORTH SELF-TEST: PASS" "$LOG"; then
    echo "FAIL: self-test did not report PASS" >&2
    cat "$LOG" >&2
    exit 1
fi

echo "PASS: Forth boot self-test passed"