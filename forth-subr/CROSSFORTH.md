# CROSSFORTH.md — design of the forth-subr cross-compiler and library

`crossforth.py` is the host-side (Python 3) cross-compiler for the
subroutine-threaded Neo6502 Forth. It reads `.fth` sources in
command-line order and emits 64tass assembly for the *generated dictionary*
to stdout (`dict_generated.asm`, `.include`d by `main.asm` after
`runtime.asm`); a word manifest goes to stderr. `INTERFACE.md` is the
authoritative contract; this document records the grammar, codegen rules,
control-flow patching and the decisions made where the contract was
ambiguous.

## Usage

```sh
python3 crossforth.py lib/core.fth lib/io.fth lib/sched.fth lib/repl.fth lib/fileio.fth \
    > dict_generated.asm        # manifest on stderr
```

Library compile order matters: `core -> io -> sched -> repl -> fileio`. Later files
may call words defined earlier; forward references across files (or within a
file) are **not** resolved — the only forward reference allowed is a
definition referencing *itself* (recursion).

## Grammar

```
file        ::= token*
token       ::= comment | number | word
comment     ::= "(" (any chars, nestable) ")" | "\" to end of line
number      ::= ["+"|"-"] digits-in-current-base | "$" hex-digits
                (a bare sign is NOT a number: "-" stays the MINUS primitive)
word        ::= any other non-whitespace run (case-sensitive lookup)

top-level   ::= ":" name def-body ";" ["IMMEDIATE"]
              | "VARIABLE" name
              | number "CONSTANT" name
              | "CREATE" name "DOES>" def-body ";"
              | "HEX" | "DEC"
def-body    ::= token*            (compiled into the body)
```

* Numbers: decimal by default; a `HEX`/`DEC` token anywhere in the source
  switches the compiler's parse base for subsequent numbers (the runtime
  `BASE` at $0C is only for the REPL). `$`-prefixed literals are always hex.
  In HEX mode a word that looks like a hex number (`BEEF`) becomes a
  literal — library names avoid that.
* `HEX`/`DEC` tokens are *always* compile-time base directives and are never
  emitted as calls, even though `lib/io.fth` defines runtime `HEX`/`DEC`
  colon words for the REPL. A colon body therefore cannot call the runtime
  HEX/DEC words (documented limitation).
* Comments: `( ... )` nests; `\` runs to end of line. Stack-effect comments
  like `( addr count -- )` are ordinary comments.
* Unknown word at compile time (inside a body, at top level, or as a `'`
  target): error on stderr, exit nonzero.

## Codegen rules

### Headers

`[link:2][len:1][name][cfa:2]` exactly as in INTERFACE.md (no NUL after the
name; `len` bits 0-5 = name length 1..63, bit 6 `$40` = immediate, bit 7
`$80` = colon). Labels: `H_<NAME>` header, `G_<NAME>` body entry (the CFA),
`D_<NAME>` data field, `G_<NAME>_B` a CREATE's DOES> body. Names are
upper-cased for labels and every non-alphanumeric character becomes `_`
(`EMPTY?` -> `G_EMPTY_`). Distinct names can collide after sanitising
(`A-B` vs `A_B`); the library avoids such names.

The first generated header links to `DICT_END`; each later header links to
the previous header's label. All headers are emitted *before* any body, so
the `IMMEDIATE` flag (only known after `;`) is already baked into the length
byte. The output ends with:

```
GEN_END:                      ; boot sets DP = GEN_END
GEN_LAST: .word H_<LAST>      ; boot loads LAST from this cell
                              ; (.word DICT_END when no generated headers)
```

### Literal pushes

Both numeric literals and `'`-ticks emit the canonical sequence (11 bytes):

```
lda     #<n
sta     SVL
lda     #>n
sta     SVH
jsr     PUSH
```

`n` is always the **full** 16-bit value (masked at parse time, e.g. `-5`
-> 65531): 64tass's `#<`/`#>` extract the bytes from the operand itself,
so emitting pre-split bytes (`#<1`/`#>5` for `$0501`) silently assembles
`$0001`. The unit tests pin the full-value form.

For `' word`, `#<n`/`#>n` are `#<label`/`#>label` of the target's body
(primitive `W_*` label or generated `G_*` label); 64tass resolves them at
assembly time, so no address bookkeeping is needed anywhere in the
compiler.

### Ordinary words

Every non-control-flow word compiles to `jsr <label>` (3 bytes): `W_*` for
primitives, `G_*` for defined words. Primitive lookup is exact-match first,
then case-insensitive (`MS` and `ms` both reach `W_MS`; symbol primitives
like `+` match exactly). Bodies end with `rts` (appended by `;` /
definition-word emission).

### Definition words

* `VARIABLE name` — header + stub pushing the data-field address +
  `.fill 2,0` data field after the body (INTERFACE.md layout).
* `n CONSTANT name` — header + stub pushing the literal `n` (the literal
  must directly precede `CONSTANT` at top level; it is consumed by the
  definition, not compiled anywhere else).
* `CREATE name DOES> ... ;` — header + stub (`push data address`, `jsr` the
  DOES> body, `rts`) + fixed 2-byte data field (`.fill 2,0`; INTERFACE.md
  picks the simplest layout — no interim ALLOT syntax) + the DOES> body.
* `; IMMEDIATE` — ORs `$40` into the just-closed header's length byte.
  `IMMEDIATE` anywhere else is an error.
* `: name` rejects reserved compiler words (`IF`, `VARIABLE`, `DO`, ...) and
  duplicate definitions. A definition may reference itself (recursion):
  `.POS` uses this for its digit recursion.

### Control flow (patching)

No offset tracking is used: every branch target is a unique assembler label
(`L<n>` landing points, `B<n>` loop starts) emitted as a `.word <label>`
cell right after the branch JSR, so 64tass patches absolute addresses in
its two passes.

* `IF` — `jsr W_0BRANCH16` + `.word L1`; `L1` is emitted at the end of the
  true branch (or at `ELSE`, see below).
* `ELSE` — emits `jsr W_BRANCH16` + `.word L2` (patched at `THEN`) **first**,
  then the label `L1:` — the IF-false landing point is the first byte of the
  false branch, *after* the skip branch. (Emitting `L1:` before the
  BRANCH16 would make a false condition skip the false branch itself; this
  was caught by the unit tests during development.)
* `THEN` — emits the pending landing label.
* `BEGIN` — emits label `B1:` and pushes it on a per-definition fixup stack.
* `UNTIL` — `jsr W_0BRANCH16` + `.word B1` (back to the loop start).
  UNTIL's semantics here are the standard ones: 0BRANCH jumps *back* while
  the flag is 0, so the loop repeats while false and exits when true.
* `DO` — `jsr W_DO` + `.word B1`, then label `B1:` marks the first byte of
  the loop body. `LOOP` — `jsr W_LOOP` + `.word B1` (the same body start).
  `I`/`J` compile to `jsr W_I`/`jsr W_J`. The compiler never emits JSRs to
  `W_DO_W`/`W_LOOP_W` (those are runtime-compiler names only).
* Mismatched nesting is a compile error (unclosed IF/BEGIN/DO at `;`,
  `ELSE`/`THEN`/`UNTIL`/`LOOP` without a match). `UNTIL` requires the
  innermost open fixup to be its `BEGIN` (close any IF/DO first).

Stack-effect assumption for loops: `W_DO` is a marker, so DO's
`( limit index -- )` pair stays on the data stack and `W_LOOP` finds it
at TOS/NOS — **loop bodies must therefore leave the data stack balanced**
with respect to the limit/index pair (use `I`/`J` copies and consume
them before `LOOP`). `W_DO` records DSPL (the limit cell) in a per-task
loop frame (TCB +55 depth byte, frames at +58..+73, max 8 nested);
`W_I`/`W_J` read the index from that frame (TOS when DSPL still equals
the frame's DSPL, otherwise the cell at frame-D0-2, which the first
push stores and never overwrites), so `I`/`J` work with temporaries
above the pair, e.g. `SI @ I + SI !`.

## Library overview

* `lib/core.fth` — `NEG?`, `C+`. (`0=` is a native primitive in `runtime.asm`;
  `1+`/`1-`/`2*` are deliberately
  NOT defined: `1+` and `1-` sanitise to the same label `G_1_`.)
* `lib/io.fth` — `.POS` (recursive unsigned decimal), `.` (signed), `TYPE`,
  `SPACE`, `CR`, runtime `HEX`/`DEC` (poke `BASE` at $0C via `$`-literals),
  `HERE`/`LAST`/`ALLOT` (zero-page `DPL`/`DPH` at $10, `LAST` at $12),
  `WORDS` (chain walk from `LAST`, name length = len byte mod 64 via
  `64 /MOD DROP`), `EMPTY?` (KEY? inverted).
* `lib/sched.fth` — `PAUSE` (`0 ms`; upper-case per header convention),
  `CREATE_TASK` (`HERE 108 ALLOT SWAP TCB_INIT`), `ADD_TASK`
  (priority-sorted insert into the `FIRST_TASK` list; the loop is
  stack-balanced, leaving exactly `( task )` at the splice), `SPAWN`
  (`CREATE_TASK DUP ADD_TASK`), `SPAWN-PRIO` (`xt prio` — parks the
  prio in stash `$0330`, `CREATE_TASK`, `PRIO!`, then `ADD_TASK`).
  Finite spawned bodies end with the `TASK_EXIT` primitive.
* `lib/repl.fth` — the REPL as colon words: `UNREAD` (semaphore cell),
  input ring `IN-PUT`/`IN-GET`/`IN-WRAP` at `$0680`, `KBD` (prio-1
  producer: `KEY?` poll -> `KEY` fetch -> normalise -> ring),
  `REPL-CHAR`/`REPL-BS` (TIB echo/edit), and `REPL` (prompt + PAUSE-gated
  one-char loop; CR -> `EXEC_LINE`). Boot primes `MAIN_TCB` with `G_REPL`
  and `TCB+2 := D_UNREAD`; T19–T21 pin the gate and TIB behaviour.
* `lib/fileio.fth` — best-effort `SAVE`/`LOAD`/`INCLUDE` built only from
  `FOPEN`/`FCLOSE`/`FREAD`/`FWRITE`; assumptions and dangers are documented
  in the file header (see below).

## Contract ambiguities resolved (with rationale)

1. **`TCB_INIT` leaves `task_addr` on TOS.** INTERFACE.md shows
   `( task_addr xt -- )` with no output cell, but `CREATE_TASK`/`SPAWN`
   would be useless without the task address, and the older system's
   `CREATE_TASK` (`( xt -- task_addr )`) returned it. `CREATE_TASK` is
   written as `HERE 108 ALLOT SWAP TCB_INIT` and relies on this. Resolved:
   `W_TCB_INIT` pushes the task address back on TOS (`runtime.asm`).
2. **`W_DO`/`W_LOOP` skip their `.word` cells.** The generated bodies place
   a 2-byte target cell directly after `jsr W_DO` / `jsr W_LOOP` (and after
   `jsr W_0BRANCH16`/`W_BRANCH16`); since JSR returns *into* that cell, the
   runtime branch/loop routines must skip it (pop the return address, add 2)
   when they do not branch — the same convention the INTERFACE wording
   "otherwise skip it" implies for 0BRANCH16. Resolved: all four routines
   pop the return address and skip/patch the `.word` cell (`runtime.asm`).
3. **First generated header links to `DICT_END`, which (with `main.asm`
   including the files back to back) is the first generated header itself —
   a self-link.** `WORDS`' walk terminates on `next == 0` *or* `next >= cur`
   (unsigned), which handles the self-link, the static chain's 0 terminator
   and garbage forward links. FIND-side walkers in the runtime should treat
   the link equal to `DICT_END` as end-of-chain.
4. **`pause` vs `PAUSE`.** INTERFACE.md writes `: pause 0 ms ;`; headers are
   upper-case, so the word is defined as `PAUSE` (lookup is
   case-insensitive for primitives, but dictionary names are matched
   case-sensitively and upper-case by convention).
5. **`HEX`/`DEC` duality.** The tokens are compiler base directives; the
   io.fth colon words of the same name serve the REPL. Defining them is
   allowed (they are not in the reserved set) because the `:` name position
   is consumed before directive handling.
6. **Number lexing.** `-5` is one literal, `-` alone is MINUS. A token is a
   number only if it fully parses in the current base (this also keeps `C!`,
   `BEEF`-style names safe in DEC mode; in HEX mode hex-looking names become
   literals — library names avoid that).
7. **CREATE data field size** is fixed 2 bytes (`.fill 2,0`), per
   INTERFACE.md's "Simplest" option.
8. **`WORDS` stash cells** `$0332`/`$0334`, `ADD_TASK` stashes `$0330`/
   `$0332`/`$0334`, INCLUDE stashes `$0336`/`$0338`/`$033A` — all in the
   `$0300` "absolute variables / stashes" region. They are scratch: not
   valid across nested uses of the same word.

## fileio.fth limitations (best-effort by design)

* `FOPEN ( addr channel mode -- )` takes the `[len][name]` pointer; the
  filename is parsed with `WORD` into NAMBUF ($60) and channel 1 is used
  (the old system's `FCHAN`). Kernel errors are not exposed by the primitive
  set, so failures are silent.
* `SAVE` writes `[DP:2][LAST:2]` (at scratch $0600) followed by the image
  bytes `$0800..DP` — the contract's "dictionary bytes from $0800". `LOAD`
  restores DP/LAST from the header and reads the payload into `$0800`: this
  overwrites the live code *and* the data stacks/TCBs below DP with their
  SAVE-time contents, so LOAD is only safe where surviving it does not
  matter (documented in the file).
* `INCLUDE` reads the whole file into `$0700`, then interprets line-by-line
  (CR/LF split, CRLF counted once): each line is copied into TIB ($0500) as
  `[len][chars]` with `TIBLEN`/`INOFF` set, and words are run through
  `WORD`/`FIND`/`EXECUTE`/`NUMBER`. Lines over 250 chars truncate; a NUL
  acts as a separator; a 64-word countdown ($033A) guards against a `WORD`
  that fails to advance `INOFF`. Assumes `WORD` parses from TIB/`INOFF` and
  that `EXECUTE` jsrs the xt (valid for primitives *and* colon bodies — both
  end in RTS under subroutine threading).
* INCLUDE cannot nest (fixed stashes, no re-entrance guard available).

## Tests

`tests/test_crossforth.py` (unittest, host-side): header layout/chaining,
literal encoding (incl. negative and `$`-hex), `'` ticks, IF/THEN,
IF/ELSE/THEN landing order, BEGIN/UNTIL, DO/LOOP body-start patching, I/J,
VARIABLE/CONSTANT/CREATE+DOES>, IMMEDIATE flag, unknown-word/malformed
errors, and an end-to-end 64tass assemble-check of all five libraries
(`core`, `io`, `sched`, `repl`, `fileio`) against `tests/stub.asm`
(skipped when 64tass is absent). Run:

```sh
python3 -m unittest discover -s tests
```