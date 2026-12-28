# neoForth6502

A complete, self-contained interactive Forth system for the
[Neo6502](http://www.neo6502.com) retro-computer, written in 6502 assembly
(one contiguous raw image loaded at `$0800`, overwriting BASIC). It targets
the emulator in [`../neo6502-firmware`](../neo6502-firmware) and talks to the
Neo6502 kernel exclusively through its documented API ports (`$FF00`–`$FF04`).

![Neo6502 FORTH: logo, startup banner and the `> ` prompt](images/forth-banner.png)

*The production build (`FORTHBOOT.neo`) booting in the emulator: table-driven
logo, startup banner (`N BYTES FREE` = the dictionary's growth room below the
editor text store), and the REPL prompt.*

Everything lives in a single source file — `forth/forth.asm` (9,033 lines):
dictionary, compiler, interpreter, screen-editor integration, file I/O,
graphics/sprite/sound primitives, cooperative multitasking, and a 55-test
headless boot self-test (CI build only — see *Self-test*).

## Repository layout

| Path | Contents |
|---|---|
| `forth/forth.asm` | the whole system (64tass source, 65C02) |
| `forth/run.sh` | assemble + run graphically in the emulator |
| `forth/test.sh` | headless end-to-end self-test (the CI gate) |
| `forth/make_hw.sh` | real-hardware build: assemble + wrap into the NEO Load container (`FORTHBOOT.neo`) |
| `forth/mkneo.py` | NEO Load container wrapper (raw image → runnable `.neo`, execute address) |
| `forth/README.md` | word reference, usage examples, detailed memory map |
| `forth_cooperative_multitasking_specification.md` | design specification the multitasking subsystem implements (reference document) |
| `Neo6502_User_Handbook-1.pdf`, `6502_data.pdf` | reference material |

## Quick start

```
cd forth
./run.sh      # assemble with 64tass, run in the emulator (opens a window)
./test.sh     # headless test: boot self-test must print PASS
./make_hw.sh  # real hardware: wrap the image for the Neo6502/Neo6502PC
```

`test.sh` assembles with `-D TESTBOOT=1` (the 55-test boot self-test is
compiled in and run) and symbols (`--labels forth.lbl --vice-labels
--map forth.map`), boots the image cold at `$0800` with dummy SDL drivers and
a fresh temporary storage directory, and requires exit code 124 (the machine
is still running at timeout — i.e. it reached the interactive loop) together
with the `FORTH SELF-TEST: PASS` banner on stderr. Any other outcome fails.
The production builds (`run.sh`, `make_hw.sh`) assemble with `-D TESTBOOT=0`,
which assembles the self-test out of the image entirely (it boots straight
to logo + banner + REPL).

Manual headless run (the shape `test.sh` uses):

```
timeout 8 env SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy \
  ../../neo6502-firmware/bin/neo forth.neo@800 cold "path:/tmp/dbg"
```

All self-test output goes to the **debug port** (kernel system function 10),
which the emulator mirrors to stderr — the video console is invisible in
headless runs.

## Running on real hardware (Neo6502 / Neo6502PC)

The same system runs on the real machine — the Neo6502 board or the
portable **Neo6502PC** (LCD, built-in USB hub, 4× UEXT). The hardware is a
W65C02 plus an RP2040 running the Morpheus firmware, which emulates RAM,
video and USB and provides the kernel at `$FC00`–`$FEFF`; the Forth talks to
it through the same `$FF00`–`$FF04` API ports the emulator exposes, so no
code changes are needed. The image loads at `$0800` and runs standalone
until power-off — the kernel and the API ports above it are untouched.

The machine boots into NeoBASIC, though, and its loader only autoruns files
in the **NEO Load** container format (magic `03 "NEO"`, execute address,
then blocks of load-address/size/comment/data). `forth/make_hw.sh` builds
that container for you:

```
cd forth
./make_hw.sh                # assemble + wrap → FORTHBOOT.neo, then verify
./make_hw.sh /media/you/USBKEY   # ...and copy it to a mounted FAT32 stick
```

It assembles the raw image exactly like `run.sh`, wraps it with `mkneo.py`
(execute address `$0800`), and — since the emulator parses `.neo` containers
itself — boots the *container* headlessly and verifies it reaches the
interactive REPL (skip the check with `SKIP_HW_VERIFY=1`).

Then on the machine:

- **Manual load** — copy `FORTHBOOT.neo` to the storage root (FAT32 USB key
  or SD card), power on, and at the NeoBASIC prompt type
  `load "FORTHBOOT.NEO"`. The kernel loads the block to `$0800` and jumps to
  the execute address; the video startup runs and you get the `>` prompt. This
  is the same path CP/M-65 and the other `.neo` software in the wiki use.
- **Boot straight into Forth** — copy `FORTHBOOT.neo` to the storage root
  as **`autostart.bas`**. The autostart loader dispatches on file *content*
  (the `03 "NEO"` magic), not the extension, so the wrapped image is loaded
  and autorun at power-on with no BASIC involved. Hold **A** during power-on
  to skip autostart and land in BASIC.
- **Dev back door** — the UEXT connector exposes a 3.3 V TTL serial line
  (460 kbps, GND/TXD/RXD on pins 2/3/4). The Morpheus tool `nxmit` injects
  the *raw* image straight into CPU memory (`f:forth.neo@800`), then you
  jump to it from the monitor (`mon`) — no container needed while iterating.

Caveats: everything is RAM-resident and lost at power-off (autostart is how
you make it feel permanent); Forth's own `SAVE`/`LOAD` words work against
the stick through the kernel file API, same as the emulator's `path:`
directory; FAT is case-insensitive on real hardware (unlike the Linux
emulator build).

What you see on screen at boot: the firmware's boot screen and the BASIC
prompt, then — after `load "FORTHBOOT.NEO"` — a short video startup from
Forth: the console is wiped, a logo band is drawn across the top of the
320×240 screen (cyan-framed emblem with three stacked bars, `FORTH` in
block letters running red → orange → yellow → green → cyan, two accent
stripes), and below it the banner:

    NEO6502 FORTH  (65C02 DTC + MULTITASKING)
    N BYTES FREE -- TYPE WORDS

followed by a blank line, so the `> ` prompt starts neatly underneath
(N is the dictionary's growth room below the `$8000` editor text store —
20,579 bytes at boot). The production build (`run.sh`/`make_hw.sh`,
`-D TESTBOOT=0`) goes straight from init to this: no self-test at boot.
The 55-test self-test runs only in the CI build (`test.sh`,
`-D TESTBOOT=1`); there its report (including the `PASS` banner) goes only
to the kernel debug port — the serial line on hardware, stderr in the
emulator — never to the video console, and the banner's second line gains
a `55/55 TESTS OK -- ` prefix. In the test build, if the self-test fails,
the console shows `FORTH SELF-TEST: FAIL` instead of the logo and the
machine halts, so a missing logo is itself the failure signal. (The
emulator also prints its own file/editor traces — `FIS*`/`ED:` lines — to
the terminal during the self-test; that is emulator-side noise, not Forth
output, and on hardware it lands on the Pico's USB serial console, never
on the screen.)

## Boot flow

```
entry ($0800):  sei / cld / SP = $FF
           →  FORTH_INIT     stacks, DP, BASE, scheduler boot state
           →  TESTBOOT?      CI build (-D TESTBOOT=1) only — the
           │                 production build (-D TESTBOOT=0) skips
           │                 straight to the video startup:
           │                 SELF_TEST — 55 tests, results on the
           │                 debug port; on PASS DP/LAST and
           │                 FIRST_TASK/CUR_TASK are reset to boot
           │                 state so the REPL starts clean; on FAIL:
           │                 "FORTH SELF-TEST: FAIL" on the console,
           │                 then halt (test.sh sees no PASS)
           →  video startup: stacks reset, console cleared, DRAW_LOGO
                       (table-driven renderer over the LOGO_DATA
                       bytecode table), then the banner:
                       "NEO6502 FORTH ..." / "N BYTES FREE -- TYPE
                       WORDS" (N = $8000 - HERE; the TESTBOOT build
                       prefixes "55/55 TESTS OK -- ")
                       → main_loop (PROMPT / READ_LINE / EXEC_LINE)
```

## Architecture

### Direct-threaded code (DTC)

There is no interpreted dispatch loop and no tagged triples: every word's
code-field address (CFA) points at its body, and bodies are threaded code.

- **Header**: `[link:2][len:1][name][cfa:2]`. `len` bit 7 marks a colon
  definition, bit 6 an *immediate* (executed at compile time, not compiled).
  The static dictionary is built by a `DEFW` macro chain ending at
  `LAST_WORD`/`DICT_END`; the runtime dictionary grows up from `DICT_END`.
- **Colon bodies**: the CFA holds `jsr DOCOL`. `DOCOL` saves the caller's
  instruction pointer on the Forth return stack, then threads the 2-byte xt
  cells that follow; the body ends with `.word W_EXIT`, which pops the saved
  IP and continues. (The 6502's JSR pushes the address of the instruction's
  *last byte*; DOCOL's `pla; adc #1` lands exactly on the first threaded
  cell — stack values that look "mid-instruction" in a dump are normal.)
- **NEXT**: fetches the 16-bit xt at `IPL:IPH` (65C02 `lda (IPL)`), advances
  IP by 2, and `jmp (WL)`. The work registers `WL:WH` live at `$0A/$0B`;
  `$0A` deliberately dodges the classic `JMP ($xxFF)` page-boundary bug.
- **Literals** compile to `[W_LIT][value:2]`; **control flow** to
  `[W_0BRANCH/W_BRANCH][target:2]`, patched in place by `THEN`/`ELSE` (the
  fixup address is stashed in `FIXL/H` because the compile helper clobbers
  `SCRPT`).
- **Two execution worlds.** Threaded words end in `jmp NEXT` and can only be
  entered through the threading machinery. Rts-style kernel helpers
  (`PUSH`/`POP`/`NUMBER`/`WORD`/`FIND`, the `ED_*` editor callbacks) are
  `jsr`-callable. `EXEC_XT` bridges the worlds: it points `IPL/IPH` at
  `TRAMPOLINE` (`[xt][W_RETURN]`, where `W_RETURN: rts`), so a threaded xt
  chain returns cleanly into rts-style code. Immediates (`;` `IF` `ELSE`
  `THEN` `BEGIN` `UNTIL` `DO` `LOOP`) run at compile time via
  `EXEC_INDIRECT`; `:` itself is threaded.

### Interpreter and compiler

- Input arrives as whole lines into the TIB at `$0500` (`[len][chars]`),
  assembled by the *cooperative* line reader (`RDLDEF`): it polls the
  non-blocking key read (`KEY?`, kernel group 2 fn 1) and `PAUSE`s while the
  queue is empty, so background tasks keep running at the `> ` prompt;
  `READ_LINE` resets `TIB[0]` on entry so lines never append to the
  previous one. (`ReadLine`/`ReadCharacter` would freeze the CPU.) `WORD` parses tokens
  into the upper-casing `NAMBUF` (`$60`–`$9F`, 63-char names), `NUMBER`
  converts them in `BASE`.
- In interpret state (`STATE = 0`) words execute immediately; in compile
  state (`:` … `;`) unknown words compile their xt, numbers compile
  literals, immediates run. `DO…LOOP` pushes a loop frame on the Forth
  return stack; `I` reads the index.
- `VARIABLE name` defines a word whose code field pushes the address of a
  2-byte cell; `@`/`!` access it. `!` is ANS-standard `( value addr -- )`
  — the value goes deeper, the address ends up on top: `V @ 1 + V !`.
  `value CONST name` defines a word whose code field (`jsr DOCONST`)
  pushes the stored 2-byte constant value instead.

### Memory map

| Region | Use |
|---|---|
| `$0000`–`$004F` | zero-page hot variables (see below) |
| `$0050`–`$0055` | editor move pointers (`EDSRC`/`EDDST`/`EDTXTPT`, must be zp for `(zp),Y`) |
| `$0060`–`$009F` | `NAMBUF` word-parse buffer |
| `$0100`–`$01FF` | 6502 hardware stack only — page reserved exclusively for it |
| `$0200`–`$02FF` | Forth return stack (`RETBASE`, grows up) |
| `$0300`–`$0311` | absolutes: `LAST`/`DP`/FIND results/`ERRFLG`/`TESTFAIL` + test stashes `T33A`/`T33B` |
| `$0400`–`$04FF` | editor line scratch (`EDLINEBUF`) |
| `$0500`–`$05FF` | text input buffer (TIB) |
| `$0600`–`$06FF` | file-I/O + editor scratch (save header `HDRBUF`, editor state); `$0640`– free (the old `WRDBUF` is gone — `WORDS` streams, and the test list is built at `$A000` through a 16-bit pointer) |
| `$0800`– | code, then the static dictionary; `DICT_END` just past the last header |
| `$0800`+DP↑ | runtime dictionary (`HERE`/`ALLOT`, `VARIABLE`, colon bodies, task TCBs) — grows up to `$8000` (20,579 B of room) |
| `$8000`– | editor text store (grows up; keep clear of the dictionary) |
| `$A000` | `WBSDAT` — WORDS_BUILD self-test list (~800 B, test build only) |
| `$BFF0`↓ | data stack (`DATASTK`, grows down) |

Zero page: TOS mirrored at `$00/$01`, DSP `$02/$03`, SV `$04/$05`,
Forth-RS pointer `$06/$07`, `BASE`/`STATE` `$08/$09`, DTC work registers
`WL:WH` `$0A/$0B`, instruction pointer `IPL:IPH` `$0C/$0D`, test-only DP
stash `DP0` `$10/$11` and T43's stashes `T43A`/`T43B` `$16`–`$19` (free ever
since `NAMBUF` moved), scheduler state `$22`–`$2C` (`FIRST_TASK`, `CUR_TASK`,
`TMP_TASK`, `NOW`, `FWAKE`, `HAS_WAIT`), scratch/pointers to `$4F`,
`CURTEST` (current self-test number) at `$3E`.

### Cooperative multitasking

Implements
[`forth_cooperative_multitasking_specification.md`](forth_cooperative_multitasking_specification.md):
a cooperative, priority-ordered scheduler — one task runs at a time, tasks
yield only voluntarily (`PAUSE`/`MS`), so there are no preemptions and no
reentrancy concerns.

- **TCB — 108 bytes (54 cells), exactly the spec layout**: `wake_at` (+0),
  `*semaphore` (+2), `*next` (+4), priority (+6, lower = higher priority),
  saved `DSP` (+8) / `RSP` (+10), private 32-cell data stack (+12, grows
  down from +76, with a dummy cell at +74), private 16-cell return stack
  (+76, grows up).
- **Task list**: singly linked `FIRST_TASK` list sorted by ascending
  priority; `ADD_TASK ( task_addr -- )` inserts stably (equal priorities
  keep insertion order).
- **`CREATE_TASK ( xt -- task_addr )`** allocates a TCB *plus* a 4-byte
  trampoline `[xt][W_TASK_HALT]` at `DP` (112 bytes total) and seeds the
  initial RSP with the trampoline address — the first `load_context` jumps
  into the task body, and falling off the end lands in `W_TASK_HALT`.
  The xt is read from TOS into SV *without* POP (a POP would move the item
  below the xt into TOS, where the result write would clobber it).
- **`MS ( n -- )`** sets `wake_at = now + n`, saves the context, and runs
  the scheduler: walk the list, skip tasks that are not time-ready
  (`wake_at` in the future) or semaphore-blocked (`*sem != 0`); if nothing
  is ready, busy-wait on the kernel's 100 Hz timer until the earliest
  `wake_at` (re-polling if every task is semaphore-blocked), then restore
  the first ready task's DSP/RSP/IP and resume via `jmp NEXT`. Time
  comparisons use signed differences, so the 16-bit timer can wrap safely.
- **`PAUSE`** is an immediate yield: it pushes a dummy 0 cell (the resume
  path's `POP TOS` needs one cell under TOS) and falls through into `MS`.
- **`W_TASK_HALT`** (reached when a task body falls off its trampoline)
  removes the task from the list and yields — finished tasks run exactly
  once. The list surgery is split into `ht_unlink` (jsr/rts-balanced, unit
  testable) + a yield; the head check is a full **16-bit** compare (a
  low-byte-only compare mistakes any task sharing the head's low byte for
  the head and clobbers `FIRST_TASK`).
- **Semaphores**: `TCB_SEM = 0` means "always ready"; otherwise the task
  runs only when `*sem != 0`. The flag is never consumed automatically —
  it is a binary the user signals (`1 SEM !`).
- **Boot task**: `MAIN_TCB` (priority 10) is reserved as static `.fill`
  bytes below `DICT_END` — outside the region the runtime dictionary grows
  up through — and interprets on the global `DATASTK`/`RETBASE` stacks; its
  context is saved into its TCB only across a yield, so native code
  (self-test, editor) is transparent to the scheduler. It is deliberately
  *not* at the spec's suggested `$0700`: historically `WORDS`' `WRDBUF` at
  `$0640` grew into that region (that buffer is gone now — `WORDS` streams
  straight to the console and the self-test's list is built at `$A000`
  through a 16-bit pointer — but `MAIN_TCB` stays put).
- **The REPL yields**: `READ_LINE` runs a cooperative colon-definition line
  reader (`RDLDEF`) that polls `KEY?` and `PAUSE`s while no key is pending,
  so background tasks run *while you type* at the `> ` prompt. This had to
  be a colon definition: a native internal wait loop cannot survive a
  scheduler suspension (`W_MS` saves the IPL and `load_context` resumes with
  `jmp NEXT` at the next xt in the thread stream, never via `rts` back into
  native code). `KEY` is the same shape for single keys.
- **Spawning ergonomics**: `SPAWN ( xt prio -- task_addr )` bundles
  `CREATE_TASK` + `PRIO!` + `ADD_TASK` into one step; `PRIO! ( prio
  task_addr -- )` and `SEM! ( sem_addr task_addr -- )` poke TCB fields
  directly — both ANS-ordered (value deeper, address on top, same as `!`)
  and consuming two cells.

### Screen editor (kernel API group 13)

`EDIT` opens the kernel's multi-line screen editor on a fresh buffer. The
host supplies the text store through the group-13 callback FSM
(`INITIALISE` reports the line count, `GETLINE`/`PUTLINE` move
`[len][chars]` lines through `EDLINEBUF`, `INSERTLINE`/`DELETELINE` adjust
the store via the 16-bit block movers `ED_MOVEUP`/`ED_MOVDN`, `GETKEY`
supplies keys). The kernel handles the cursor, insertion and deletion UI.
**SHIFT+ENTER runs the buffer**: `ED_GETKEY` reads the key (group 2, fn 1),
and on `CC_ENTER` it queries the modifier byte (group 1, fn 2 — the kernel
samples modifiers at key-down, and both API calls run in the same frame,
long before key-up clears them); if SHIFT is held it hands the editor
`CC_ESC` instead, which makes the editor commit the current line, clear the
screen and return exit callback 0 — the edited lines are then interpreted in
order, so multi-line `: … ;` definitions work across editor lines and you
land back at the `>` prompt. (Plain ESC quits the emulator itself — that is
the emulator's default key handling, not the editor's.) The FSM cannot be
driven headlessly (the emulator injects no keys), so the self-test covers
the handshake, the store operations and `ED_RUN` (T48) directly.

### File I/O and console (kernel API group 3 / console)

- `SAVE name` writes the runtime dictionary (`DICT_END`..`DP`) to `name` in
  the storage directory: header `[DP][LAST]` + dictionary bytes; `LOAD name`
  reads it back and re-links. Both use channel I/O (open/store-or-load/read/
  write/close); `run.sh`/`test.sh` point the emulator at a `path:` storage
  directory for this.
- `INCLUDE name` reads a whole text file of word definitions (up to 15,360
  bytes, into the `$C000` buffer) and interprets it line by line — lines are
  split on CR or LF, so both editor and plain-Unix files work. A line longer
  than the TIB (255 chars) is reported (`?E`) and skipped without running;
  any failure (open/size/read/nest) reports `?F`. INCLUDE cannot nest (the
  walker and the TIB do not stack) and shares the TIB with the caller, so
  words left after `INCLUDE` on the same console line are dropped.
- `FILES` opens a two-pane file browser over the storage directory:
  file listing on the left, a text preview of the selected file on
  the right. UP/DOWN (or K/J) move, PGUP/PGDN scroll the preview,
  ENTER includes the selected file, L loads it, Q quits. Built on
  kernel group 3 directory enumeration (3,17/3,18/3,19).
- Console input via `KEY?` (kernel group 2 fn 1, `KBDGetKey`: ASCII code or
  `0` when the queue is empty) polled by the cooperative `KEY`/`READ_LINE`
  colon definitions; output via `WriteCharacter`; `MS?` reads the kernel
  timer (`GET_MS`: 100 Hz ticks, converted to ms).
- **API call order matters**: the emulator dispatches a message
  synchronously on the *write* to `API_COMMAND` (`$FF00`) using whatever
  `API_FUNCTION`/`API_PARAMS` already hold — so a helper must set the
  function and params **before** storing the command byte, then
  `jsr WaitMessage`. Storing the command first fires the handler with the
  previous message's stale function/params.

## Self-test

The 55 tests run at boot **only in the CI build** (`test.sh`,
`-D TESTBOOT=1`); the production build (`run.sh`/`make_hw.sh`,
`-D TESTBOOT=0`) skips them and boots straight to the REPL. In the test
build they run headlessly and report on the debug port
(`FORTH SELF-TEST: PASS` / `FAIL` + the failing numbers in hex). Coverage:
arithmetic and stack ops; colon compilation and control flow (`IF`/`BEGIN`/
`DO`); `DOVAR`/`VARIABLE` store-fetch; `NUMBER` edge cases; `WORD` parsing
(length caps, EOF guards); console/kernel handshake; editor group-13
handshake and text-store movers; `SAVE`/`LOAD` round-trip including
`FORGET`-style dictionary truncation; the `WORDS` list walk (exact expected
string, and a >256-byte list that the old 8-bit buffer index wrapped — plus
stack balance of the streaming `W_WORDS`); scheduler context save/restore
(`R>` sentinel), `CREATE_TASK`/`ADD_TASK` (sentinels below the xt survive),
semaphore gating, `ht_unlink` list surgery (low-byte-collision rejection,
mid-list splice, head path), `TYPE` cell consumption, `HERE`/`ALLOT`,
`MAIN_TCB` priority init, the 16-bit editor move (261-byte tail), graphics/
sprite/sound API words (sentinel-checked, error-code verified), and T43: a
spawned background task (priority 5) that increments a counter three times
while the MAIN task waits in the cooperative `KEY?`/`PAUSE` loop — proving
MAIN's sentinel survives scheduler suspend/resume through `MAIN_TCB`,
and T44: the `W_RLCHAR` line-character handler driven directly (append /
backspace / Enter, the resulting TIB, `TIBLEN`/`INOFF`, sentinel below).
T45 closes with the startup graphics: `DRAW_LOGO` runs its whole
`LOGO_DATA` table to completion (`API_ERROR == 0` after every dispatch —
the kernel clears it on entry and the group-5 draw entries never set it)
with the sentinel 77 still on the data stack, proving the table-driven
logo interpreter survives a real dispatch sequence. T46 round-trips
`INCLUDE`: it writes a two-line fixture (one CR-terminated, one
LF-terminated), includes it, and runs both defined words — the sentinel
77 under TOS is the negative control, so a broken include shows up as a
failed compare rather than a silent pass. T47 then stresses `INCLUDE`'s
edge paths: a CRLF-terminated line (the bare LF must skip as an empty
line), a *nested* `INCLUDE` (refused with `?F` while the outer scan
continues — the nested call must not clobber the outer include's saved
thread/DP pointers), and a 260-char over-long line (`?E`, skipped
without running). A second fixture that ends mid-definition proves a
truncated file rolls the whole dictionary back (`HERE` unchanged,
`STATE` cleared, the half-built word no longer resolves). T48 drives
`ED_RUN` directly with a three-line editor store (a two-line `: … ;`
definition plus a blank line): it must clear `STATE` on entry, skip the
blank, and leave the compiled word resolvable and runnable (`1 2 +` →
3) — the "SHIFT+ENTER runs the buffer" path minus the live keys. T49 pins
the ANS store words: `$1234 addr !` stores both bytes little-endian
(`addr` = $34, `addr+1` = $12) and `$56AB addr C!` stores one byte while
the neighbouring high byte must survive, each consuming exactly two cells —
checked natively (stack-balance sentinels, plus a boot-zeroed fake TCB for
`PRIO!`/`SEM!` in the same ANS shape) and through the threaded
`WORD`/`FIND`/`EXEC` path (`42 T49V !` → `T49V @` → 42; `171 T49V C!` →
`T49V C@` → 171). T50 pins `U<`: `3 5 U<` → 1, `5 3 U<` → 0, `5 5 U<` → 0
and `1 256 U<` → 1 — the unsigned compare once had its operands swapped, so
`3 5 U<` returned 0. T51 pins the compile-state pair `[` `]`: inside a
definition `[ 42 T51V ! ]` must store at **compile** time (the timing-
distinguishable check — a build without `[` compiles `42 T51V !` into the
body instead and `T51V @` returns 0), `[ ' T51INC ]` must resolve the tick
against the live line and `SPAWN` the word — and the definition must still
work when run a **second** time (the tick compiles as an xt literal, so
each execution pushes a fresh one; a compile-time push would underflow on
the second run), and a top-level `[` must be a no-op around a sentinel.
T52 pins the string words `."` and `S"` in both modes: in interpret mode
`."` must advance past the closing quote so the following word still
parses, and in compile mode it stores the string bytes with a
`[W_DQPRINT]` entry so the following literal still runs when the
definition executes; `S"` (interpret) pushes `addr` deeper and `len` on
top, with the bytes in the `$C000` buffer (not the TIB, so they survive
the next line's overwrite), and in compile mode stores the string at
`DP` behind a `[W_SQPRINT]` entry. T53 pins `.S`: it must leave the
stack unchanged (TOS, DSP and the NOS cell checked) on a multi-item,
empty, single-item, `-32768` and 12-deep stack, and when compiled
(`: SHOW .S ;`). T54 pins `CONST`: `4660 CONST T54C` defines `T54C`,
`FIND` locates it, and executing it pushes 4660 (`$1234`). T55 pins the
`FILES` browser's headless half: `FB_SCAN` enumerates the storage
directory via kernel 3,17/3,18/3,19 into the entry table, and
`FB_LOADPV` reads the selected file into the preview buffer.

Hard-won lessons are encoded in the test suite itself:

- Every 16-bit subtraction must keep its two `sbc`s **adjacent** — a `cmp`
  between them clobbers the borrow (the 6502's CMP updates C to `A ≥ V`),
  which made T27 fail spuriously depending on the image layout.
- Every byte of a computed 16-bit value must be **stored before use** —
  T39's first draft computed `WBCNT-2` but forgot `sta SCR2` for the high
  byte, so the tail check read through a stale pointer (found with
  per-check-site fail markers + `memory.dump`, not by eye).
- Store-shaped words must consume **both** cells (two `POP`s), whatever
  their operand order — T43's first `PRIO!`/`SEM!` popped once, left the
  task address on the stack, and desynced `SPAWN` (the sentinel check
  caught it).
- `PUSH` takes its value from **`SV`, not A** — T44's `W_RLCHAR` first set
  A and pushed the stale `SV` (the typed char) as the "flag", which ended
  the cooperative line reader on the first keystroke (T44 catches it).
- Self-test scratch must stay clear of the runtime dictionary's *transient*
  peak: T21–T43's own words push `DP`/`LAST` well past the static dictionary
  mid-run (before `st_pp_done` resets them), so T39's `WORDS_BUILD` list
  (`WBSDAT`) lives at `$A000` — a low scratch region overlapping live headers
  silently overwrote them and every later `FIND` failed (found by dumping
  `LAST` and its header at the fail site). A *fixed* scratch address is a
  landmine at any image size: when T49 grew the image, boot `DP` rose $137
  and the dictionary reached into T38's old `$4800` move region — the
  zeroing clobbered live dictionary entries and every later `FIND` failed
  (T39–T43 and T46–T48 all failed in a `?E` flood). T38's scratch is now
  **DP-relative** (the first page strictly above `DP` — free heap by
  definition, since `DP` is the allocation top), so it stays clear at any
  image size.
- Every regression test is proven to *fail* on the known-buggy build before
  being trusted (e.g. swapping back a buggy `W_TYPE` hangs T37; a
  low-byte-only head compare fails T36; an 8-bit-wrapping list builder
  fails T39; a one-POP `PRIO!` fails T43; a flag pushed from A instead of
  SV fails T44). A test that cannot fail is not a test.

## Development notes

- Assemble with `64tass --mw65c02 --nostart` (raw binary at `$0800`, no NEO
  header); the emulator supplies the kernel at `$FC00`. The image is fully
  self-contained — no `.include` of firmware files.
- 64tass quirks handled in-source: relative branches reach only ±127 (the
  `FAILJMP` macro provides unlimited-range fail jumps), and this build has
  no `.res`/`.space` (use `.fill`).
- The emulator writes a full 64K `memory.dump` to its CWD when killed by
  SIGTERM — useful for post-mortems (see
  `~/.config/opencode/skills/neo6502-dev/debugging.md`).
- `pkill -x neo` (never `pkill -f 'bin/neo'` — it matches the invoking
  shell too).

## Known limitations / ANS differences

- `!`, `C!`, `PRIO!` and `SEM!` are all ANS-ordered: the stored value sits
  deeper and the target address on top (`( x addr -- )`, `( c addr -- )`,
  `( prio task_addr -- )`, `( sem_addr task_addr -- )`).
- 16-bit cells only; no double-number arithmetic.
- `DO…LOOP` has no `+LOOP`, `LEAVE`; `'` returns an xt at top level, but
  there is no `[']`/`POSTPONE`.
- The scheduler busy-waits (no sleep/power-management call); `MS?` is a
  non-blocking 16-bit millisecond query.
- Names are upper-cased and limited to 63 characters.
- The screen editor needs interactive keys; it is untestable headlessly.

## Requirements

- `64tass` (Turbo Assembler/Compiler for 6502/65C02)
- `python3` (only for `make_hw.sh`/`mkneo.py`, the real-hardware image)
- The `neo6502-firmware` emulator built (`make linux` in that directory)

## Word reference

See [`forth/README.md`](forth/README.md) for the complete word table and
usage examples.
