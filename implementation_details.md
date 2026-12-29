# Neo6502 Forth — Implementation Details

This document explains the threading model of the Forth system in
[`forth/forth.asm`](forth/forth.asm) (65C02 assembly, one contiguous image
loaded at `$0800`), and how assembly (primitive) words and Forth (colon)
words are implemented. Symbol names and assembly snippets refer to that file.

## 1. Threading model: direct-threaded code (DTC)

The system is **direct-threaded code**. There is no dispatch table and no
tagged-triples interpreter: a word's code-field address (CFA) *is* the
address of its body, and the inner interpreter jumps straight to it.

A word executes as a sequence of 16-bit execution tokens (xts). Each xt is
the address of a primitive routine or of a colon-definition body. The inner
interpreter fetches the next xt, advances the instruction pointer, and
jumps to it. Primitives that finish by jumping back to the inner
interpreter (`jmp NEXT`) are "threaded"; helpers that return with `rts`
are plain subroutines (see §9).

## 2. Dictionary entries

Every word has a header:

```
[link:2][len:1][name][cfa:2]
```

| Offset | Size | Contents |
|---|---|---|
| +0 | 2 bytes | Link: address of the previous header (`0` for the first word) |
| +2 | 1 byte | Length byte: bits 0–5 = name length, bit 6 (`$40`) = immediate, bit 7 (`$80`) = colon definition |
| +3 | *len* bytes | Name (upper-cased, at most 63 characters) |
| +3+len | 2 bytes | CFA: address of the word's body |

The static dictionary is built by a `DEFW` macro chain ending at
`LAST_WORD` / `DICT_END`; the runtime dictionary grows upward from
`DICT_END` toward `$8000`.

```asm
DEFW .macro pl, ln, cfa, nm
        .word \pl
        .byte \ln
        .text \nm
        .word \cfa
.endm

H_PLUS:    DEFW 0,             1,        W_PLUS,    "+"
H_MINUS:   DEFW H_PLUS,        1,        W_MINUS,   "-"
H_SEMI:    DEFW H_COLON,       1|$40,    W_SEMI,    ";"     ; immediate
```

`FIND` walks the link chain from `LAST`, compares names (masking the
length byte with `$3F`), and returns the CFA in `FCDL/FCDH` plus the raw
length byte in `FCTY`. The colon flag (`$80`) is metadata set by runtime
`:`; execution does not depend on it — a colon body is entered by jumping
to its CFA, which contains `jsr DOCOL` (see §4). The hand-written static
colon definitions (`KEYDEF`, `RDLDEF`, `SPAWNDEF`) do not set the flag.

## 3. State: zero page and stacks

Cells are 16-bit little-endian. The top of the data stack is mirrored in
zero page so primitives can operate on it without stack-pointer arithmetic.

| ZP address | Name | Purpose |
|---|---|---|
| `$00/$01` | `TOSL/TOSH` | Top of stack (mirrored) |
| `$02/$03` | `DSPL/DSPH` | Data-stack pointer (grows down from `$BFF0`) |
| `$04/$05` | `SVL/SVH` | Scratch value: `PUSH`/`POP` exchange value and `TOS` through `SV` |
| `$06/$07` | `RSPL/RSPH` | Forth return-stack pointer (grows up from `$0200`) |
| `$08` | `BASE` | Current number base |
| `$09` | `STATE` | `0` = interpret, `1` = compile |
| `$0A/$0B` | `WL/WH` (`JSRPL/JSRPH`) | DTC work register for `NEXT`, also the generic scratch pointer |
| `$0C/$0D` | `IPL/IPH` | Instruction pointer: address of the next xt cell |
| `$0E/$0F` | `HPTRL/HPTRH` | Dictionary-walk pointer used by `FIND` |
| `$01E` | `COMPFLG` | `1` while a colon definition is open; controls literal-tick compilation |
| `$022–$02C` | scheduler state | `FIRST_TASK`, `CUR_TASK`, `TMP_TASK`, `NOW`, `FWAKE`, `HAS_WAIT` |
| `$030/$031` | `TIBPTR/INOFF` | Input-buffer pointer and parse offset |
| `$0300/$0301` | `LASTL/LASTH` | Most recent dictionary header |
| `$0302/$0303` | `DPL/DPH` | Dictionary pointer (`HERE`) |

| Region | Use |
|---|---|
| `$0100–$01FF` | 6502 hardware stack only (SP starts at `$FF`, grows down) |
| `$0200–$02FF` | Forth return stack (`RETBASE`, grows up) |
| `$0500–$05FF` | TIB — text input buffer (`[len][chars]`) |
| `$060–$09F` | `NAMBUF` — word-parse buffer (63-char upper-case names) |
| `$0800–` | Code, then the static dictionary |
| `DICT_END` ↑ | Runtime dictionary (headers, colon bodies, TCBs) to `$8000` |
| `$8000–` | Editor text store (grows up) |
| `$BFF0` ↓ | Data stack (`DATASTK`, grows down) |

## 4. The inner interpreter: `NEXT`, `DOCOL`, `W_EXIT`

```asm
NEXT:
        lda     (IPL)               ; fetch low byte of xt at [IPL:IPH]
        sta     WL
        ldy     #1
        lda     (IPL),Y             ; fetch high byte
        sta     WH
        clc
        lda     IPL
        adc     #2                  ; IP += 2
        sta     IPL
        bcc     next_jmp
        inc     IPH
next_jmp:
        jmp     (WL)                ; jump directly to the xt
```

`WL` lives at `$0A` deliberately: `JMP ($xxFF)` has a classic page-boundary
bug on the 6502, and `$0A` avoids it.

A colon definition's CFA holds the 3-byte sequence `jsr DOCOL`. `DOCOL`
saves the caller's IP on the Forth return stack, then recovers the address
of the first threaded xt from the hardware stack:

```asm
DOCOL:
        lda     IPL                 ; save caller's IP on the Forth
        sta     SVL                 ; return stack (via RSPUSH)
        lda     IPH
        sta     SVH
        jsr     RSPUSH
        pla                         ; pull hardware return address
        clc                         ; (the byte after "jsr DOCOL" = first
        adc     #1                  ; threaded xt in the colon body)
        sta     IPL
        pla
        adc     #0
        sta     IPH
        jmp     NEXT
```

The body is a sequence of 2-byte xt cells ending with `.word W_EXIT`,
which pops the saved IP and continues threading:

```asm
W_EXIT:
        jsr     RSPOP               ; SV = caller's IP
        lda     SVL
        sta     IPL
        lda     SVH
        sta     IPH
        jmp     NEXT
```

Because only the IP is saved/restored, colon bodies are **suspension-safe**:
the cooperative scheduler saves `IPL` on a yield and resumes with
`jmp NEXT` at the next xt, so a colon word can `PAUSE`/`MS` mid-body.

## 5. Assembly words (primitives)

A primitive's CFA points directly at 6502 code. The routine works on
`TOS`/`SV` using the `rts`-style helpers `PUSH`/`POP`, then ends with
`jmp NEXT` so threading continues:

```asm
W_PLUS:            ; + ( a b -- a+b )
        jsr     POP                 ; SV = b, TOS = a
        clc
        lda     SVL
        adc     TOSL
        sta     SVL
        lda     SVH
        adc     TOSH
        sta     SVH
        lda     SVL
        sta     TOSL
        lda     SVH
        sta     TOSH
        jmp     NEXT

W_DUP:             ; DUP ( a -- a a )
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     PUSH
        jmp     NEXT
```

`PUSH`/`POP` are *not* dictionary words — they are internal subroutines
ending in `rts`, shared by data-stack primitives and scheduler context
restoration. `DOCOL`/`W_EXIT` instead use the return-stack helpers
`RSPUSH`/`RSPOP`. `PUSH` takes its value from `SV` (not `A`); `POP` moves
`TOS` into `SV` and the next cell into `TOS`.

Some primitives carry an **inline operand** immediately after the xt in
the thread, and advance `IP` past it before jumping to `NEXT`:

| Primitive | Stack effect | Operand after xt | Behaviour |
|---|---|---|---|
| `W_LIT` | `-- n` | 2-byte value | Push the value, `IP += 2` |
| `W_BRANCH` | `--` | 2-byte target | `IP := target` |
| `W_0BRANCH` | `( f -- )` | 2-byte target | Pop `f`; if `0`, `IP := target`, else skip the target cell |
| `W_DO_R` | `( limit index -- )` | — | Pop index, then limit; push limit, then index, on the return stack (index on top at `(RSPL)`) |
| `W_LOOP_R` | `( -- )` | — (consumed with the following cells) | Increment the index at `(RSPL)`. If it differs from the limit, fall through to the following `[W_BRANCH][target]` cells (`jmp NEXT`); if equal, pop the 4-byte frame, skip 4 bytes (the `W_BRANCH` xt and its target), and `jmp NEXT` |

## 6. Forth words (colon definitions)

A colon body is assembled from xt cells. Runtime definitions are created
by `W_COLON` (`:`): it writes a header with `len | $80`, emits
`jsr DOCOL` at the CFA, sets `STATE=1` and `COMPFLG=1`, and `DP` points
at the first threaded cell. The compiler appends xts with `COMPILE_WORD`;
numbers compile as `[W_LIT][value]`. `;` (`W_SEMI`) compiles `[W_EXIT]`
and clears both `STATE` and `COMPFLG`:

```asm
W_SEMI:            ; ;  (immediate, rts-style)
        lda     #<W_EXIT
        sta     SCR1
        lda     #>W_EXIT
        sta     SCR2
        jsr     COMPILE_WORD
        lda     #0
        sta     STATE
        stz     COMPFLG
        rts
```

Control-flow words are immediates that compile branch primitives and
patch targets in place. `IF` saves the `W_0BRANCH` xt-cell address in
`SV`, then pushes it with `RSPUSH` for the fixup stack. `ELSE` pops that
address, saves it in `SCR3/SCR4` across `COMPILE_WORD`, emits
`[W_BRANCH][placeholder]`, and patches the IF operand to the first ELSE
body instruction. It then computes the branch-cell address as `DP-4`
and pushes that for `THEN`. `THEN` pops the address and calls `PATCH_DP`,
which writes the current `DP` into the operand at `SCRPT+2`:

| Source | Compiled thread |
|---|---|
| `42` (number) | `[W_LIT][42]` |
| `DUP` (word) | `[W_DUP]` |
| `IF … THEN` | `[W_0BRANCH][target]` |
| `IF … ELSE … THEN` | `[W_0BRANCH][else] … [W_BRANCH][end]` |
| `BEGIN … UNTIL` | `… [W_0BRANCH][begin]` (target compiled directly, no patch) |
| `DO … LOOP` | `[W_DO_R] … [W_LOOP_R][W_BRANCH][do]` |

### Compiler state and interpret/compile windows

`STATE` and `COMPFLG` (`$01E`) are separate: `STATE` selects the current
interpret/compile mode, while `COMPFLG` records that a colon definition is
open. `W_COLON` sets both to 1; `W_SEMI` clears both. The INCLUDE
truncation rollback also clears them when it discards a partial definition.

`[` is immediate and sets `STATE=0`; `]` is non-immediate and sets
`STATE=1`. Neither changes `COMPFLG`. This makes `[ ' NAME ]` useful inside
a definition: `'` executes in the temporary interpretive window, but since
`COMPFLG` is still 1 it compiles `[W_LIT][xt]` into the body. At top level
(`COMPFLG=0`), `'` simply pushes the xt. A bare `'` compiled into a body is
not a repeatable literal-tick idiom; use `[ ' NAME ]`. As a rough edge,
`]` at top level sets `STATE=1` without an open definition and is not a
safe standalone command.

Static colon definitions are hand-written in exactly the same layout:

```asm
; KEY ( -- c ): cooperative blocking key read.
; Polls KEY?; while it returns 0, DROP the zero and PAUSE until a key
; arrives. Replaces the old native blocking W_KEY, which froze the CPU.
KEYDEF:
        .byte $20, <DOCOL, >DOCOL    ; CFA: jsr DOCOL
KEYLOOP:
        .word W_KEYQ                 ; KEY? -> c (0 = no key)
        .word W_DUP                  ; c c
        .word W_0BRANCH              ; pop one c; c == 0 -> KEYPause
        .word KEYPause
KEYGET:                              ; c != 0: [c]
        .word W_EXIT                 ; return c
KEYPause:                            ; c == 0: [0]
        .word W_DROP                 ; --
        .word W_PAUSE                ; yield; resume at the next cell
        .word W_BRANCH
        .word KEYLOOP
```

## 7. Special CFA forms: `VARIABLE` and `CONST`

These words create a header whose code field is a `jsr` to a small
routine that recovers the address of the data following the `jsr` from
the hardware stack, exactly like `DOCOL` does for the IP:

```asm
DOVAR:             ; code field of a VARIABLE
        pla                         ; first data byte after the "jsr DOVAR"
        clc
        adc     #1
        sta     SVL
        pla
        adc     #0
        sta     SVH
        jsr     PUSH                ; push address of the 2-byte cell
        jmp     NEXT
```

| Word | CFA | Following bytes | Execution pushes |
|---|---|---|---|
| `VARIABLE name` | `jsr DOVAR` | 2 zero bytes | Address of the cell (`@`/`!` access it) |
| `value CONST name` | `jsr DOCONST` | 2-byte value | The stored constant value |

## 8. Interpreter and compiler dispatch

`EXEC_LINE` reads the TIB one token at a time (`WORD` parses into
`NAMBUF`), looks it up with `FIND`, and dispatches on `STATE`:

| Situation | Action |
|---|---|
| Interpret (`STATE=0`), word found, not immediate | Execute the CFA via `EXEC_XT` |
| Interpret, word found, immediate (bit 6) | Skip (no-op at interpret level) |
| Interpret, number | `PUSH` the value |
| Compile (`STATE≠0`), word found, immediate | Execute it now via `EXEC_INDIRECT` |
| Compile, word found, not immediate | Compile its xt (`COMPILE_WORD`) |
| Compile, number | Compile `[W_LIT][value]` |
| Neither word nor number | Print `?E`, skip the token |

`."` and `S"` are intercepted in `EXEC_LINE` *before* `FIND`, because
they must work in both modes and their runtime forms read the input
stream rather than a compiled body.

## 9. Two execution worlds, and the bridges

Threaded words end in `jmp NEXT` and can only be entered through the
threading machinery. `rts`-style kernel helpers (`PUSH`/`POP`, `WORD`,
`FIND`, `NUMBER`, the `ED_*` editor callbacks) and compile-time immediates
end in `rts` and are `jsr`-callable. Two bridges connect the worlds:

```asm
EXEC_XT:                   ; run the xt in SVL/SVH, rts back to caller
        lda     SVL
        sta     XTSL
        lda     SVH
        sta     XTSL+1
        lda     #<TRAMPOLINE
        sta     IPL
        lda     #>TRAMPOLINE
        sta     IPH
        jmp     NEXT                ; W_RETURN's rts comes back here

TRAMPOLINE:
XTSL:   .word 0                     ; cell 0: the xt to execute
        .word W_RETURN              ; cell 1: return-to-caller primitive

W_RETURN:
        rts                         ; back to EXEC_XT's caller
```

```asm
EXEC_INDIRECT:             ; jump to the routine in JSRPL/JSRPH
        jmp     (JSRPL)             ; its rts returns to our caller
```

## 10. Cooperative scheduler and task contexts

Scheduling is cooperative: there is no preemptive interrupt. A task yields
through `PAUSE` or `MS`; the scheduler then runs inside `W_MS` and selects
the first ready task in the priority-sorted TCB list. The boot task uses
the static `MAIN_TCB`; dynamically created tasks use runtime dictionary
space.

`PAUSE` pushes a dummy zero and falls through to `W_MS`. `MS n` consumes
`n`, sets `TCB_WAKE = now + n`, saves the current instruction pointer on
the Forth return stack, and saves `RSP`/`DSP` in the current TCB. The
scheduler checks time readiness with wrap-safe `(now - wake_at)` and
semaphore readiness (`TCB_SEM == 0` or the referenced cell nonzero). If no
task is ready, it sleeps until the earliest future wake time, or re-polls
when all tasks are semaphore-blocked.

`load_context` restores `DSP`, the cached `TOS` with `POP`, `RSP`, and the
saved IP with `RSPOP`, then enters `NEXT`. Thus a suspended colon body
resumes at the next threaded xt, with its data-stack depth preserved across
the yield.

Each task has a 108-byte TCB (`TCB_SIZE`). Its fixed fields are:

| Offset | Field | Meaning |
|---|---|---|
| +0 | `TCB_WAKE` | wake time in milliseconds |
| +2 | `TCB_SEM` | semaphore address, or zero |
| +4 | `TCB_NEXT` | next TCB in the priority list |
| +6 | `TCB_PRIO` | priority; lower numeric values run first |
| +8 | `TCB_DSP` | saved data-stack pointer |
| +10 | `TCB_RSP` | saved return-stack pointer |

`TCB_DS_BOT=12` and `TCB_RS_BOT=76` delimit the task's data- and
return-stack areas within the block.

`CREATE_TASK ( xt -- task_addr )` allocates the TCB at `DP`, advances `DP`
by 108 bytes, and appends a four-byte trampoline `[xt][W_TASK_HALT]`.
It initializes wake/semaphore/next to zero and priority to 10, and sets
up a dummy data-stack cell. `ADD_TASK` inserts the TCB into the
priority-sorted list.

The initial return-stack entry is intentional: the trampoline address is
stored at `task+78`, and `TCB_RSP` starts at `task+78`. The first
`load_context` `RSPOP` consumes that address, leaving `RSP` at `task+76`;
the first subsequent `RSPUSH` reuses `task+78`. This makes the initial
trampoline execute `[xt][W_TASK_HALT]`. When the task body exits,
`W_TASK_HALT` unlinks the TCB and yields so another task can run.

## 11. Stack conventions

| Stack | Pointer | Growth | Used for |
|---|---|---|---|
| Data stack | `DSP` (`$02/$03`), top mirrored in `TOS` (`$00/$01`) | Down from `$BFF0` | Values, addresses, xts |
| Forth return stack | `RSP` (`$06/$07`) | Up from `$0200` | Caller IPs (`DOCOL`/`W_EXIT`), `>R`/`R>`, `DO…LOOP` frames |
| Hardware stack | `SP` | Down through `$0100–$01FF` | 6502 `jsr`/`rts` returns only |

`DO…LOOP` pushes a frame (limit, then index) on the return stack;
`I` reads the index; `W_LOOP_R` increments and compares it.

## 12. Worked examples

A minimal pre-built colon body (self-test fixture `T6DEF`, `: … 5 3 + …`):

```asm
T6DEF:
        .byte $20, <DOCOL, >DOCOL    ; CFA: jsr DOCOL
        .word W_LIT
        .word 5
        .word W_LIT
        .word 3
        .word W_PLUS
        .word W_EXIT
```

`SPAWN` (`xt prio -- task_addr`) is a static colon definition wrapping
`CREATE_TASK` + `PRIO!` + `ADD_TASK`:

```asm
SPAWNDEF:
        .byte $20, <DOCOL, >DOCOL
        .word W_SWAP
        .word W_CREATE_TASK
        .word W_DUP
        .word W_TO_R
        .word W_PRIO_SET
        .word W_FROM_R
        .word W_DUP
        .word W_ADD_TASK
        .word W_EXIT
```

## 13. Notes and limitations

- 16-bit cells only; no double-number arithmetic.
- No tagged triples, no dispatch table — the xt *is* the code address.
- `!`, `C!`, `PRIO!`, `SEM!` are ANS-ordered: value deeper, address on top.
- `DO…LOOP` has no `+LOOP` or `LEAVE`; `'` returns an xt at top level, but
  there is no `[']`/`POSTPONE`.
- Names are upper-cased and limited to 63 characters.
- The scheduler is cooperative: tasks yield through `PAUSE`/`MS` (and the
  internal task-halt path), resume through `NEXT`, so colon definitions
  stay suspension-safe.

## Verification

Build and run the headless self-test (assembles with `-D TESTBOOT=1` and
requires the `FORTH SELF-TEST: PASS` banner):

```
cd forth
./test.sh
```
