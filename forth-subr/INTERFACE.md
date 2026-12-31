# Interface Contract — forth-subr (subroutine-threaded Neo6502 Forth)

Authoritative for both implementations: the assembly runtime (`runtime.asm`,
built by the primary agent) and the Python cross-compiler + `.fth` library
(`crossforth.py`, `lib/*.fth`, built by the subagent). If a detail here is
ambiguous, follow the existing system at `/home/martin/src/ai/neo6502/forth/`
and record the decision in `DESIGN.md`.

## Build

```sh
make            # python3 crossforth.py lib/core.fth lib/io.fth lib/sched.fth lib/repl.fth lib/fileio.fth > dict_generated.asm ; 64tass main.asm -> forth.neo
./run.sh        # assemble + graphical emulator run
./test.sh       # headless: -D TESTBOOT=1, boot self-test must print PASS on debug port
```

- `FW=/home/martin/src/ai/neo6502-firmware`, emulator `$FW/bin/neo`.
- Assemble: `64tass --mw65c02 --nostart -I "$FW/examples/assembly" --list forth.lst --output=forth.neo main.asm`
- `main.asm` layout: `* = $800`, `.include "neo6502.asm.inc"`, `.include "runtime.asm"`,
  `.include "dict_generated.asm"`. Boot sets `DP = GEN_END` (label emitted by cross-compiler).
- `TESTBOOT` must be passed on every invocation (`-D TESTBOOT=0|1`); never define it in source.
- No `head` pipes on assembler output (SIGPIPE). Branches are ±127 bytes.
- API order: params -> function -> command ($FF04.. / $FF01 / $FF00), then `jsr WaitMessage`.

## Execution model: subroutine threading

- Colon bodies are plain 6502 code: `JSR <primitive>` for calls, inline literal
  pushes, `JSR W_BRANCH16` / `JSR W_0BRANCH16` for control flow, `RTS` at end.
- No NEXT, no instruction pointer, no Forth return stack. The hardware stack
  ($0100-$01FF, or a task's private RS segment) IS the return stack.
- Data stack top is cached in zero page: `TOSL/TOSH`. `DSPL/DSPH` points at the
  topmost element stored in memory. `PUSH`: DSP -= 2, old TOS -> memory at new
  DSP, SV -> TOS. `POP`: TOS -> SV, NOS -> TOS, DSP += 2.
- Literal push sequence (emitted by BOTH the cross-compiler and the runtime compiler):
  ```
  LDA #<n / STA SVL / LDA #>n / STA SVH / JSR PUSH
  ```

## Dictionary header (static and generated, identical)

```
[link:2][len:1][name][cfa:2]
```
- `len` bits 0-5: name length 1..63, bit 6 ($40) immediate, bit 7 ($80) colon.
- `cfa` = address of body entry (primitive routine label, or first byte of colon body).
- Names upper-case. Static dictionary: `DEFW` macro chain in runtime.asm ending
  at `DICT_END`. Generated dictionary: cross-compiler emits headers with
  previous-header links, ending at `GEN_END`.

## Zero page map

| Addr | Name | Purpose |
|---|---|---|
| $00/$01 | TOSL/TOSH | top of stack cache |
| $02/$03 | DSPL/DSPH | data-stack pointer (top stored element) |
| $04/$05 | SVL/SVH | scratch value (PUSH/POP exchange) |
| $06/$07 | SCR1/SCR2 | scratch pair 1 |
| $08/$09 | SCR3/SCR4 | scratch pair 2 |
| $0A/$0B | PTRL/PTRH | generic pointer / JMP vector (avoid $xxFF boundary) |
| $0C | BASE | number base (10 or 16) |
| $0D | STATE | 0 interpret, 1 compile |
| $0E | TIBLEN | input line length |
| $0F | INOFF | parse offset into TIB |
| $10/$11 | DPL/DPH | dictionary pointer (HERE) |
| $12/$13 | LASTL/LASTH | most recent header |
| $14/$15 | FIRST_TASK | head of priority-sorted TCB list |
| $16/$17 | CUR_TASK | currently executing TCB |
| $18/$19 | TMP_TASK | scheduler scan pointer |
| $1A/$1B | NOW | current time, ms (16-bit, from MS?) |
| $1C/$1D | FWAKE | earliest upcoming wake time (scan seeds $FFFF; only time-not-ready/skip paths fold into it) |
| $1F | COMPFLG | 1 while a colon definition is open |
| $20/$21 | HPTRL/HPTRH | FIND walk pointer |
| $22/$23 | FCDL/FCDH | FIND result CFA |
| $24 | FCTY | FIND length byte |
| $25 | FNDOK | 1 if found |
| $26/$27 | FIXL/FIXH | fixup-stack pointer (into $0200) |
| $28/$29 | TASK_XT | zero-page vector for TASK_ENTRY `jmp (TASK_XT)` |
| $2A/$2B | BRNCHL/BRNCHH | branch target temp |
| $2C/$2D | TMP1/TMP2 | scratch pair 3 |
| $2E/$2F | YLD_TASK | task that last yielded (pause-yield rule) |
| $30 | MS_SKIP | skip yielding task once on first scan pass |
| $31 | NUMPEND | pending number flag in compile state |
| $36 | IN_HEAD | input-ring write offset (mod 128) |
| $37 | IN_TAIL | input-ring read offset (mod 128) |
| $60-$9F | NAMBUF | word-parse buffer, [len][chars], 63-char cap |

## Memory map

- $0100-$01FF: hardware stack (SP starts $FF; boot only, then SP moves into main task RS segment)
- $0200-$021F: fixup stack of the runtime (interpret-mode) compiler, 16 entries x 2 bytes
- $0300-$03FF: absolute variables (TESTFAIL, stashes)
- $0500-$05FF: TIB ([len][chars])
- $0600-$07FF: file-I/O scratch; $0680-$06FF input ring (128 bytes, `lib/repl.fth`); $0700-$07FF INCLUDE file buffer
- $0800-: code, static dictionary, generated dictionary (GEN_END), runtime dictionary grows up from DP to $8000 ceiling
- Data stacks live inside TCBs (DS_bottom). No global data-stack region.

## TCB (spec: /home/martin/src/ai/forth_cooperative_multitasking_specification.md)

54 cells = 108 bytes, allocated in runtime dictionary at DP.

| Byte off | Field | Notes |
|---|---|---|
| +0 | wake_at | 16-bit ms timestamp; eligible if NOW >= wake_at (unsigned carry-set test) |
| +2 | *semaphore | 0 = always ready; else ready iff `*sem != 0` |
| +4 | *next_task | 0 = end of list |
| +6 | priority | lower = higher priority |
| +8 | DSP | saved data-stack pointer |
| +10 | RSP | saved hardware SP (into RS_bottom) |
| +12..+54 | DS_bottom | 22 cells at even offsets; data stack grows down from +56 (prime cell at +56/+57) |
| +55 | loop depth | DO..LOOP frame depth byte (odd offset; first PUSH writes at +54/+55 with the primed TOS 0 — see runtime.asm TCB_INIT_ASM note) |
| +58..+73 | loop frames | up to 8 frames x 2 bytes: DSPL at DO entry |
| +74 | first-dispatch sentinel | $FF = not yet dispatched |
| +75 | saved frame count | byte count of the RS_bottom segment (see below) |
| +76 | RS_bottom | 32 bytes: saved hardware-stack segment (16 return addresses) |

Context-switch mapping (subroutine threading):
- No IP to save: return addresses on the hardware stack encode it.
- `W_MS (n --)`: wake_at = MS? + n. **Caller contract: `n` must be
  PUSHed** (as `PAUSE`'s literal 0 is), not loaded into TOSL/TOSH by
  hand -- the save stores DSP pointing at the element below TOS and
  load_context POPs it back, so a hand-set TOS drifts DSP by +2 per
  yield. `W_MS` then copies the whole hardware-stack segment
  `SP+1..$01FF` (the JSR return address included) into RS_bottom,
  records its byte count at +75, and resets SP to $FF, so the next
  task pushes onto a clean stack. Saving only the top return address
  interleaved frames when a task yielded from inside a colon word:
  the resuming task's next RTS would pop the *other* task's frame.
  Deeper than 32 bytes of stack keeps only the 32 most recent bytes.
  DSP is saved -> TCB_DSP.
- Scan from FIRST_TASK: first ready (time + semaphore) wins. `ms_scan_body`
  seeds FWAKE = $FFFF; only time-not-ready tasks and the once-skipped
  yielding task (via `ms_not_ready`) lower it into the min-track. A
  semaphore-blocked task jumps straight to `ms_next` without folding its
  `wake_at`, so a gated task cannot force a busy rescan while a peer sleeps.
  At list end, if FWAKE > NOW, busy-wait polling MS? until FWAKE, restart scan.
- load_context: DSP = TCB_DSP; POP(TOS). If first-dispatch sentinel (+74)
  is $FF: TASK_XT = TOS (primed xt), TOS = 0, DSP = task+56. Then
  restore the RS_bottom segment into $0100..$01FF and RTS -- on first
  dispatch the primed segment is `TASK_ENTRY-1` (count 2), so control
  enters `TASK_ENTRY` (`jmp (TASK_XT)`); otherwise RTS resumes.
- `TCB_INIT (task_addr xt -- task_addr)`: zero fields, priority default 10,
  zero loop depth/frames (+55..+73), prime DS cell at +56 with xt, DSP = task+56,
  prime RS_bottom with TASK_ENTRY-1 (count 2 at +75), sentinel $FF at +74.
- `ST_ALLOC_TASK` (assembly, test harness): allocates a TCB at DP, calls
  `TCB_INIT_ASM`, then restores SCR1/SCR2 = task address (TCB_INIT_ASM
  clobbers them) before the priority insert; leaves task address in SCR1/SCR2.
- The REPL is a colon-word task (`G_REPL` in `lib/repl.fth`), not
  assembly: boot primes `MAIN_TCB` with xt = `G_REPL`, points its
  `TCB+2` *semaphore at `D_UNREAD`, and demotes its priority to 100
  (`REPL_PRIO`), so spawned tasks (default 10) run first and the REPL
  resumes when they yield (PAUSE/MS) or sleep. The REPL's `PAUSE`
  is therefore gated by the semaphore: `W_MS` dispatches it only
  while `*UNREAD != 0`, i.e. until the `KBD` producer (a prio-1 task
  primed at boot) has buffered a character. `KBD` polls `W_KEYQ`
  (Console Status API 2,2 — `$FF` = key available, `$00` = empty)
  and fetches with `W_KEY` only once a key is known queued (no `W_MS`
  can run between poll and fetch); LF -> CR, ^H -> DEL; characters go
  to the 128-byte input ring at `$0680` (`IN_HEAD` $36 / `IN_TAIL` $37,
  byte offsets mod 128) and `UNREAD` is bumped. The REPL consumes via
  `IN-GET` and echoes/appends to the TIB (`$0501+TIBLEN`); CR calls
  `EXEC_LINE`. `W_KEYQ` must never be built on `ReadCharacter`.
- `TASK_EXIT`: unlink TCB from list, then PUSH 0 and JSR W_MS (yield forever).
  A spawned colon body must end with `TASK_EXIT`; a plain `;` would
  re-enter the body via `TASK_ENTRY`. Periodic tasks loop with `PAUSE`.
- `PAUSE` is a colon word: `: PAUSE 0 ms ;` (upper-case; lookup is
  case-sensitive). `ADD_TASK` is a colon word
  (priority-sorted insert; its loop is stack-balanced, leaving exactly
  `( task )` at the splice). `CREATE_TASK` is a colon word calling `TCB_INIT`.
  `SPAWN ( xt -- task_addr )` and `SPAWN-PRIO ( xt prio -- task_addr )`
  create and insert a task. `PRIO! ( prio task_addr -- )` is a colon word
  in `lib/sched.fth` (`6 + !`) storing a priority at TCB+6.

## Primitive labels (assembly; all end with RTS)

| Label | Word | Stack effect |
|---|---|---|
| W_DUP | DUP | ( x -- x x ) |
| W_DROP | DROP | ( x -- ) |
| W_SWAP | SWAP | ( x1 x2 -- x2 x1 ) |
| W_OVER | OVER | ( x1 x2 -- x1 x2 x1 ) |
| W_NIP | NIP | ( x1 x2 -- x2 ) |
| W_PLUS | + | ( a b -- a+b ) |
| W_MINUS | - | ( a b -- a-b ) |
| W_STAR | * | ( a b -- a*b ) shift-add |
| W_SLASHMOD | /MOD | ( a b -- rem quot ) subtract loop, unsigned |
| W_NEGATE | NEGATE | ( a -- -a ) |
| W_EQ | = | ( a b -- flag ) |
| W_ULT | U< | ( a b -- flag ) unsigned |
| W_AT | @ | ( addr -- x ) |
| W_STORE | ! | ( x addr -- ) |
| W_CFETCH | C@ | ( addr -- c ) |
| W_CSTORE | C! | ( c addr -- ) |
| W_EMIT | EMIT | ( c -- ) WriteCharacter $FFF1 |
| W_KEY | KEY | ( -- c ) ReadCharacter $FFEE, wait if 0 |
| W_KEYQ | KEY? | ( -- flag ) $FFFF if char available, 0 otherwise (API 2,2) |
| W_MSQ | MS? | ( -- u ) kernel group 1 fn 1, 100Hz -> ms, 16-bit |
| W_DO | DO | ( limit index -- ) push loop frame (DSPL at +58+2*depth, depth++ at +55, max 8), jump to body-start `.word` cell following JSR |
| W_LOOP | LOOP | ( limit index -- ) increments index; if index < limit (unsigned) jump to target cell following JSR, else pop both |
| W_I | I | ( -- index ) innermost index from top loop frame (DSPL==D0: TOS, else cell at D0-2) |
| W_J | J | ( -- index1 ) outer index from second loop frame's D0-2 cell |
| W_BRANCH16 | BRANCH16 | ( -- ) jump to 16-bit target cell following JSR |
| W_0BRANCH16 | 0BRANCH16 | ( flag -- ) if TOS==0 jump to target cell following JSR, else skip it |
| W_MS | ms | ( n -- ) context switch / scheduler (see TCB section) |
| W_0EQ | 0= | ( x -- flag ) -1 if x == 0 else 0 (hot path: every loop/branch test) |
| TASK_EXIT | TASK_EXIT | ( -- ) unlink CUR_TASK, yield forever |
| W_TCB_INIT | TCB_INIT | ( task_addr xt -- task_addr ) prime TCB, leave task_addr on TOS |
| W_EXECUTE | EXECUTE | ( xt -- ) JSR via PTRL/H vector |
| W_WORD | WORD | ( -- ) parse next word into NAMBUF |
| W_FIND | FIND | ( -- ) find NAMBUF in dictionary -> FCDL/H, FCTY, FNDOK |
| W_NUMBER | NUMBER | ( -- ) parse NAMBUF as number in BASE, push; sets `NUMOK` ($1E) to 1 on success and 0 on failure (SV := 0, prints `?`). `EXEC_LINE` pushes only when `NUMOK` is set -- an unknown word must not push a spurious 0 onto a caller's stack |
| W_TICK | ' | ( -- xt ) parse next word, push xt |
| W_COMMA | , | ( byte -- ) store byte at DP, DP++ |
| W_LITERAL | LITERAL | ( n -- ) compile literal push sequence (compile state) |
| W_COLON | : | create header, enter compile state |
| W_SEMI | ; | (immediate) end definition, emit RTS |
| W_IF | IF | (immediate) emit 0BRANCH16 placeholder |
| W_ELSE | ELSE | (immediate) emit BRANCH16, patch IF |
| W_THEN | THEN | (immediate) patch branch placeholder |
| W_BEGIN | BEGIN | (immediate) push loop start on fixup stack |
| W_UNTIL | UNTIL | (immediate) emit 0BRANCH16 to BEGIN address |
| W_DO_W | DO | (immediate, compile state) emit JSR W_DO + .word body-start cell |
| W_LOOP_W | LOOP | (immediate, compile state) emit JSR W_LOOP + patched .word target |
| W_DOES | DOES> | (immediate) runtime stub: push data address, JSR body |
| W_CREATE | CREATE | ( -- ) create header with data field |
| W_VARIABLE | VARIABLE | ( -- ) header + stub pushing data address |
| W_CONSTANT | CONSTANT | ( n -- ) header + stub pushing literal n |
| W_IMMEDIATE | IMMEDIATE | mark last header immediate |
| W_FOPEN | FOPEN | ( addr channel mode -- err ) group 3 fn 4; addr -> [len][name] buffer |
| W_FCLOSE | FCLOSE | ( channel -- err ) group 3 fn 5 |
| W_FREAD | FREAD | ( channel addr count -- actual ) group 3 fn 8 |
| W_FWRITE | FWRITE | ( channel addr count -- actual ) group 3 fn 9 |
| EXEC_LINE | (internal) | ( -- ) interpret the TIB line: resets INOFF, loops W_WORD/FIND/NUMBER until empty; STATE deliberately not reset (multi-line `: ... ;`). No runtime `IF`/`ELSE`/`THEN`/`BEGIN`/`UNTIL`: those are compile-time only in `crossforth.py`, so interpreted lines containing them silently drop the control words |

## `FILES` / `EDIT` (`ui.asm`)

Assembly port of the previous direct-threaded system's `FB_*`/`ED_*`.
`FILES ( -- )` is a two-pane browser over the current `path:` directory
(kernel group 3 directory enumeration 3,17/3,18/3,19): left pane listing
(`FBENT $A000`, stride 36, max 64 entries), right pane preview read into
`INCRED $C000` (cap `$3C00`). Keys: UP/DN (K/J) move, PGUP/PGDN scroll,
HOME/END first/last, ENTER/I `INCLUDE`, L `LOAD`, E `EDIT`, Q quit.
`EDIT filename ( -- )` loads raw bytes into `INCRED $C000-$FBFF`,
preserving line endings (CR/LF/CRLF detected, default CRLF); normal /
insert (exit with Ctrl-C) / command (`:w`, `:q` refused if modified,
`:wq`, `:q!`) modes. State: `$0400-$0413` FB, `$0420-$043C` ED,
`EDNAME $0440`, `EDCMD $0480`, `FBNAMEBUF $04C0`; zero-page `$50/$52/$54`
for `EDSRC`/`EDDST`/`EDTXTPT`. TUI loops never call `W_MS`/`PAUSE`, so
the `KBD` producer cannot steal keys while browsing/editing.
`W_EDIT` refuses while `INCFLAG` ($0342) is set, and `INCLUDE` refuses
to nest on the same flag. Missing-file `EDIT` reports `?F` and does
not create the file.

Note: `DO`/`LOOP` as runtime words are W_DO/W_LOOP (the actual primitives);
the immediate compile-state words are W_DO_W/W_LOOP_W. The cross-compiler
emits `JSR W_DO` / `JSR W_LOOP` directly for compiled loops and never emits
JSR to W_DO_W/W_LOOP_W.

## Cross-compiler contract (subagent)

- Input: one or more `.fth` files, processed in command-line order.
- Output: 64tass assembly to stdout (redirected to `dict_generated.asm`).
  Headers chain to the previous header; the first generated header links to
  `DICT_END`. Ends with `GEN_END:` label. Also prints a word manifest to
  stderr (name, flags, body size, address placeholder) for DESIGN.md.
- Primitive symbol table: name -> label above. Unknown word at compile time
  is an error (exit nonzero, message to stderr).
- Control flow: IF/ELSE/THEN, BEGIN/UNTIL, DO/LOOP (I/J emitted as JSR W_I/W_J).
- `'` tick: compile literal push of the word's body address (label reference).
- Numbers: decimal by default; `HEX`/`DEC` in source switch the compiler's
  parse base (runtime BASE is only for the REPL).
- `VARIABLE name` -> header + body pushing data address + `.fill 2,0`.
- `CONSTANT name` -> header + body pushing the literal that precedes it.
- `CREATE name ... DOES> ... ;` -> header + stub (push data address, JSR body,
  RTS) + fixed 2-byte data field (`.fill 2,0`; there is no interim
  allocation syntax) + `DOES>` body.
- `IMMEDIATE` after `;` sets flag $40. Only control-flow words are immediate
  in practice; other immediate words are emitted but the runtime compiler
  executes them at compile time (cross-compiled immediate words other than
  control flow are NOT executed by the cross-compiler itself).
- Self-test: host-side `tests/test_crossforth.py` (unittest) covering
  header layout, literal encoding, branch fixups, DO/LOOP patching,
  VARIABLE/CREATE/DOES>, unknown-word error. Must fail on regressions.
