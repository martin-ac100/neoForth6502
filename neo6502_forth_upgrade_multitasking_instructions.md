# Neo6502 Forth: Optimization, Bug Fixes & Cooperative Multitasking Guide

This document provides step-by-step instructions for upgrading `forth.asm` (assembled with `64tass --mw65c02 --nostart`) to a fast, clean **Direct Threaded Code (DTC)** Forth VM and implementing the priority-based cooperative multitasking system defined in `forth_cooperative_multitasking_specification.md`.

Execute these phases in order. After **each** phase, run `./test.sh` and confirm `PASS: Forth boot self-test passed` before proceeding.

---

## Phase 1: Fix Critical Bugs & Relocate Page-1 Variables

Before refactoring the inner interpreter, fix the following confirmed bugs in `forth.asm`:

1. **Relocate Page-1 Variables (`$0100–$010D`):**
   - **Issue:** `LASTL`, `LASTH`, `DPL`, `DPH`, `FCDL`, `FCDH`, `FCTY`, `FNDOK`, `NUMOK`, `TIBLEN`, `TIBLO`, `TIBHI`, `ERRFLG`, and `TESTFAIL` currently reside in `$0100–$010D`, colliding with the 6502 hardware stack.
   - **Fix:** Move all of these variables to `$0300–$030D`. Reserve `$0100–$01FF` exclusively for the 6502 hardware stack.

2. **Fix `W_MUL` (`*`):**
   - **Issue:** `m16_loop` tests bit 0 of `SVL` (`and #1`) and then shifts `SVL` *left* (`asl SVL`), causing bit 0 to become `0` permanently after the first iteration.
   - **Fix:** Shift the multiplier right (`lsr SVH / ror SVL`) and the multiplicand left (`asl TOSL / rol TOSH`), or copy `SV`/`TOS` into `SCR1..SCR4` and call `MUL16`, then copy `SCR5/SCR6` into `TOSL/TOSH`.

3. **Fix `W_STORE` (`!`) and `W_CSTORE` (`C!`):**
   - **Issue:** Both words take `( addr val -- )` (2 cells) but only call `POP` once, leaking a cell on the Data Stack.
   - **Fix:** Pop `val` (or `addr`) with `jsr POP`, perform the store, and finish with `jmp POP` so both cells are consumed.

4. **Fix `W_OVER` and `W_NIP`:**
   - **Issue:** `TOS` is cached in `$00/$01` and NOS is at `(DSPL)+0`. `W_OVER` uses `ldy #2`, which fetches the 3rd stack item instead of NOS. `W_NIP` loads `(DSPL)+2` into `SV` and discards it.
   - **Fix:** Change `W_OVER` to `ldy #0`. In `W_NIP`, simply increment `DSPL/DSPH` by 2 and return.

5. **Fix `W_DOT` (`.`) and `W_UDOT` (`U.`):**
   - **Issue:** `W_DOT` negates negative values without printing `'-'`. `W_UDOT` uses `ora #'A'` (`$41`) for hex letters, which corrupts odd digits (e.g., `1 | $41 = 'A'` instead of `'B'`).
   - **Fix:** In `W_DOT`, emit `'-'` via `WriteCharacter` before calling `W_NEGATE`. In `W_UDOT`, replace `ora #'A'` with `clc / adc #'A'` (after `sec / sbc #10`).

6. **Fix `W_ELSE`:**
   - **Issue:** Missing `sec` before `lda DPL / sbc #3`.
   - **Fix:** Add `sec` immediately before `lda DPL`.

7. **Fix `W_EDIT` and `ED_RUN`:**
   - **Issue:** `W_EDIT` stores `1` into both `EDLCNT` and `EDLCNT+1` (making line count `$0101` = 257). `ED_RUN` never sets `EDLINENO` before calling `ED_FINDLINE`, and its `cmp EDLCNT / bcs edr_done` exits before running the last line.
   - **Fix:** Store `0` into `EDLCNT+1` in `W_EDIT` (and T12). In `ED_RUN`, store `EDIDX` into `EDLINENO` and `0` into `EDLINENO+1` before `jsr ED_FINDLINE`, and exit only when `EDIDX > EDLCNT`.

8. **Verify:** Add self-tests for `*`, `OVER`, `!` stack depth, negative `.`, and hex `U.`. Run `./test.sh`.

---

## Phase 2: Refactor to Direct Threaded Code (DTC)

Replace the slow 3-byte tagged-triple `COLON_RUN` interpreter with a 65C02 **Direct Threaded Code (DTC)** inner interpreter. This fixes nested colon definitions, cuts dictionary size by ~33%, triples execution speed, and gives every word a uniform 16-bit execution token (`xt`).

### 2.1 Zero-Page VM Registers
Use the following Zero-Page registers:
- `TOSL = $00`, `TOSH = $01` (Cached Top of Data Stack)
- `DSPL = $02`, `DSPH = $03` (Data Stack Pointer, grows down)
- `SVL  = $04`, `SVH  = $05` (Scratch Value)
- `RSPL = $06`, `RSPH = $07` (Return Stack Pointer, grows up)
- `IPL  = $0C`, `IPH  = $0D` (Instruction Pointer, replaces `CPTRL`/`CPTRH`)
- `WL   = $0A`, `WH   = $0B` (Work Register, replaces `JSRPL`/`JSRPH`)

### 2.2 Core 65C02 DTC Inner Interpreter
Every primitive ends with `jmp NEXT` (not `rts`). Every colon definition starts with a 3-byte `jsr DOCOL` (`$20, <DOCOL, >DOCOL`) at its CFA, followed by 2-byte `xt` cells, ending with `.word W_EXIT`.

```asm
; NEXT: fetch 16-bit xt at (IP), IP += 2, jump to (W)
NEXT:
        lda     (IPL)               ; 65C02 indirect zero-page
        sta     WL
        ldy     #1
        lda     (IPL),Y
        sta     WH
        clc
        lda     IPL
        adc     #2
        sta     IPL
        bcc     next_jmp
        inc     IPH
next_jmp:
        jmp     (WL)

; DOCOL: enter a colon definition (reached via JSR DOCOL at CFA)
DOCOL:
        lda     IPL                 ; push caller's IP onto Forth Return Stack
        sta     SVL
        lda     IPH
        sta     SVH
        jsr     RSPUSH
        pla                         ; pull hardware return addr (last byte of JSR)
        clc
        adc     #1                  ; +1 = first threaded xt in colon body
        sta     IPL
        pla
        adc     #0
        sta     IPH
        jmp     NEXT

; W_EXIT: return from a colon definition
W_EXIT:
        jsr     RSPOP
        lda     SVL
        sta     IPL
        lda     SVH
        sta     IPH
        jmp     NEXT
```

### 2.3 DTC Primitives for Literals & Control Flow
Replace the old `COLON_RUN` tag handlers with standard DTC primitives:
- **`W_LIT`:** Read 16-bit value at `(IPL)`, advance `IP += 2`, push via `jsr PUSH`, `jmp NEXT`.
- **`W_BRANCH`:** Read 16-bit target at `(IPL)` directly into `IPL`/`IPH`, `jmp NEXT`.
- **`W_0BRANCH`:** Pop `TOS` (`jsr POP`). If `SVL | SVH == 0`, jump to `W_BRANCH`; otherwise advance `IP += 2` and `jmp NEXT`.
- **`W_DO_R`:** Same stack logic as before, ending with `jmp NEXT`.
- **`W_LOOP_R`:** Increment index at `(RSPL)`, compare with limit at `(RSPL-2)`. If not equal, jump to `W_BRANCH`; if equal, drop 4 bytes from `RSP`, advance `IP += 2`, and `jmp NEXT`.

### 2.4 Compiler & Outer Interpreter Updates
- Replace `COMPILE_TRIPLE` with `COMPILE_WORD` (writes 2 bytes at `DP`, `DP += 2`).
- In `W_COLON`, write `$20, <DOCOL, >DOCOL` (3 bytes) at `DP` as the CFA, then advance `DP += 3`.
- In `W_SEMI`, compile `W_EXIT` (2 bytes) and set `STATE = 0`.
- To execute any `xt` from `EXEC_LINE` (the outer interpreter), set `IPL/IPH` to a 2-cell static trampoline `[xt_slot, W_RETURN_TO_REPL]` where `W_RETURN_TO_REPL` is a primitive that executes `rts` back to `EXEC_LINE`.
- Update `SELF_TEST` (T6, T9) and add a **nested colon test** (`: DOUBLE 2 * ; : QUAD DOUBLE DOUBLE ; 5 QUAD` -> `20`). Run `./test.sh`.

---

## Phase 3: Neo6502 Timer & Core Prerequisites

1. **System Timer Helper (`GET_MS`) & Word `MS? ( -- u )`:**
   - Call Neo6502 API **Group 1, Function 1** (`API_FUNCTION = $01`, `API_COMMAND = $01`, `jsr WaitMessage`).
   - This returns the 32-bit **100Hz** system timer (10 ms/tick) in `API_PARAMS+0..3`.
   - Convert the low 16 bits (`API_PARAMS+0..1`) to milliseconds by multiplying by 10 using shifts and adds: `ms = (ticks << 3) + (ticks << 1)`. Store result in `SVL/SVH`.
   - `W_MSQ` (`MS?`): Call `GET_MS`, `jsr PUSH`, `jmp NEXT`.

2. **Add Core Dictionary Words:**
   - `'` (tick): Parse next word via `WORD`, `FIND`, push `FCDL/FCDH` (`xt`), `jmp NEXT`.
   - `HERE ( -- addr )`: Push `DPL/DPH`, `jmp NEXT`.
   - `ALLOT ( n -- )`: Add `TOS` to `DPL/DPH`, `jsr POP`, `jmp NEXT`.
   - `VARIABLE ( -- )`: Parse name, create header, emit `jsr DOVAR` (`$20, <DOVAR, >DOVAR`), allot 2 zero bytes. (`DOVAR` pulls hardware return addr + 1, pushes it to Data Stack, `jmp NEXT`.)
   - `>R`, `R>`, and `I`: Standard return-stack transfer and `DO..LOOP` index words.

---

## Phase 4: Implement Cooperative Multitasking

Implement the exact specification from `forth_cooperative_multitasking_specification.md`.

### 4.1 Zero-Page Scheduler State & TCB Constants
```asm
; Zero-page scheduler pointers (place in free ZP, e.g., $22-$2B)
FIRST_TASK  = $22       ; 2 bytes: head of priority-sorted TCB list
CUR_TASK    = $24       ; 2 bytes: currently executing TCB
TMP_TASK    = $26       ; 2 bytes: list traversal pointer
NOWL        = $28       ; 2 bytes: current ms timestamp
NOWH        = $29
FWAKE_L     = $2A       ; 2 bytes: earliest upcoming wake_at
FWAKE_H     = $2B
HAS_WAIT    = $2C       ; 1 byte:  1 if any task is waiting on a future timer

; TCB byte offsets (54 cells = 108 bytes total)
TCB_WAKE    = 0         ; +0 cells: wake_at (2 bytes)
TCB_SEM     = 2         ; +1 cell:  *semaphore (2 bytes)
TCB_NEXT    = 4         ; +2 cells: *next_task (2 bytes)
TCB_PRIO    = 6         ; +3 cells: priority (2 bytes, lower = higher prio)
TCB_DSP     = 8         ; +4 cells: saved DSP (2 bytes)
TCB_RSP     = 10        ; +5 cells: saved RSP (2 bytes)
TCB_DS_BOT  = 12        ; +6 cells: 32-cell Data Stack (64 bytes, grows down from +76)
TCB_RS_BOT  = 76        ; +38 cells: 16-cell Return Stack (32 bytes, grows up from +76)
TCB_SIZE    = 108       ; 54 cells
```

### 4.2 Boot Task (`MAIN_TCB`)
- Allocate a 108-byte `MAIN_TCB` in RAM (e.g., `$0700–$076B`).
- In `FORTH_INIT`:
  - Zero `MAIN_TCB+TCB_WAKE`, `MAIN_TCB+TCB_SEM`, `MAIN_TCB+TCB_NEXT`.
  - Set `MAIN_TCB+TCB_PRIO = 10`.
  - Set `FIRST_TASK = MAIN_TCB` and `CUR_TASK = MAIN_TCB`.

### 4.3 `CREATE_TASK ( xt -- task_addr )`
1. Save `xt` from `TOSL/TOSH` into `SCR1/SCR2`.
2. Allocate 108 bytes at `DP`: `task_addr = DP`, `DP += 108`.
3. Zero `TCB_WAKE`, `TCB_SEM`, `TCB_NEXT`. Set `TCB_PRIO = 10`.
4. **Initial Data Stack:** Write a dummy `0` cell at `task_addr + 74` and store `task_addr + 74` into `TCB_DSP` (so the first `POP` in `load_context` pops `0` into `TOS` and leaves `DSP = task_addr + 76`).
5. **Initial Return Stack:** Allocate a 4-byte trampoline at `DP` (`[xt, W_TASK_HALT]`, `DP += 4`), where `W_TASK_HALT` loops calling `PAUSE` (or removes the task). Write the trampoline's address into `task_addr + TCB_RS_BOT + 2` (since `RSPUSH` pre-increments by 2) and store `task_addr + TCB_RS_BOT + 2` into `TCB_RSP`.
6. Store `task_addr` into `TOSL/TOSH` and `jmp NEXT`.

### 4.4 `ADD_TASK ( task_addr -- )`
```asm
W_ADD_TASK:
        jsr     POP                 ; SV = new_task
        lda     FIRST_TASK
        ora     FIRST_TASK+1
        beq     at_head             ; list empty -> insert at head

        ; Compare new_task->priority <= FIRST_TASK->priority
        ldy     #TCB_PRIO
        lda     (FIRST_TASK),Y
        sta     SCR1
        iny
        lda     (FIRST_TASK),Y
        sta     SCR2
        ldy     #TCB_PRIO
        lda     (SVL),Y
        cmp     SCR1
        iny
        lda     (SVL),Y
        sbc     SCR2
        bcc     at_head             ; new < first
        bne     at_walk             ; new > first
        ; check equality (new == first)
        ldy     #TCB_PRIO
        lda     (SVL),Y
        cmp     SCR1
        beq     at_head

at_walk:
        lda     FIRST_TASK
        sta     TMP_TASK
        lda     FIRST_TASK+1
        sta     TMP_TASK+1
at_loop:
        ldy     #TCB_NEXT
        lda     (TMP_TASK),Y
        sta     SCR3
        iny
        lda     (TMP_TASK),Y
        sta     SCR4                ; SCR3/4 = t->next_task
        ora     SCR3
        beq     at_splice           ; end of list

        ; Check if t->next_task->priority < new_task->priority
        ldy     #TCB_PRIO
        lda     (SCR3),Y
        sec
        sbc     (SVL),Y             ; (t->next->prio - new->prio)
        iny
        lda     (SCR3),Y
        sbc     (SVL),Y
        bcs     at_splice           ; t->next->prio >= new->prio -> insert here

        lda     SCR3
        sta     TMP_TASK
        lda     SCR4
        sta     TMP_TASK+1
        bra     at_loop

at_splice:
        ; new_task->next_task = t->next_task (SCR3/4)
        ldy     #TCB_NEXT
        lda     SCR3
        sta     (SVL),Y
        iny
        lda     SCR4
        sta     (SVL),Y
        ; t->next_task = new_task
        ldy     #TCB_NEXT
        lda     SVL
        sta     (TMP_TASK),Y
        iny
        lda     SVH
        sta     (TMP_TASK),Y
        jmp     NEXT

at_head:
        ldy     #TCB_NEXT
        lda     FIRST_TASK
        sta     (SVL),Y
        iny
        lda     FIRST_TASK+1
        sta     (SVL),Y
        lda     SVL
        sta     FIRST_TASK
        lda     SVH
        sta     FIRST_TASK+1
        jmp     NEXT
```

### 4.5 `MS ( n -- )` and `PAUSE ( -- )`
```asm
; PAUSE ( -- ): yield immediately
W_PAUSE:
        stz     SVL
        stz     SVH
        jsr     PUSH                ; push 0
        ; fall through to W_MS

; MS ( n -- ): suspend current task for n ms, switch to highest-priority ready task
W_MS:
        jsr     GET_MS              ; SV = now
        clc
        lda     SVL
        adc     TOSL                ; wake_at = now + n
        ldy     #TCB_WAKE
        sta     (CUR_TASK),Y
        lda     SVH
        adc     TOSH
        iny
        sta     (CUR_TASK),Y

        ; Save context (n in TOS is consumed; DSP already points to next item)
        lda     IPL
        sta     SVL
        lda     IPH
        sta     SVH
        jsr     RSPUSH              ; push IP onto Return Stack

        ldy     #TCB_RSP
        lda     RSPL
        sta     (CUR_TASK),Y
        iny
        lda     RSPH
        sta     (CUR_TASK),Y

        ldy     #TCB_DSP
        lda     DSPL
        sta     (CUR_TASK),Y
        iny
        lda     DSPH
        sta     (CUR_TASK),Y

sched_start:
        jsr     GET_MS
        lda     SVL
        sta     NOWL
        lda     SVH
        sta     NOWH
        lda     FIRST_TASK
        sta     CUR_TASK
        lda     FIRST_TASK+1
        sta     CUR_TASK+1
        stz     HAS_WAIT            ; Sleep Guard: no future timer seen yet

sched_loop:
        ; 1. Wrap-safe time eligibility: (int16)(now - wake_at) >= 0
        ldy     #TCB_WAKE
        sec
        lda     NOWL
        sbc     (CUR_TASK),Y
        iny
        lda     NOWH
        sbc     (CUR_TASK),Y
        bmi     sched_not_time      ; bit 7 set => now < wake_at (not ready)

        ; 2. Semaphore eligibility: sem == 0 OR *sem != 0
        ldy     #TCB_SEM
        lda     (CUR_TASK),Y
        sta     SCR1
        iny
        lda     (CUR_TASK),Y
        sta     SCR2
        ora     SCR1
        beq     load_context        ; sem == 0 -> ready!
        lda     (SCR1)              ; dereference *sem (low byte)
        ldy     #1
        ora     (SCR1),Y            ; OR high byte
        bne     load_context        ; *sem != 0 -> ready!
        bra     sched_next          ; blocked on semaphore only (do not update FWAKE)

sched_not_time:
        ; Task is waiting on a future wake_at; track earliest wake_at
        lda     HAS_WAIT
        beq     sched_set_fwake
        ldy     #TCB_WAKE
        sec
        lda     (CUR_TASK),Y
        sbc     FWAKE_L
        iny
        lda     (CUR_TASK),Y
        sbc     FWAKE_H
        bpl     sched_next          ; task->wake_at >= FWAKE
sched_set_fwake:
        ldy     #TCB_WAKE
        lda     (CUR_TASK),Y
        sta     FWAKE_L
        iny
        lda     (CUR_TASK),Y
        sta     FWAKE_H
        lda     #1
        sta     HAS_WAIT

sched_next:
        ldy     #TCB_NEXT
        lda     (CUR_TASK),Y
        sta     SCR1
        iny
        lda     (CUR_TASK),Y
        sta     SCR2
        ora     SCR1
        beq     sched_sleep         ; end of list: no tasks ready
        lda     SCR1
        sta     CUR_TASK
        lda     SCR2
        sta     CUR_TASK+1
        bra     sched_loop

sched_sleep:
        lda     HAS_WAIT
        beq     sched_start         ; all tasks blocked on semaphores: re-poll
sched_wait_loop:
        jsr     GET_MS              ; poll Neo6502 timer until now >= FWAKE
        sec
        lda     SVL
        sbc     FWAKE_L
        lda     SVH
        sbc     FWAKE_H
        bmi     sched_wait_loop
        jmp     sched_start

load_context:
        ldy     #TCB_DSP
        lda     (CUR_TASK),Y
        sta     DSPL
        iny
        lda     (CUR_TASK),Y
        sta     DSPH
        jsr     POP                 ; restore cached TOS

        ldy     #TCB_RSP
        lda     (CUR_TASK),Y
        sta     RSPL
        iny
        lda     (CUR_TASK),Y
        sta     RSPH
        jsr     RSPOP               ; restore IP
        lda     SVL
        sta     IPL
        lda     SVH
        sta     IPH
        jmp     NEXT
```

---

## Phase 5: Multitasking Headless Self-Tests (T20–T22)

Add the following tests to `SELF_TEST` and verify all 22 tests pass via `./test.sh`:

1. **T20 (Priority & Round-Robin):**
   - Define two variables `VA` and `VB`, and two tasks: Task A (priority 1) increments `VA` and calls `PAUSE`; Task B (priority 5) increments `VB` and calls `PAUSE`.
   - Add both tasks, call `PAUSE` from the main task (priority 10), and verify both `VA` and `VB` incremented and Task A ran before Task B.
2. **T21 (Semaphore Gating):**
   - Define a semaphore `VARIABLE SEM` initialized to `0`.
   - Attach `SEM` to Task A's `TCB_SEM` field. Call `PAUSE` and verify Task A did **not** increment `VA`.
   - Set `1 SEM !`, call `PAUSE`, and verify Task A **did** run and increment `VA`.
3. **T22 (`MS` Delay):**
   - Record `MS?`, execute `50 MS`, record `MS?` again, and verify `(t2 - t1) >= 50`.