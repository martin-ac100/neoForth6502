#!/bin/sh
#***************************************************************
# Build and run the Neo6502 Forth in the emulator (graphical).
#***************************************************************
set -e
cd "$(dirname "$0")"

FW=../../neo6502-firmware

command -v 64tass >/dev/null 2>&1 || { echo "error: '64tass' not found" >&2; exit 1; }
test -x "$FW/bin/neo"         || { echo "error: emulator not found at $FW/bin/neo" >&2; exit 1; }

64tass --mw65c02 --nostart -D TESTBOOT=0 --list forth.lst --labels forth.lbl --vice-labels --map forth.map --output=forth.neo forth.asm

# Provide a storage directory (relative to here) so the boot
# self-test's SAVE/LOAD check and interactive SAVE/LOAD work.
mkdir -p ../storage
exec "$FW/bin/neo" forth.neo@800 cold path:../storage