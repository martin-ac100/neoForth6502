#!/bin/sh
# Assemble (production, TESTBOOT=0) and run graphically in the emulator.
set -e
FW=${FW:-/home/martin/src/ai/neo6502-firmware}
cd "$(dirname "$0")"
mkdir -p storage
# -B: forth.neo does not depend on the TESTBOOT flag, so a stale
# TESTBOOT=1 self-test image would otherwise be launched and exit
# on reset instead of starting the interactive REPL.
make -B TESTBOOT=0 forth.neo
exec "$FW/bin/neo" forth.neo@800 cold path:storage
