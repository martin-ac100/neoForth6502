#!/bin/sh
#***************************************************************
# Headless end-to-end test for the Hello World example.
#
# Runs the emulator with dummy SDL drivers (no window, no sound)
# and checks that:
#   1. the program boots and runs (the emulator is still alive
#      when the timeout expires - hello.asm loops forever), and
#   2. "Hello, World!" came out of the debug-port API (group 1,
#      function 10), which the emulator writes to stderr. The
#      debug copy uses the same message data as the console copy,
#      so this exercises the whole API path the program uses.
#***************************************************************
set -e
cd "$(dirname "$0")"

FW=../neo6502-firmware
TIMEOUT=5

command -v 64tass >/dev/null 2>&1 || { echo "error: '64tass' assembler not found" >&2; exit 1; }
test -x "$FW/bin/neo"         || { echo "error: emulator not found at $FW/bin/neo (build it with 'make linux' in $FW)" >&2; exit 1; }

# Assemble (same invocation as run.sh).
64tass --mw65c02 --nostart \
       -I "$FW/examples/assembly" \
       --list hello.lst \
       --output=hello.neo \
       hello.asm

LOG=$(mktemp /tmp/opencode/neo6502_hello_test.XXXXXX)
trap 'rm -f "$LOG"' EXIT

# The program never exits, so the timeout kill (exit code 124) is
# the expected outcome.
rc=0
timeout "$TIMEOUT" env SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy \
    "$FW/bin/neo" hello.neo@800 cold >"$LOG" 2>&1 || rc=$?

if [ "$rc" -ne 124 ]; then
    echo "FAIL: emulator exited after ${TIMEOUT}s window with code $rc (expected it to still be running)" >&2
    cat "$LOG" >&2
    exit 1
fi

if ! grep -q "Hello, World!" "$LOG"; then
    echo "FAIL: 'Hello, World!' did not appear on the debug port" >&2
    cat "$LOG" >&2
    exit 1
fi

echo "PASS: hello world ran and printed 'Hello, World!' via the debug-port API"