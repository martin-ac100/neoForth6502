#!/bin/sh
#***************************************************************
# Build the real-hardware image for the Neo6502 / Neo6502PC.
#
# 1. assembles forth.asm into the raw image (forth.neo, as
#    run.sh/test.sh do)
# 2. wraps it in the Neo6502 "NEO Load" file format (mkneo.py)
#    with execute address $0800, so the machine's kernel loader
#    (LoadExtended, message 3,2) can load it from a USB stick or
#    SD card and autorun it — the same path BASIC's
#    `load "FORTHBOOT.NEO"` and autostart.bas use.
#
# Usage: ./make_hw.sh [dest-dir]
#   dest-dir  optional: copy FORTHBOOT.neo there (e.g. a mounted
#             FAT32 USB key or SD card).
#***************************************************************
set -e
cd "$(dirname "$0")"

FW=../../neo6502-firmware

command -v 64tass  >/dev/null 2>&1 || { echo "error: '64tass' not found" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "error: 'python3' not found" >&2; exit 1; }
test -x "$FW/bin/neo" || { echo "error: emulator not found at $FW/bin/neo" >&2; exit 1; }

# 1. raw image (production build: -D TESTBOOT=0, same as run.sh)
64tass --mw65c02 --nostart -D TESTBOOT=0 --output=forth.neo forth.asm

# 2. NEO Load container: load + execute at $0800
python3 mkneo.py forth.neo -o FORTHBOOT.neo -x 0x0800 -c "neoForth6502"

# 3. verify: boot the *container* in the emulator headlessly.
#    Passing FORTHBOOT.neo (no '@address') makes the emulator parse
#    the NEO format itself (CPUReadNeoFile), exactly the format the
#    real firmware's file loader consumes.
if [ "${SKIP_HW_VERIFY:-0}" != "1" ]; then
    LOG=$(mktemp /tmp/opencode/neo6502_hw.XXXXXX)
    STORAGE=$(mktemp -d /tmp/opencode/forthst.XXXXXX)
    trap 'rm -f "$LOG"; rm -rf "$STORAGE"' EXIT
    rc=0
    timeout 5 env SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy \
        "$FW/bin/neo" FORTHBOOT.neo "path:$STORAGE" >"$LOG" 2>&1 || rc=$?
    if [ "$rc" -ne 124 ] || ! grep -q "Header found" "$LOG"; then
        echo "FAIL: hardware image did not boot (emulator exit $rc)" >&2
        cat "$LOG" >&2
        exit 1
    fi
    echo "verified: FORTHBOOT.neo container loads and boots in the emulator"
fi

# 4. optional: copy to a storage device
if [ -n "$1" ]; then
    mkdir -p "$1"
    cp FORTHBOOT.neo "$1"/
    echo "copied to $1/FORTHBOOT.neo"
fi

echo
echo "On the real machine (FAT32 USB key or SD card):"
echo "  manual:  power on, at the NeoBASIC prompt type:  load \"FORTHBOOT.NEO\""
echo "  boot:    copy FORTHBOOT.neo to the storage root as 'autostart.bas'"
echo "           (the loader dispatches on file content, not extension)"
echo "  dev:     serial backdoor via UEXT, e.g. nxmit: f:forth.neo@800"