# forth-subr: subroutine-threaded Forth for Neo6502

Fresh, minimal Forth for the Neo6502 (64K RAM), built to the
cooperative-multitasking specification in
`/home/martin/src/ai/forth_cooperative_multitasking_specification.md`.
The older direct-threaded system at `../forth/` is untouched and is
kept only as a reference.

## Execution model

Subroutine threading: a colon body is native 6502 code. Each word in
the body is a `JSR` to that word's code address; `;` emits `RTS`.
The hardware stack is the return stack, so there is no IP, no NEXT,
and no Forth return stack. Colon definitions are compiled by a
runtime compiler (`runtime.asm`, `W_COLON`/`W_SEMI` and friends)
and, identically, by the host cross-compiler (`crossforth.py`),
which emits 64tass assembly plus a word manifest. The cross-compiler
builds the dictionary once at image build time; `GEN_END`/`GEN_LAST`
markers let the boot code set `DP`/`LAST`.

Only time-critical words are assembly: the stack engine
(`PUSH`/`POP`, TOS cached in zero page), arithmetic, memory
access, I/O, `GET_MS`, the branch/DO/LOOP primitives, the
scheduler (`W_MS`), the compiler, and file primitives. Everything
else is colon Forth in `lib/*.fth` (`core`, `io`, `sched`,
`repl`, `fileio`).

## Data stack

`DSPL`/`DSPH` point at the topmost element *stored in memory*;
`TOSL`/`TOSH` cache the top of stack. `PUSH` stores the old TOS at
`DSP-2` and loads SV into TOS; `POP` is the inverse. Data stacks
live inside TCBs, never in a global region.

## DO..LOOP

The `( limit index -- )` pair stays on the data stack; `W_LOOP`
increments TOS (the index) and compares against `(DSPL)` (the
limit). `W_DO` records DSPL (the limit cell) in a per-task loop
frame: depth byte at `task+55`, up to 8 frames of 2 bytes at
`task+58..+73`. `W_I` pushes TOS when DSPL still equals the frame's
DSPL, otherwise the cell at `frame-2` (stored by the first push and
never overwritten). `W_J` reads the second frame's `D0-2` cell.
Loop bodies must leave the data stack balanced with respect to the
limit/index pair. Frames are per-task, so a task may yield inside a
loop; `W_LOOP` pops the frame only when the loop exits.

## Scheduler

`W_MS (n --)`: `wake_at = now + n` (100 Hz kernel timer). `n` must
be PUSHed (as `PAUSE`'s literal 0 is): the save stores DSP
pointing at the element below TOS and resume POPs it back, so a
hand-set TOS drifts DSP by +2 per yield. `W_MS` then copies the
whole hardware-stack segment `SP+1..$01FF` into the task's
RS_bottom (+76..+107, byte count at +75) and resets SP to $FF --
saving only the top return address interleaved frames when a
task yielded from inside a colon word, so the resuming task's
next RTS would pop the *other* task's frame. Then it scans
`FIRST_TASK` in priority order (lower number = higher priority).
The first task that is time-eligible (`now - wake_at` carry set)
and semaphore-ready (semaphore pointer 0 = always ready, else the
byte it points to is != 0) is dispatched;
otherwise track the minimum `wake_at` (including the skipped
yielding task's own, so a ready `PAUSE` is redispatched instead of
sleeping until a peer's wake) and busy-wait until it passes, then
rescan. A yielding task is skipped once on the first scan pass
(the pause-yield rule), so `PAUSE` (`0 MS`) yields to a peer
instead of immediately re-dispatching itself. Resume restores
the RS_bottom segment into $0100..$01FF and RTSes.

First dispatch uses a sentinel byte at `TCB+74` ($FF): the primed
xt in the data-stack cell at `+56` becomes `TASK_XT`, and the
primed RS segment (`TASK_ENTRY-1`, count 2) makes the restore+RTS
enter `TASK_ENTRY`. `TASK_EXIT` unlinks the TCB and yields
forever; a spawned colon body must end with it, or a plain `;`
re-enters the body. `W_TCB_INIT` returns the task address on TOS;
the colon `CREATE_TASK` in `lib/sched.fth` depends on this.

The REPL is a colon-word task (`G_REPL` in `lib/repl.fth`): boot
primes `MAIN_TCB` with its xt, points `TCB+2` at `D_UNREAD`, and
demotes its priority to 100 (`REPL_PRIO`), so spawned tasks
(default 10) run first and the REPL resumes when they yield or
sleep. Its `PAUSE` is gated by the `UNREAD` semaphore, so the REPL
is inactive until the prio-1 `KBD` producer buffers a character in
the `$0680` input ring; `FWAKE` is seeded `$FFFF` and
semaphore-blocked tasks do not fold their `wake_at`, so a gated
REPL cannot force a busy rescan while a peer sleeps.
`ADD_TASK`'s insert loop is stack-balanced (exactly `( task )`
at the splice); an earlier version leaked a cell per pass and
wrote `task->next` through a junk address.

## Verified

- `./test.sh` (TESTBOOT=1 headless self-test, T01–T25 including T22/T23
  FILES/EDIT helper round-trips, T24 `INCLUDE` compiles definitions
  (junk line + trailing newline, mirrors `LIVE.TXT`), and T25 the
  INCLUDE line-copy terminator predicate in isolation): PASS.
  `st_pass` is gated on `TESTFAIL == 0` and `test.sh` rejects any
  `!NN` failure marker, so a green banner means every check passed.
  DO/LOOP with `I`, priority order, the semaphore gate, T15: the
  low-priority (100) main task resumes with its data stack intact
  after a higher-priority spawned task yields from inside a
  subroutine, T16: a Forth task spawned via `SPAWN-PRIO` from
  an interpreted line, T17: the exact REPL line
  `: t1 begin 1 . 5000 ms 0 until ;` compiles through
  `EXEC_LINE` and a finite `BEGIN..UNTIL`/`MS` sibling executes
  with the data stack intact, T18: `WORDS` leaves
  STATE/NUMPEND/LAST/DP/DSP/BASE unchanged and the exact line
  still compiles afterwards, T19: the input-ring semaphore gate
  (`IN-PUT` bumps `UNREAD`, a task gated on `D_UNREAD` stays
  blocked at 0 and runs at 1, `IN-GET` returns the byte), T20/T21:
  `REPL-CHAR` stores at `$0501+TIBLEN` and increments `TIBLEN`,
  including across a `PAUSE`): PASS, exits via system reset under
  `exitonreset`.
- `python3 -m unittest discover -s tests` (cross-compiler unit
  tests): 36 pass.
- Image sizes (64tass `Data:`): TESTBOOT build 18708 bytes
  (`$0800-$5113`); production build 14535 bytes (`$0800-$40c6`). The old
  direct-threaded system built with TESTBOOT=1 is 26072 bytes.
  No timing benchmark was run; both self-tests pass headless
  within the 15-second `timeout` used by `test.sh`.
- Live graphical REPL (Dec 31 2026): `INCLUDE LIVE.TXT` then
  `5 SQ .` → `25`; `FILES` two-pane listing with preview, `j`
  navigation and `Q` return to prompt; `EDIT ONLY.TXT` insert
  mode, `:w` (host file updated, LF preserved) and `:q`. `W_FOPEN`
  and `file_xfer` now pop their final operand so the file
  primitives are stack-clean; `W_NUMBER` sets `NUMOK` so unknown
  words no longer push a spurious 0 that corrupted `INCLUDE`'s
  `src` pointer.

See `INTERFACE.md` for the authoritative zero-page map, TCB layout,
and primitive contracts, and `MEMORY_MAP.md` for the address map.
