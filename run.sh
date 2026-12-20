#!/bin/sh
#***************************************************************
# Build and run the Hello World example in the Neo6502 emulator.
#
# Requires: 64tass (assembler) and the emulator built in
# ../neo6502-firmware/bin/neo.
#***************************************************************
set -e
cd "$(dirname "$0")"

FW=../neo6502-firmware

command -v 64tass >/dev/null 2>&1 || { echo "error: '64tass' assembler not found" >&2; exit 1; }
test -x "$FW/bin/neo"         || { echo "error: emulator not found at $FW/bin/neo (build it with 'make linux' in $FW)" >&2; exit 1; }

# Assemble: raw binary image for $0800, plus a listing for inspection.
64tass --mw65c02 --nostart \
       -I "$FW/examples/assembly" \
       --list hello.lst \
       --output=hello.neo \
       hello.asm

# Run: load the image at $0800 and cold-boot into it.
exec "$FW/bin/neo" hello.neo@800 cold