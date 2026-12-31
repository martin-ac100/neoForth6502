#!/bin/sh
# Headless end-to-end test: build with TESTBOOT=1, run the boot
# self-test, require the PASS banner on the debug port (stderr).
set -e
FW=${FW:-/home/martin/src/ai/neo6502-firmware}
cd "$(dirname "$0")"
mkdir -p storage
# -B: forth.neo does not depend on the TESTBOOT flag; a stale
# TESTBOOT=0 image would otherwise skip the self-test.
make -B TESTBOOT=1 forth.neo
LOG=/tmp/opencode/forth-subr-test.log
timeout 15 env SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy \
    "$FW/bin/neo" forth.neo@800 cold exitonreset path:storage \
    >"$LOG" 2>&1 || true
if grep -a -q 'PASS' "$LOG" && ! grep -a -q -E '![0-9A-F][0-9A-F]' "$LOG"; then
    echo "forth-subr self-test: PASS"
    exit 0
fi
echo "forth-subr self-test: FAIL -- see $LOG"
grep -a -E '^[!23PF]' "$LOG" | head -20 || true
exit 1
