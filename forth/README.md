# Neo6502 Forth (6502 assembly)

A complete interactive Forth system for the [Neo6502](http://www.neo6502.com)
retro-computer, written in 6502 assembly for the emulator in
[`../../neo6502-firmware`](../../neo6502-firmware).

## Usage

```
./run.sh      # assemble with 64tass, then run graphically in the emulator
./test.sh     # headless end-to-end test (boot self-test must print PASS)
```

`run.sh` assembles `forth.asm` to `forth.neo` (raw image loaded at `$0800`)
and starts the emulator with `path:../storage`, so the boot self-test's
SAVE/LOAD round-trip and interactive `SAVE`/`LOAD` have a place to work.

On boot the system runs a 39-test self-test (reported on the debug port,
i.e. the emulator's stderr — `FORTH SELF-TEST: PASS`); on PASS the
dictionary (`DP`/`LAST`) and the scheduler (`FIRST_TASK`/`CUR_TASK`) are
reset to boot state, then it drops into the interactive loop with a `> `
prompt.

## Words

| | | | |
|---|---|---|---|
| `+` `-` `*` `NEGATE` | `=` `U<` | `DUP` `DROP` `SWAP` `OVER` `NIP` | `@` `!` `C@` `C!` |
| `EMIT` `CR` `SPACE` `KEY` `TYPE` | `.` `U.` | `HEX` `DEC` `BASE!` | `:` `;` |
| `IF` `ELSE` `THEN` | `BEGIN` `UNTIL` | `DO` `LOOP` `I` | `SAVE` `LOAD` `EDIT` |
| `'` | `HERE` `ALLOT` | `VARIABLE` | `>R` `R>` |
| `MS?` | `WORDS` | | |
| `PAUSE` | `MS` | `CREATE_TASK` | `ADD_TASK` |

- Numbers on the input line compile as literals (decimal, or hex in `HEX` mode).
- `:` / `;` define colon words; `IF ELSE THEN`, `BEGIN UNTIL`, `DO LOOP` are
  immediate control-flow words resolved at compile time into direct-threaded
  bodies (see *Build details*).
- `SAVE` writes the dictionary to `FORTHTMP` in the storage dir (header
  `[DP][LAST]` + dictionary bytes); `LOAD` reads it back and re-links.
- `EDIT` opens the system screen editor (API group 13) on a fresh buffer with
  one empty line; type Forth source into it and **press ESC to exit — the
  edited lines are then interpreted** (multi-line `: ... ;` definitions work
  across editor lines). The editor handles the cursor, insertion and deletion;
  this host only supplies the text store via the group-13 callbacks.
- `WORDS` prints every dictionary name, newest first, space-separated,
  streaming straight to the console with `WriteCharacter` (no intermediate
  buffer — no 255-byte limit); it leaves the data stack untouched. The
  self-test builds the list through a 16-bit pointer into `$4000` scratch
  (the old `$0640` `WRDBUF` had an 8-bit index and wrapped past 256 bytes).
- `'` (tick) parses the next word and pushes its execution token (xt); the xt
  can be run with `EXEC`-style threading or compared. `HERE` pushes the next
  free dictionary byte and `ALLOT` advances `DP` by that many bytes.
- `VARIABLE name` defines a word whose code field (`jsr DOVAR`) pushes the
  address of a 2-byte data cell; use `!`/`@` to store and fetch it. Note:
  `!` here is `( addr value -- )` — the *address* is pushed first and the
  value ends up on top (the reverse of ANS Forth's `( x addr -- )`), so the
  increment idiom is `VAR @ 1 + VAR SWAP !`.
- `MS?` pushes the system clock in milliseconds (low 16 bits of the kernel's
  100 Hz timer converted: `ms = ticks*10`). It is a non-blocking query.
- `MS n` suspends the current task for `n` ms (busy-wait on the 100 Hz timer)
  and switches to the highest-priority ready task; `PAUSE` is `MS 0` — an
  immediate yield. See *Cooperative multitasking*.

Example session:

```
> : DOUBLE 2 * ;
> 21 DOUBLE .
42
> HEX FF .
255
> WORDS
 WORDS EDIT LOAD SAVE LOOP DO UNTIL ... NEGATE - +
> EDIT
```

(`DO`..`LOOP` runs the loop; `I` reads the loop index inside colon code.
`>R`/`R>` move values to and from the Forth return stack.)

## Cooperative multitasking

The kernel is a simple cooperative scheduler: one task runs at a time and
only yields voluntarily (`PAUSE`/`MS`), so there are no preemptions and no
reentrancy concerns.

- **TCB** (108 bytes): `wake_at` (timer value at which the task may run),
  `*semaphore` (0 = no semaphore), `next` link, priority (lower = higher
  priority; the boot task is 10), saved `DSP`/`RSP`, plus an embedded
  32-cell data stack (grows down from +76, with a dummy cell at +74) and a
  16-cell return stack (grows up from +76).
- `CREATE_TASK ( xt -- task_addr )` allocates a TCB and a 4-byte trampoline
  `[xt][W_TASK_HALT]` at `DP` (112 bytes total) and initializes the block:
  priority 10, dummy data-stack cell, and the trampoline address seeded as
  the initial return-stack entry (so the first `load_context` jumps into the
  task body and a fall-off-the-end lands in `W_TASK_HALT`).
- `ADD_TASK ( task_addr -- )` inserts the task into the priority-sorted
  `FIRST_TASK` list (stable: equal priorities keep insertion order).
- `PAUSE` yields immediately. The scheduler walks the list and skips tasks
  that are not time-ready (`wake_at` in the future) or semaphore-blocked
  (`*sem == 0`); if nothing is ready it busy-waits on the 100 Hz timer until
  the earliest `wake_at` (or re-polls if every task is semaphore-blocked),
  then restores the first ready task's DSP/RSP/IP and resumes it via
  `jmp NEXT`.
- A task whose body falls off its trampoline reaches `W_TASK_HALT`, which
  **removes it from the list** and yields — finished tasks run exactly once.
- Semaphore convention: `TCB_SEM = 0` means "always ready"; otherwise the
  task runs only when `*sem != 0`. The semaphore is never consumed
  automatically (a binary flag the test signals with `SEM 1 !`).
- The boot task (`MAIN_TCB`, reserved as static bytes below `DICT_END`)
  interprets on the global `DATASTK`/`RETBASE` stacks; its context is saved
  into its TCB only across a yield, so native code (self-test, editor) is
  transparent to the scheduler.

Example:

```
: TICK  FLAG 1 ! PAUSE ;        \ set a flag, yield
FLAG 0 ! ' TICK CREATE_TASK  ADD_TASK   \ schedule it
PAUSE                                  \ let it run
```

## Memory map

| Region | Use |
|---|---|
| `$0800`– | code, then the dictionary (grows up from `DICT_END`, just past the last static header) |
| `$0400` | editor line scratch (`EDLINEBUF`) |
| `$0500` | text input buffer (`TIB`) |
| `$0200` | Forth return stack (grows up) |
| `$4000` | editor text store (grows up; keep clear of the dictionary) |
| `$BFF0`↓ | data stack (grows down) |
| `$0100`– | hardware stack (6502) — this page is reserved exclusively for the stack; no Forth variables live here |

Zero page: TOS mirrored at `$00`–`$01`, DSP `$02`–`$03`, SV `$04`–`$05`,
Forth-RS pointer `$06`–`$07`, `BASE`/`STATE` `$08`–`$09`, the DTC work
register `WL:WH` `$0A`–`$0B` (NEXT's `jmp (WL)`; `$0A` also dodges the
`JMP ($xxFF)` page-boundary bug) and instruction pointer `IPL:IPH`
`$0C`–`$0D`, the test-only DP stash `DP0` `$10`–`$11` (free ever since
`NAMBUF` moved), the scheduler state `$22`–`$2C` (`FIRST_TASK`, `CUR_TASK`,
`TMP_TASK`, `NOW`, `FWAKE`, `HAS_WAIT`), scratch and pointers to `$4F`,
editor deref pointers at
`$50`/`$52`/`$54` (must be zero page for `(zp),Y`), and the word-parse
buffer `NAMBUF` at `$60`–`$9F` (63-char names; `WORD` caps the length so it
can never overrun into the next region).

Page 3 (`$0300`–`$0311`) holds the dictionary/engine absolutes — `LAST`,
`DP`, FIND results (`FCD`/`FCTY`/`FNDOK`), `NUMOK`, TIB bookkeeping,
`ERRFLG`, `TESTFAIL` — plus the T33 semaphore-test stashes `T33A`/`T33B`
(`$030E`–`$0311`) — deliberately off page 1 so the 6502 hardware stack
($0100–, SP growing down) has the page to itself.

## Build details

### Direct threaded code (DTC)

Every word's code field address (CFA) points at its body, and bodies are
threaded code — no interpreted dispatch loop, no tagged triples:

- **Header**: `[link:2][len:1][name][cfa:2]`; `len` bit 7 = colon definition,
  bit 6 = immediate (executed at compile time, not compiled).
- **Colon body**: the CFA holds `jsr DOCOL` (3 bytes). `DOCOL` saves the
  caller's instruction pointer on the Forth return stack, then threads the
  2-byte xt cells that follow; the body ends with `.word W_EXIT`, which
  pops the saved IP and returns. (The emulator's JSR pushes the address of
  the last instruction byte, so DOCOL's `pla; adc #1` lands exactly on the
  first threaded cell.)
- **Threaded primitives** end in `jmp NEXT`: NEXT fetches the xt cell from
  `IPL`, advances it by 2, and `jmp (WL)`. Literals are `[W_LIT][value:2]`;
  `W_LIT` pushes the value and skips it. Control flow compiles to
  `[W_0BRANCH/W_BRANCH][target:2]` with THEN/ELSE patching the target in
  place (the fixup address is stashed in SV before COMPILE_WORD runs, since
  COMPILE_WORD uses SCRPT as scratch).
- **rts-style kernel helpers** (PUSH/POP/NUMBER/WORD/FIND, the `ED_*`
  editor callbacks) stay `jsr`-callable; `EXEC_XT` runs any xt from that
  world via a small trampoline (`TRAMPOLINE` holds the xt, `W_RETURN: rts`
  hands control back). Immediates (`;` `IF` `ELSE` `THEN` `BEGIN` `UNTIL`
  `DO` `LOOP`) are rts-style and run at compile time via `EXEC_INDIRECT`;
  `:` itself is threaded and runs through the trampoline at interpret level.
- Uses 65C02 instructions: `lda (IPL)` (`$B2`, zp-indirect) in NEXT/W_LIT/
  W_BRANCH, `stz` in the editor.

### General

- Assembled with `64tass --mw65c02 --nostart` (raw binary at `$0800`, no NEO
  header). The emulator supplies the kernel at `$FC00`.
- **Kernel API call order matters.** The emulator dispatches a message
  synchronously on the *write* to the control port `API_COMMAND` (`$FF00`),
  using whatever `API_FUNCTION`/`API_PARAMS` already hold. So a helper must
  set the function (and any params) **before** storing the command byte —
  storing the command first makes the handler fire with the *previous*
  message's stale function/params (this silently re-emitted a debug char and
  returned garbage from `GET_MS` until the order was fixed).
- The image is self-contained: no `.include` of firmware files is needed.
- `MAIN_TCB` (108 bytes) is reserved as static bytes below `DICT_END` with
  `.fill 108,0` (this 64tass build has no `.res`/`.space`) — outside the
  region the runtime dictionary grows up through. It is *not* at the spec's
  `$0700`: historically `WORDS`' `WRDBUF` at `$0640` grew into that region
  (that buffer is gone — `WORDS` streams now — but `MAIN_TCB` stays put).
- `test.sh` runs with `SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy` and a
  timeout; exit 124 (still running at timeout) + the PASS banner means success.
- The editor FSM cannot be driven headlessly (the emulator injects no keys),
  so the self-test covers the group-13 handshake (T11) and the text-store
  operations directly (T12); interactive behaviour needs `./run.sh`.