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
and starts the emulator with `path:../storage`, so interactive `SAVE`/`LOAD`
have a place to work.

On boot the production build (`run.sh`, `-D TESTBOOT=0`) goes straight to
the video startup: the stacks are reset, the console is wiped, a logo band is
drawn across the top (`DRAW_LOGO`, a table-driven renderer over the static
`LOGO_DATA` bytecode table), and the banner prints —

    NEO6502 FORTH  (65C02 DTC + MULTITASKING)
    N BYTES FREE -- TYPE WORDS

(N = `$8000 - HERE`, the dictionary's growth room below the editor text
store — 20,579 bytes at boot), followed by a blank line so the `> ` prompt
starts neatly underneath, and it drops into the interactive loop.

The 55-test boot self-test is CI-only: `test.sh` assembles with
`-D TESTBOOT=1` and runs it at boot (reported on the debug port, i.e. the
emulator's stderr — `FORTH SELF-TEST: PASS`); on PASS the dictionary
(`DP`/`LAST`) and the scheduler (`FIRST_TASK`/`CUR_TASK`) are reset to boot
state, and the banner's second line gains a `55/55 TESTS OK -- ` prefix.
On FAIL the console shows `FORTH SELF-TEST: FAIL` instead and the machine
halts (the debug-port report is the only place the failing test numbers
appear). The production build omits the self-test entirely — the test code
is still in the source, just not run.

## Words

| | | | |
|---|---|---|---|
| `+` `-` `*` `NEGATE` | `=` `U<` | `DUP` `DROP` `SWAP` `OVER` `NIP` | `@` `!` `C@` `C!` |
| `EMIT` `CR` `SPACE` `KEY` `KEY?` `TYPE` | `.` `U.` `.S` `."` `S"` | `HEX` `DEC` `BASE!` | `:` `;` `[` `]` |
| `IF` `ELSE` `THEN` | `BEGIN` `UNTIL` | `DO` `LOOP` `I` | `SAVE` `LOAD` `INCLUDE` `EDIT` `FILES` |
| `'` | `HERE` `ALLOT` | `VARIABLE` `CONST` | `>R` `R>` |
| `MS?` | `WORDS` | | |
| `PAUSE` | `MS` | `CREATE_TASK` | `ADD_TASK` |
| `SPAWN` | `PRIO!` | `SEM!` | |
| `CLS` | `COLOR` `PLOT` | `LINE` `RECT` `ELLIPSE` | |
| `SPR-RESET` | `SPR-SET` | `SPR-HIDE` | `SPR-HIT` |
| `SND-RESET` | `SND-CH-RESET` | `BEEP` | `NOTE` `SFX` |

- Numbers on the input line compile as literals (decimal, or hex in `HEX` mode).
- `:` / `;` define colon words; `IF ELSE THEN`, `BEGIN UNTIL`, `DO LOOP` are
  immediate control-flow words resolved at compile time into direct-threaded
  bodies (see *Build details*).
- `SAVE` writes the dictionary to `FORTHTMP` in the storage dir (header
  `[DP][LAST]` + dictionary bytes); `LOAD` reads it back and re-links.
- `INCLUDE name` reads a whole text file (up to 15,360 bytes) from the
  storage dir and interprets it line by line — CR- or LF-terminated lines,
  so files from any editor work. Over-long lines (>255 chars) are reported
  (`?E`) and skipped; open/size/read/nest failures report `?F`. INCLUDE
  cannot nest and shares the TIB with the caller: words left after
  `INCLUDE` on the same console line are dropped.
- `FILES` opens a two-pane file browser over the storage directory
  (kernel group 3 directory enumeration 3,17/3,18/3,19): the left pane
  lists files (directories marked `/`), the right pane previews the
  selected file's text. UP/DOWN (or K/J) move the selection, PGUP/PGDN
  scroll the preview, HOME/END jump to the first/last entry, ENTER (or I)
  `INCLUDE`s the selected file, L `LOAD`s it, and Q returns to the `>`
  prompt. The current directory only — it never changes it — and
  INCLUDE/LOAD go through the normal words (nest-guard, rollback and
  error behaviour included). T55 exercises the scan + preview load
  headlessly.
- `EDIT` opens the system screen editor (API group 13) on a fresh buffer with
  one empty line; type Forth source into it and **press SHIFT+ENTER to run
  it — the editor closes and the edited lines are interpreted** (multi-line
  `: ... ;` definitions work across editor lines), landing back at the `>`
  prompt. (`ED_GETKEY` spots SHIFT on the ENTER key via the kernel's
  modifier byte and hands the editor its exit code; plain ESC quits the
  emulator itself.) The editor handles the cursor, insertion and deletion;
  this host only supplies the text store via the group-13 callbacks.
- `WORDS` prints every dictionary name, newest first, space-separated,
  streaming straight to the console with `WriteCharacter` (no intermediate
  buffer — no 255-byte limit); it leaves the data stack untouched. The
  self-test builds the list through a 16-bit pointer into `$A000` scratch
  (the old `$0640` `WRDBUF` had an 8-bit index and wrapped past 256 bytes).
- `'` (tick) parses the next word and produces its execution token (xt). At
  top level it **pushes** the xt; inside a `: … ;` definition — reached via
  the `[ ]` window — it instead **compiles the xt as a literal**, so every
  execution of the definition pushes a fresh one. `[ ' NAME ] 5 SPAWN DROP`
  (e.g. inside `: DEMO`) therefore works however often the definition is
  run; a compile-time push would leave the xt on the stack for exactly one
  run and a second run would underflow. A bare `'` compiled into a body
  runs at runtime and parses a stale stream; an unknown name compiles or
  pushes nothing and marks the debug port. `[` is immediate — at top level
  it is a skipped no-op; `]` is not, so typing it at top level arms
  compilation with no definition open until a stray `;` clears `STATE`
  (user error; ANS leaves it undefined too).
  `HERE` pushes the next free dictionary byte and `ALLOT` advances `DP` by
  that many bytes.
- `VARIABLE name` defines a word whose code field (`jsr DOVAR`) pushes the
  address of a 2-byte data cell; use `!`/`@` to store and fetch it. `!` is
  ANS-standard `( x addr -- )` — the value goes deeper and the address ends
  up on top, so the increment idiom is `VAR @ 1 + VAR !`.
- `value CONST name` defines a word whose code field (`jsr DOCONST`) pushes
  the stored 2-byte constant value, e.g. `4660 CONST MAX` then `MAX .`
  prints `4660`.
- `MS?` pushes the system clock in milliseconds (low 16 bits of the kernel's
  100 Hz timer converted: `ms = ticks*10`). It is a non-blocking query.
- `MS n` suspends the current task for `n` ms (busy-wait on the 100 Hz timer)
  and switches to the highest-priority ready task; `PAUSE` is `MS 0` — an
  immediate yield. See *Cooperative multitasking*.
- `KEY? ( -- c )` is the non-blocking key read (kernel group 2 fn 1): it pushes
  the ASCII code, or `0` when no key is pending. `KEY ( -- c )` is the
  *cooperative* blocking read — a colon-definition `BEGIN`-`UNTIL` loop that
  polls `KEY?` and `PAUSE`s while it is `0`, so it never freezes the CPU and
  background tasks keep running while you wait for a key.
- `SPAWN ( xt prio -- task_addr )` is the ergonomic one-shot spawner: it
  `CREATE_TASK`s the xt, stores `prio` into the TCB (`PRIO!`), `ADD_TASK`s it,
  and returns the task address. `PRIO! ( prio task_addr -- )` and
  `SEM! ( sem_addr task_addr -- )` poke a task's priority / semaphore address
  directly (both ANS-ordered — value deeper, address on top, same as `!` —
  and consuming both cells).

### Graphics, sprites and sound (kernel API groups 5 / 6 / 8)

- **Graphics** (group 5): `CLS ( -- )` clears the screen (group 2 fn 12,
  `CONClearScreen` — it erases *both* the graphics layer and console memory;
  group 5 has no clear, its fn 34 only resets the palette). `COLOR ( fg -- )`
  sets the draw colour (5,64). `PLOT ( x y -- )` draws a pixel (5,5);
  `LINE`/`RECT`/`ELLIPSE ( x1 y1 x2 y2 -- )` draw a line / rectangle / ellipse
  (5,2 / 5,3 / 5,4). All coordinates are 16-bit little-endian pairs.
- **Sprites** (group 6): `SPR-RESET ( -- )` (6,1), `SPR-SET ( id x y img flip
  -- )` (6,2), `SPR-HIDE ( id -- )` (6,3), `SPR-HIT ( id1 id2 dist -- flag )`
  (6,4, collision; the flag comes back from param0). `SPR-SET` follows the
  kernel's `$80`/`$8080` "no-update" sentinels for x/y/img/flip. **Quirk:** on
  a bare emulator `gfxObjectMemory` is empty (only a group-3 file load to
  `$FFFF` fills it), so `SPR-SET` with a *real* image id resolves via
  `GFXFindImage` → `-1` → `SPRUpdate` returns **error 2**; pass the `$80`
  no-update image sentinel (decimal `128`) instead, which still moves the
  sprite (a zero-size draw is a safe no-op).
- **Sound** (group 8): `SND-RESET ( -- )` (8,1), `SND-CH-RESET ( ch -- )` (8,2),
  `BEEP ( -- )` (8,3, a no-op off-PICO), `NOTE ( ch freq dur slide -- )` (8,4,
  queues a note; freq/dur/slide are 16-bit), `SFX ( ch sfx -- )` (8,5, plays a
  sound effect, `sfx < 24`). The channel count is the compile-time
  `CHANNEL_COUNT` (4), so channel 0 is valid even headless. Queue entries are
  fire-and-forget (nothing blocks under the dummy audio driver).

Example session:

```
> : DOUBLE 2 * ;
> 21 DOUBLE .
42
> HEX FF .
255
> WORDS
 WORDS EDIT INCLUDE LOAD SAVE LOOP DO UNTIL ... NEGATE - +
> EDIT
```

(`DO`..`LOOP` runs the loop; `I` reads the loop index inside colon code.
`>R`/`R>` move values to and from the Forth return stack.)

### Interactive background task

Because the REPL's `KEY`/`READ_LINE` are cooperative (they `PAUSE` while
waiting for keys), a spawned task keeps running *while you type* at the `> `
prompt — the old blocking `ReadLine` froze the CPU and starved every task.

Spawn a task that ticks and beeps every 500 ms, then keep interacting:

```
> VARIABLE TICK
> : CHIME  BEGIN  BEEP  500 MS  TICK @ 1 + TICK !
              TICK @ 10 =  UNTIL ;
> ' CHIME 5 SPAWN DROP
```

`CHIME` runs at priority 5 (ahead of the boot task's 10): it beeps, yields for
500 ms, bumps `TICK`, and loops until `TICK` reaches 10 — then it falls off the
end of its body, `W_TASK_HALT` unlinks it, and it stops on its own. While it
runs you can still type `2 2 + .`, `WORDS`, etc. at the prompt; each `>` line
you submit is interpreted between the task's yields. (`' CHIME 5 SPAWN` is the
xt + priority form; `SPAWN` returns the task address, `DROP` it if unused.)

Caveats on a bare emulator: `BEEP` (8,3) is a no-op off-PICO, and `SPR-SET`
with a *real* image id returns error 2 until a graphics image set is loaded to
`$FFFF` (see the sprite note above) — pass the `$80` no-update image sentinel
(decimal `128`) to move a sprite without an image. For a fully visible demo
without an image set, draw with the group-5 graphics words instead (they render
to the graphics layer with no image set needed):

```
> VARIABLE N
> : PAINT  BEGIN  1 COLOR  N @ 10 * 50 PLOT
              300 MS  N @ 1 + N !  N @ 20 =  UNTIL ;
> ' PAINT 5 SPAWN DROP
```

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
  automatically (a binary flag the test signals with `1 SEM !`).
- The boot task (`MAIN_TCB`, reserved as static bytes below `DICT_END`)
  interprets on the global `DATASTK`/`RETBASE` stacks; its context is saved
  into its TCB only across a yield, so native code (self-test, editor) is
  transparent to the scheduler. The interactive REPL is *not* transparent:
  `READ_LINE` runs a cooperative colon-definition line reader (`RDLDEF`) that
  `PAUSE`s on every idle poll of `KEY?`, so background tasks run while you wait
  at the `> ` prompt; `READ_LINE` resets `TIB[0]` on entry so each line starts
  fresh instead of appending to the previous one. (A native wait loop could not
  do this — `W_MS` resumes a suspended task at the next xt in the thread stream
  via `jmp NEXT`, never via `rts` back into native code — which is why
  `KEY`/`READ_LINE` are colon words.)
- `SPAWN ( xt prio -- task_addr )` bundles `CREATE_TASK` + `PRIO!` + `ADD_TASK`
  into one step for ergonomic spawning.

Example:

```
: TICK  1 FLAG ! PAUSE ;        \ set a flag, yield
0 FLAG ! ' TICK CREATE_TASK  ADD_TASK   \ schedule it
PAUSE                                  \ let it run
```

…or the one-step form:

```
0 FLAG ! ' TICK 5 SPAWN DROP   \ create, set priority 5, add, run
```

## Memory map

| Region | Use |
|---|---|
| `$0800`– | code, then the dictionary (grows up from `DICT_END`, just past the last static header — 20,579 B of room up to `$8000`) |
| `$0400` | editor line scratch (`EDLINEBUF`) |
| `$0500` | text input buffer (`TIB`) |
| `$0200` | Forth return stack (grows up) |
| `$8000` | editor text store (grows up; keep clear of the dictionary) |
| `$A000` | `WBSDAT` — WORDS_BUILD self-test list (test build only) |
| `$BFF0`↓ | data stack (grows down) |
| `$C000` | `INCRED` — INCLUDE text-file buffer (whole file; up to `$FBFF`, below the kernel) |
| `$0100`– | hardware stack (6502) — this page is reserved exclusively for the stack; no Forth variables live here |

Zero page: TOS mirrored at `$00`–`$01`, DSP `$02`–`$03`, SV `$04`–`$05`,
Forth-RS pointer `$06`–`$07`, `BASE`/`STATE` `$08`–`$09`, the DTC work
register `WL:WH` `$0A`–`$0B` (NEXT's `jmp (WL)`; `$0A` also dodges the
`JMP ($xxFF)` page-boundary bug) and instruction pointer `IPL:IPH`
`$0C`–`$0D`, the test-only/scratch stashes `DP0` `$10`–`$11`, `WORDS_BUILD`
write pointer/length `WBPT`/`WBCNT` `$12`–`$15` and T43's `T43A`/`T43B`
`$16`–`$19` (all free since `NAMBUF` moved), the scheduler state `$22`–`$2C`
(`FIRST_TASK`, `CUR_TASK`,
`TMP_TASK`, `NOW`, `FWAKE`, `HAS_WAIT`), scratch and pointers to `$4F`,
editor deref pointers at
`$50`/`$52`/`$54` (must be zero page for `(zp),Y`), and the word-parse
buffer `NAMBUF` at `$60`–`$9F` (63-char names; `WORD` caps the length so it
can never overrun into the next region); the INCLUDE line walker
`INCPTL`/`INCPTH` at `$A0`–`$A1`, the saved thread pointers
`INCSVL`/`INCSVH`/`EDSVL`/`EDSVH` at `$A2`–`$A5`, the INCLUDE rollback
saves `INCDPL`/`INCDSH`/`INCLPL`/`INCLSH` at `$A6`–`$A9`, and the
test-only fixture-writer / T47 DP scratch at `$AA`–`$AF`.

Page 3 (`$0300`–`$0314`) holds the dictionary/engine absolutes — `LAST`,
`DP`, FIND results (`FCD`/`FCTY`/`FNDOK`), `NUMOK`, TIB bookkeeping,
`ERRFLG`, `TESTFAIL` — plus the T33 semaphore-test stashes `T33A`/`T33B`
(`$030E`–`$0311`) and the INCLUDE nest guard / buffer-region end
`INCFLAG`/`INEND` (`$0312`–`$0314`) — deliberately off page 1 so the 6502
hardware stack ($0100–, SP growing down) has the page to itself.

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
- `test.sh` assembles with `-D TESTBOOT=1` (the 55-test boot self-test),
  runs with `SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy` and a
  timeout; exit 124 (still running at timeout) + the PASS banner means success.
  `run.sh`/`make_hw.sh` build with `-D TESTBOOT=0` and skip the self-test.
- The editor FSM cannot be driven headlessly (the emulator injects no keys),
  so the self-test covers the group-13 handshake (T11), the text-store
  operations (T12) and `ED_RUN` itself (T48); the SHIFT+ENTER run gesture
  needs `./run.sh` (its key translation is plain code, verified by hand).