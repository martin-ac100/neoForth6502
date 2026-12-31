;***************************************************************
; Neo6502 Forth -- subroutine-threaded runtime (forth-subr)
;
; Colon bodies are plain 6502 code: JSR <primitive> calls, inline
; literal pushes, BRANCH16 / 0BRANCH16 trampolines, RTS.  There is
; no NEXT, no instruction pointer, no Forth return stack: the
; hardware stack IS the return stack, and the scheduler bridges it
; to each task's private RS_bottom software stack (see DESIGN.md).
;
; Only time-critical words and the interpreter/compiler engine live
; here.  Everything else is a colon word in lib/*.fth, compiled by
; crossforth.py into dict_generated.asm.
;
; Build:  make            (cross-compiler + 64tass, one image at $0800)
; Test:   ./test.sh       (headless, -D TESTBOOT=1 boot self-test)
; Run:    ./run.sh        (graphical emulator)
;
; EMULATOR QUIRK (verified live): the 65C02 core sets carry on
; CPX/CPY when X >= M (equality included), unlike a real 6502
; (X > M).  Never branch on carry from CPX/CPY in this codebase;
; use TXA / CMP with explicit BCC/BEQ handling instead.  CMP/SBC
; carry semantics are correct.
;
; See INTERFACE.md for the contract with the cross-compiler and
; DESIGN.md for the architecture (especially the scheduler mapping).
;***************************************************************

; --- Zero page hot variables (see INTERFACE.md) ----------------
TOSL       = $00
TOSH       = $01
DSPL       = $02
DSPH       = $03
SVL        = $04
SVH        = $05
SCR1       = $06
SCR2       = $07
SCR3       = $08
SCR4       = $09
PTRL       = $0A
PTRH       = $0B
BASE       = $0C
STATE      = $0D
TIBLEN     = 14
INOFF      = $0F
DPL        = $10
DPH        = $11
LASTL      = $12
LASTH      = $13
FIRST_TASK = $14
CUR_TASK   = $16
TMP_TASK   = $18
NOWL       = $1A
NOWN       = $1B
FWAKE      = $1C
FWAKH      = $1D
NUMOK      = $1E            ; W_NUMBER: 1 if NAMBUF parsed as a number
COMPFLG    = $1F
HPTRL      = $20
HPTRH      = $21
FCDL       = $22
FCDH       = $23
FCTY       = $24
FNDOK      = $25
FIXL       = $26
FIXH       = $27
TASK_XT    = $28
BRNCHL     = $2A
BRNCHH     = $2B
TMP1       = $2C
TMP2       = $2D
YLD_TASK   = $2E
MS_SKIP    = $30
NUMPEND    = $31
REPL_PRIO  = 100         ; main/REPL task priority: high number = low
                         ; priority, so spawned tasks (default 10) run
                         ; first and the REPL runs when they yield/sleep

NAMBUF     = $60
TIB        = $0500
INBUF      = $0680         ; 128-byte input ring (lib/repl.fth)
IN_HEAD    = $36           ; byte offset of next producer write
IN_TAIL    = $37           ; byte offset of next REPL read
FIXSTACK   = $0200
DICT_MAX   = $8000
GRP_SYSTEM = $01
GRP_CONSOLE = $02
GRP_FILEIO = $03

; --- Boot ------------------------------------------------------
start:
        cld
        ldx     #$ff
        txs
        ; zero zero page $00-$2F
        ldx     #$30
boot_z: dex
        lda     #0
        sta     $00,X
        bne     boot_z
        lda     #10
        sta     BASE
        ; DP = GEN_END (end of generated dictionary)
        lda     #<GEN_END
        sta     DPL
        lda     #>GEN_END
        sta     DPH
        ; LAST = GEN_LAST (last generated header address)
        lda     GEN_LAST
        sta     LASTL
        lda     GEN_LAST+1
        sta     LASTH
        ; Initialize the REPL task (MAIN_TCB) with xt = G_REPL, the
        ; colon-word REPL in lib/repl.fth, and point its +2
        ; *semaphore at D_UNREAD (low byte of UNREAD): W_MS then
        ; dispatches it only when *UNREAD != 0, so a REPL PAUSE
        ; makes it inactive until the KBD producer has buffered an
        ; unread character.  TCB_INIT_ASM zeroes +2 first.
        lda     #<MAIN_TCB
        sta     PTRL
        lda     #>MAIN_TCB
        sta     PTRH
        lda     #<G_REPL
        sta     SVL
        lda     #>G_REPL
        sta     SVH
        jsr     TCB_INIT_ASM
        ldy     #2
        lda     #<D_UNREAD
        sta     (PTRL),Y
        iny
        lda     #>D_UNREAD
        sta     (PTRL),Y        ; MAIN_TCB+2 := &UNREAD
        ; TCB_INIT_ASM sets the spawned-task default priority (10).
        ; The REPL is the main task: demote it to REPL_PRIO so a
        ; spawned task is dispatched before it, and it resumes only
        ; when a higher-priority task yields (PAUSE/MS) or sleeps.
        lda     #REPL_PRIO
        sta     MAIN_TCB+6
        lda     #0
        sta     MAIN_TCB+7
        ; Allocate the KBD keyboard-producer task at DP (108 bytes),
        ; priority 1 (head of the list, ahead of the REPL), primed
        ; with xt = G_KBD.  Its *semaphore stays 0 (always ready);
        ; it fills the input ring and bumps UNREAD.
        lda     DPL
        sta     PTRL
        lda     DPH
        sta     PTRH            ; PTRL/H = task address
        clc
        lda     DPL
        adc     #108
        sta     DPL
        lda     DPH
        adc     #0
        sta     DPH             ; DP += 108
        lda     #<G_KBD
        sta     SVL
        lda     #>G_KBD
        sta     SVH
        jsr     TCB_INIT_ASM
        ldy     #6
        lda     #1
        sta     (PTRL),Y        ; priority low byte = 1
        iny
        lda     #0
        sta     (PTRL),Y        ; priority high byte = 0
        ldy     #4
        lda     #<MAIN_TCB
        sta     (PTRL),Y
        iny
        lda     #>MAIN_TCB
        sta     (PTRL),Y        ; KBD+4 := MAIN_TCB
        lda     PTRL
        sta     FIRST_TASK
        sta     CUR_TASK
        lda     PTRH
        sta     FIRST_TASK+1
        sta     CUR_TASK+1
        ; zero the input-ring pointers and unread count
        lda     #0
        sta     IN_HEAD
        sta     IN_TAIL
        sta     D_UNREAD
        ; live data-stack state for the KBD task being dispatched
        ; directly (first-dispatch equivalent: sentinel cleared so
        ; W_MS resumes normally).  MAIN_TCB keeps its $FF sentinel:
        ; its first dispatch goes through ms_ready, which loads the
        ; primed G_REPL xt into TASK_XT.
        clc
        lda     PTRL
        adc     #56
        sta     DSPL
        lda     PTRH
        adc     #0
        sta     DSPH
        lda     #0
        sta     TOSL
        sta     TOSH
        ldy     #74
        sta     (PTRL),Y        ; clear KBD first-dispatch sentinel
        ; dispatch into the KBD producer task
        lda     #<G_KBD
        sta     TASK_XT
        lda     #>G_KBD
        sta     TASK_XT+1
.if TESTBOOT
        jmp     SELF_TEST
.endif
        jmp     TASK_ENTRY

; --- Stack engine ----------------------------------------------
; Convention: DSPL/DSPH point at the topmost element stored in
; memory; TOSL/TOSH hold the top of stack in the cache.
; PUSH: DSP -= 2, old TOS -> memory at new DSP, SV -> TOS.
; POP:  TOS -> SV, NOS -> TOS, DSP += 2.
PUSH:
        sec
        lda     DSPL
        sbc     #2
        sta     DSPL
        bcs     push_skip
        dec     DSPH
push_skip:
        ldy     #0
        lda     TOSL
        sta     (DSPL),Y
        lda     TOSH
        iny
        sta     (DSPL),Y
        lda     SVL
        sta     TOSL
        lda     SVH
        sta     TOSH
        rts

POP:
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        ldy     #0
        lda     (DSPL),Y
        sta     TOSL
        iny
        lda     (DSPL),Y
        sta     TOSH
        clc
        lda     DSPL
        adc     #2
        sta     DSPL
        bcc     pop_done
        inc     DSPH
pop_done:
        rts

; --- Stack primitives ------------------------------------------
W_DUP:
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     PUSH
        rts

W_DROP:
        jsr     POP
        rts

W_SWAP:
        jsr     POP             ; SV = x2, TOS = x1
        lda     TOSL
        sta     SCR1
        lda     TOSH
        sta     SCR2            ; SCR1/2 = x1
        lda     SVL
        sta     TOSL
        lda     SVH
        sta     TOSH            ; TOS = x2
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH            ; SV = x1
        jsr     PUSH
        rts

W_OVER:
        ldy     #0              ; DSPL = x1, the stored element below TOS
        lda     (DSPL),Y
        sta     SVL
        iny
        lda     (DSPL),Y
        sta     SVH
        jsr     PUSH
        rts

W_NIP:
        jsr     POP             ; SV = x2, TOS = x1 (x1 now discarded)
        lda     SVL
        sta     TOSL
        lda     SVH
        sta     TOSH            ; TOS = x2, DSP already past x1
        rts

; --- Arithmetic primitives -------------------------------------
; Binary ops pop TOS (b) into SV, leaving NOS (a) in TOS, then
; operate on TOS with SV.
W_PLUS:
        jsr     POP             ; SV = b, TOS = a
        clc
        lda     TOSL
        adc     SVL
        sta     TOSL
        lda     TOSH
        adc     SVH
        sta     TOSH
        rts

W_MINUS:
        jsr     POP
        sec
        lda     TOSL
        sbc     SVL
        sta     TOSL
        lda     TOSH
        sbc     SVH
        sta     TOSH
        rts

; * : shift-add.  Multiplicand (a, in TOS) shifts LEFT, multiplier
; (b, in SV) shifts RIGHT; add multiplicand to result when the
; multiplier's bit 0 is set (checked via carry from the right shift).
W_STAR:
        jsr     POP             ; SV = b, TOS = a
        lda     #0
        sta     SCR1
        sta     SCR2            ; result = 0
        ldx     #16
star_lp: lsr     SVH
        ror     SVL
        bcc     star_noadd
        clc
        lda     SCR1
        adc     TOSL
        sta     SCR1
        lda     SCR2
        adc     TOSH
        sta     SCR2
star_noadd:
        asl     TOSL
        rol     TOSH
        dex
        bne     star_lp
        lda     SCR1
        sta     TOSL
        lda     SCR2
        sta     TOSH
        rts

; /MOD ( a b -- rem quot ), unsigned subtract loop.  Division by
; zero returns rem = a, quot = 0 (documented, no trap).
W_SLASHMOD:
        jsr     POP             ; SV = divisor b, TOS = dividend a
        lda     SVL
        ora     SVH
        bne     sm_main
        ; divisor == 0: quot = 0, rem = dividend (already in TOS)
        lda     #0
        sta     SVL
        sta     SVH
        jsr     PUSH
        rts
sm_main: lda     #0
        sta     SCR1
        sta     SCR2            ; quot = 0
sm_lp:   sec
        lda     TOSL
        sbc     SVL
        sta     SCR3            ; diff low
        lda     TOSH
        sbc     SVH
        sta     SCR4            ; diff high
        bcc     sm_done         ; dividend < divisor
        lda     SCR3
        sta     TOSL
        lda     SCR4
        sta     TOSH
        inc     SCR1
        bne     sm_lp
        inc     SCR2
        jmp     sm_lp
sm_done: lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     PUSH            ; TOS = quot, below = rem
        rts

W_NEGATE:
        lda     #0
        sec
        sbc     TOSL
        sta     TOSL
        lda     #0
        sbc     TOSH
        sta     TOSH
        rts

W_EQ:
        jsr     POP             ; SV = b, TOS = a
        lda     TOSL
        cmp     SVL
        bne     eq_false
        lda     TOSH
        cmp     SVH
        bne     eq_false
        lda     #$ff
        sta     TOSL
        sta     TOSH
        rts
eq_false:
        lda     #0
        sta     TOSL
        sta     TOSH
        rts

W_0EQ:
        ; ( x -- flag ) flag = -1 if x == 0 else 0.  Native because
        ; it is the hottest test in the system (every loop/branch
        ; test funnels through it); the old colon `ZERO? 0 = ;`
        ; cost a JSR + literal push + W_EQ compare per use.
        lda     TOSL
        ora     TOSH
        bne     zero_false
        lda     #$ff
        sta     TOSL
        sta     TOSH
        rts
zero_false:
        lda     #0
        sta     TOSL
        sta     TOSH
        rts

W_ULT:
        jsr     POP             ; SV = b, TOS = a
        sec
        lda     TOSL
        sbc     SVL
        lda     TOSH
        sbc     SVH
        bcs     ult_false       ; a >= b (unsigned)
        lda     #$ff
        sta     TOSL
        sta     TOSH
        rts
ult_false:
        lda     #0
        sta     TOSL
        sta     TOSH
        rts

; --- Memory primitives -----------------------------------------
W_AT:
        ; POP promotes the next element into TOS -- push the fetched
        ; value instead of overwriting it (else the element below
        ; the address, e.g. a DO index, is destroyed).
        jsr     POP             ; SV = address, TOS = next element
        ldy     #0
        lda     (SVL),Y
        sta     SCR1
        iny
        lda     (SVL),Y
        sta     SCR2            ; SCR1/2 = fetched value
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     PUSH            ; push fetched value
        rts

W_STORE:
        jsr     POP             ; SV = address, TOS = value
        ldy     #0
        lda     TOSL
        sta     (SVL),Y
        iny
        lda     TOSH
        sta     (SVL),Y
        jsr     POP             ; discard value: TOS = next element
        rts

W_CFETCH:
        jsr     POP             ; SV = address, TOS = next element
        ldy     #0
        lda     (SVL),Y
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH            ; push fetched byte (hi = 0)
        rts

W_CSTORE:
        jsr     POP             ; SV = address, TOS = byte
        ldy     #0
        lda     TOSL
        sta     (SVL),Y
        jsr     POP             ; discard byte: TOS = next element
        rts

; --- I/O primitives --------------------------------------------
W_EMIT:
        jsr     POP             ; SV = char
        lda     SVL
        jsr     WriteCharacter
        rts

W_KEY:
key_wait:
        jsr     ReadCharacter
        cmp     #0
        beq     key_wait
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        rts

; W_KEYQ: non-blocking poll, ( -- flag ).  API group 2 fn 2
; (Console Status, dispatch_code.h:60): param 0 = $FF when a key IS
; available, $00 when the queue is empty (note: api-listing.md
; states the opposite).  Must NOT use ReadCharacter ($FFEE): the
; kernel routine loops internally until a key arrives, so a "poll"
; built on it blocks and consumes the key -- the REPL could then
; never yield while waiting for input.
W_KEYQ:
        lda     API_FN_CONSOLE_STATUS
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_PARAMETERS        ; param 0: $FF key available, $00 empty
        cmp     #0
        beq     kq_false
        lda     #$ff
        sta     SVL
        lda     #$ff
        sta     SVH
        jmp     kq_push
kq_false:
        lda     #0
        sta     SVL
        sta     SVH
kq_push:
        jsr     PUSH
        rts

; GET_MS: SV = system timer in milliseconds (16-bit, wraps).
; Kernel group 1, function 1: 32-bit 100 Hz timer in params 0..3.
; API order matters: FUNCTION must be set BEFORE the command byte.
GET_MS:
        lda     API_FN_TIMER
        sta     API_FUNCTION
        lda     #GRP_SYSTEM
        sta     API_COMMAND
        jsr     WaitMessage
        ldy     #0
        lda     API_PARAMETERS,Y
        sta     SCR1
        iny
        lda     API_PARAMETERS,Y
        sta     SCR2            ; SCR1/2 = ticks (16-bit)
        lda     SCR1
        sta     SCR3
        lda     SCR2
        sta     SCR4            ; SCR3/4 = copy of ticks
        asl     SCR1
        rol     SCR2            ; ticks * 2
        asl     SCR1
        rol     SCR2            ; ticks * 4
        asl     SCR1
        rol     SCR2            ; ticks * 8
        asl     SCR3
        rol     SCR4            ; copy * 2
        clc
        lda     SCR1
        adc     SCR3
        sta     SVL
        lda     SCR2
        adc     SCR4
        sta     SVH             ; SV = ticks * 10 = ms
        rts

W_MSQ:
        jsr     GET_MS
        jsr     PUSH
        rts

; --- Debug port (self-test only) -------------------------------
; DBG_CHAR: A = char -> emulator stderr (group 1, fn 10).
DBG_CHAR:
        ldy     #0
        sta     API_PARAMETERS,Y
        lda     API_FN_DEBUG_WRITE
        sta     API_FUNCTION
        lda     #GRP_SYSTEM
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; DBG_HEX: A = byte -> two hex chars on debug port.
DBG_HEX:
        pha
        lsr     A
        lsr     A
        lsr     A
        lsr     A
        jsr     dbg_hex_digit
        pla
        and     #$0f
        jsr     dbg_hex_digit
        rts
dbg_hex_digit:
        cmp     #$0a
        bcc     dh_digit
        clc
        adc     #7              ; 'A'-'9'-1
dh_digit:
        adc     #'0'
        jsr     DBG_CHAR
        rts

; --- Control primitives ----------------------------------------
; All branch primitives are called via JSR; the 16-bit target
; cell follows the JSR instruction.  The return address popped
; from the hardware stack is the JSR's last byte, so the cell is
; at popped+1 (see W_BRANCH16).
W_DO:
        ; Jump to the body-start cell following the JSR.
        pla
        tax
        pla
        stx     PTRL
        sta     PTRH
        inx
        bne     do_adj
        inc     PTRH
do_adj:  stx     PTRL
        ldy     #0
        lda     (PTRL),Y
        sta     BRNCHL
        iny
        lda     (PTRL),Y
        sta     BRNCHH
        ; push loop frame: D0 = DSPL (points at the limit cell;
        ; index is in TOS).  Frames live at CUR_TASK+58+2*depth,
        ; depth byte at CUR_TASK+55 (max 8 nested loops).
        ldy     #55
        lda     (CUR_TASK),Y
        cmp     #8
        bcs     do_noframe          ; frame stack full: skip
        sta     SVL                 ; depth
        clc
        lda     CUR_TASK
        adc     #58
        sta     SCR1
        lda     CUR_TASK+1
        adc     #0
        sta     SCR2
        lda     SVL
        asl                         ; 2*depth
        clc
        adc     SCR1
        sta     SCR1
        bcc     do_store
        inc     SCR2
do_store:
        ldy     #0
        lda     DSPL
        sta     (SCR1),Y
        iny
        lda     DSPH
        sta     (SCR1),Y            ; frame = D0
        ldy     #55
        lda     (CUR_TASK),Y
        inc     A
        sta     (CUR_TASK),Y        ; depth++
do_noframe:
        lda     BRNCHL
        sta     PTRL
        lda     BRNCHH
        sta     PTRH
        jmp     (PTRL)

W_LOOP:
        ; ( limit index -- ) increment index; if index < limit
        ; (unsigned) jump to target, else pop both.
        pla
        tax
        pla
        stx     PTRL
        sta     PTRH
        inx
        bne     loop_adj
        inc     PTRH
loop_adj: stx     PTRL
        ldy     #0
        lda     (PTRL),Y
        sta     BRNCHL
        iny
        lda     (PTRL),Y
        sta     BRNCHH          ; BRNCHL/H = target
        inc     TOSL
        bne     loop_cmp
        inc     TOSH
loop_cmp:
        ldy     #0
        lda     TOSL
        sec
        sbc     (DSPL),Y
        iny
        lda     TOSH
        sbc     (DSPL),Y
        bcs     loop_done       ; index >= limit
        lda     BRNCHL
        sta     PTRL
        lda     BRNCHH
        sta     PTRH
        jmp     (PTRL)
loop_done:
        ; pop loop frame (depth byte at CUR_TASK+55)
        ldy     #55
        lda     (CUR_TASK),Y
        beq     ld_noframe
        dec     A
        sta     (CUR_TASK),Y
ld_noframe:
        jsr     POP             ; drop index
        jsr     W_DROP          ; drop limit
        clc
        lda     PTRL
        adc     #2
        sta     PTRL
        lda     PTRH
        adc     #0
        sta     PTRH            ; byte after the .word cell
        jmp     (PTRL)

W_I:
        ; innermost index: top loop frame's D0 (DSPL at DO entry,
        ; points at the limit cell).  With no pushes yet DSPL==D0
        ; and the index is in TOS; after the first PUSH the index
        ; cell is stored at D0-2 and stays there.
        ldy     #55
        lda     (CUR_TASK),Y
        beq     i_tos           ; no frame: fall back to TOS
        sta     SVL             ; depth
        clc
        lda     CUR_TASK
        adc     #56             ; +58 + 2*(depth-1)
        sta     SCR1
        lda     CUR_TASK+1
        adc     #0
        sta     SCR2
        lda     SVL
        asl
        clc
        adc     SCR1
        sta     SCR1
        bcc     i_have_frame
        inc     SCR2
i_have_frame:
        ldy     #0
        lda     (SCR1),Y
        sta     BRNCHL          ; D0 low
        iny
        lda     (SCR1),Y
        sta     BRNCHH          ; D0 high
        lda     DSPL
        cmp     BRNCHL
        bne     i_mem
        lda     DSPH
        cmp     BRNCHH
        bne     i_mem
        jmp     i_tos
i_mem:
        lda     BRNCHL
        sec
        sbc     #2
        sta     SCR1
        lda     BRNCHH
        sbc     #0
        sta     SCR2            ; SCR1/2 = D0-2 (index cell)
        ldy     #0
        lda     (SCR1),Y
        sta     SVL
        iny
        lda     (SCR1),Y
        sta     SVH
        jsr     PUSH
        rts
i_tos:
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     PUSH
        rts

W_J:
        ; outer index: second loop frame's D0-2.  By the time an
        ; inner body runs, the outer index has been stored at
        ; outer D0-2 (by the inner limit/index pushes) and stays
        ; there; the TOS special case is not needed.
        ldy     #55
        lda     (CUR_TASK),Y
        cmp     #2
        bcc     j_zero          ; fewer than 2 frames: push 0
        sta     SVL             ; depth
        clc
        lda     CUR_TASK
        adc     #54             ; +58 + 2*(depth-2)
        sta     SCR1
        lda     CUR_TASK+1
        adc     #0
        sta     SCR2
        lda     SVL
        asl
        clc
        adc     SCR1
        sta     SCR1
        bcc     j_have_frame
        inc     SCR2
j_have_frame:
        ldy     #0
        lda     (SCR1),Y
        sta     BRNCHL          ; outer D0 low
        iny
        lda     (SCR1),Y
        sta     BRNCHH          ; outer D0 high
        lda     BRNCHL
        sec
        sbc     #2
        sta     SCR1
        lda     BRNCHH
        sbc     #0
        sta     SCR2            ; SCR1/2 = outer D0-2
        ldy     #0
        lda     (SCR1),Y
        sta     SVL
        iny
        lda     (SCR1),Y
        sta     SVH
        jsr     PUSH
        rts
j_zero:
        lda     #0
        sta     SVL
        sta     SVH
        jsr     PUSH
        rts

W_BRANCH16:
        pla
        tax
        pla
        stx     PTRL
        sta     PTRH
        ; JSR pushed the address of its last byte; the .word cell
        ; follows at PTRL+1.
        inx
        bne     br_adj
        inc     PTRH
br_adj:  stx     PTRL
        ldy     #0
        lda     (PTRL),Y
        sta     BRNCHL
        iny
        lda     (PTRL),Y
        sta     BRNCHH
        lda     BRNCHL
        sta     PTRL
        lda     BRNCHH
        sta     PTRH
        jmp     (PTRL)

W_0BRANCH16:
        pla
        tax
        pla                     ; JSR pushed its last byte's address
        stx     PTRL
        sta     PTRH
        ; the .word cell follows at PTRL+1
        inx
        bne     zb_adj
        inc     PTRH
zb_adj:  stx     PTRL
        ldy     #0
        lda     (PTRL),Y
        sta     BRNCHL
        iny
        lda     (PTRL),Y
        sta     BRNCHH          ; target
        jsr     POP             ; SV = flag
        lda     SVL
        ora     SVH
        bne     zb_skip         ; flag != 0: go past the .word cell
        lda     BRNCHL
        sta     PTRL
        lda     BRNCHH
        sta     PTRH
        jmp     (PTRL)
zb_skip:
        ; return address + 2 (byte after the 2-byte .word cell)
        clc
        lda     PTRL
        adc     #2
        sta     PTRL
        lda     PTRH
        adc     #0
        sta     PTRH
        jmp     (PTRL)

W_EXECUTE:
        jsr     POP             ; SV = xt
        lda     SVL
        sta     PTRL
        lda     SVH
        sta     PTRH
        jmp     (PTRL)

; --- WORD: parse next word from TIB into NAMBUF ----------------
; TIB at $0500: [len][chars].  INOFF = char index into TIB chars.
; NAMBUF: [len][chars], upper-cased, capped at 63 chars (extra
; chars are dropped but still consumed).
W_WORD:
        ldx     INOFF
word_skip:
        cpx     TIBLEN
        bcs     word_done
        beq     word_done
        lda     1281,X
        cmp     #' '
        beq     word_next
        cmp     #13
        beq     word_done
        cmp     #10
        beq     word_done
        jmp     word_copy
word_next:
        inx
        jmp     word_skip
word_copy:
        ldy     #1
word_cpl:
        cpx     TIBLEN
        bcs     word_skip_rest
        beq     word_skip_rest
        lda     1281,X
        cmp     #' '
        beq     word_finish
        cmp     #13
        beq     word_finish
        cmp     #10
        beq     word_finish
        cpy     #64             ; NAMBUF full (indices 1..63)
        bcs     word_skip_rest
        cmp     #'a'
        bcc     word_store
        cmp     #'z'+1
        bcs     word_store
        and     #$DF            ; to upper case
word_store:
        sta     NAMBUF,Y
        iny
        inx
        jmp     word_cpl
word_skip_rest:
        ; drop remaining chars of an over-long word
        cpx     TIBLEN
        bcs     word_finish
        beq     word_finish
        lda     1281,X
        cmp     #' '
        beq     word_finish
        cmp     #13
        beq     word_finish
        cmp     #10
        beq     word_finish
        inx
        jmp     word_skip_rest
word_finish:
        sty     TMP1            ; Y = len+1
        lda     TMP1
        dec     A
        sta     NAMBUF
        stx     INOFF
        rts
word_done:
        lda     #0
        sta     NAMBUF
        rts

; --- FIND: search dictionary for NAMBUF ------------------------
; Result: FCDL/FCDH = CFA, FCTY = raw length byte, FNDOK = 1/0.
W_FIND:
        lda     LASTL
        sta     HPTRL
        lda     LASTH
        sta     HPTRH
        lda     #0
        sta     FNDOK
find_loop:
        lda     HPTRL
        ora     HPTRH
        beq     find_done
        ldy     #2
        lda     (HPTRL),Y
        and     #$3F
        cmp     NAMBUF
        bne     find_next
        ldx     #1
        ldy     #3
find_cmp:
        lda     NAMBUF,X
        cmp     (HPTRL),Y
        bne     find_next
        inx
        iny
        txa
        cmp     NAMBUF
        bcc     find_cmp
        beq     find_cmp
        jmp     find_found
find_found:
        ; load the CFA value from HPTR + 3 + len (not the address!)
        ; (add len+3 first: a chained adc would double-count a carry
        ;  from the first add into the low byte)
        lda     NAMBUF
        clc
        adc     #3
        sta     TMP1
        lda     HPTRL
        adc     TMP1
        sta     SCR1
        lda     HPTRH
        adc     #0
        sta     SCR2
        ldy     #0
        lda     (SCR1),Y
        sta     FCDL
        iny
        lda     (SCR1),Y
        sta     FCDH
        ldy     #2
        lda     (HPTRL),Y
        sta     FCTY
        lda     #1
        sta     FNDOK
        rts
find_next:
        ldy     #0
        lda     (HPTRL),Y
        sta     SCR1
        iny
        lda     (HPTRL),Y
        sta     SCR2
        lda     SCR1
        sta     HPTRL
        lda     SCR2
        sta     HPTRH
        jmp     find_loop
find_done:
        rts

; --- NUMBER: parse NAMBUF as a number in BASE, leave in SV ----
; Optional leading '-'.  Invalid digit: print '?' and SV = 0.
; The caller decides whether to PUSH (interpret) or push + set
; NUMPEND (compile state); see EXEC_LINE.
W_NUMBER:
        lda     #0
        sta     TMP1            ; negative flag = 0
        sta     SVL
        sta     SVH             ; result = 0
        ldx     #1              ; NAMBUF char index
        lda     NAMBUF
        beq     num_done
        lda     NAMBUF,X
        cmp     #'-'
        bne     num_loop
        lda     #1
        sta     TMP1            ; negative flag
        inx
        jmp     num_loop
num_loop:
        txa
        cmp     NAMBUF
        bcc     num_process     ; X < len
        beq     num_process     ; X == len
        jmp     num_neg         ; X > len: all chars consumed
num_process:
        lda     NAMBUF,X
        cmp     #'0'
        bcc     num_bad
        cmp     #'9'+1
        bcc     num_digit
        cmp     #'A'
        bcc     num_bad
        cmp     #'Z'+1
        bcs     num_bad
        sec
        sbc     #'A'-10
        jmp     num_acc
num_digit:
        sec
        sbc     #'0'
num_acc:
        cmp     BASE
        bcs     num_bad         ; digit >= BASE
        ; result = result * BASE + digit (digit in A, save in SCR1)
        sta     SCR1
        jsr     num_mul_base
        clc
        lda     SVL
        adc     SCR1
        sta     SVL
        lda     SVH
        adc     #0
        sta     SVH
        inx
        jmp     num_loop
num_neg:
        lda     TMP1
        beq     num_done
        ; negate SV
        lda     #0
        sec
        sbc     SVL
        sta     SVL
        lda     #0
        sbc     SVH
        sta     SVH
num_done:
        lda     #1
        sta     NUMOK           ; parsed OK (SV = value)
        rts
num_bad:
        lda     #'?'
        jsr     WriteCharacter
        lda     #0
        sta     SVL
        sta     SVH
        sta     NUMOK           ; not a number
        rts

; num_mul_base: SV *= BASE (BASE is 10 or 16).
num_mul_base:
        lda     BASE
        cmp     #16
        beq     nmb_16
        ; *10 = (*8) + (*2)
        asl     SVL
        rol     SVH             ; SV = orig*2
        lda     SVL
        sta     SCR2
        lda     SVH
        sta     SCR3            ; SCR2/3 = orig*2
        asl     SVL
        rol     SVH
        asl     SVL
        rol     SVH             ; SV = orig*8
        lda     SVL
        clc
        adc     SCR2
        sta     SVL
        lda     SVH
        adc     SCR3
        sta     SVH             ; SV = orig*8 + orig*2 = orig*10
        rts
nmb_16:
        asl     SVL
        rol     SVH
        asl     SVL
        rol     SVH
        asl     SVL
        rol     SVH
        asl     SVL
        rol     SVH             ; SV *= 16
        rts

; --- Scheduler -------------------------------------------------
; Spec: /home/martin/src/ai/forth_cooperative_multitasking_specification.md
; TCB (54 cells = 108 bytes): +0 wake_at, +2 *semaphore,
; +4 *next_task, +6 priority, +8 DSP, +10 RSP, +12 DS_bottom
; (22 cells at even offsets +12..+54; loop depth byte at +55,
; loop frames +58..+73, sentinel +74, frame count +75),
; +76 RS_bottom (32 bytes).
;
; Subroutine-threading mapping (see DESIGN.md): the hardware
; stack is shared, so W_MS copies the yielding task's whole
; hardware-stack segment (SP+1..$01FF) into its private RS_bottom
; (+76..+107, byte count at +75), resets SP to $FF, and restores
; the segment from RS_bottom on resume before RTSing.  Saving
; only the top return address interleaved frames when a task
; yielded from inside a colon word: the resuming task's next RTS
; would pop the *other* task's frame.  DSP is stored as-is
; (points at top stored element) and load_context does POP(TOS),
; matching the spec's load_context.  First dispatch is detected
; by a $FF sentinel at TCB+74 (the one unused byte between the
; loop frames and the saved-frame count at +75 -- +56/+57 hold
; the primed xt, so a sentinel at +57 would clobber its high
; byte); POP loads the xt into TOS, and RS_bottom is primed
; with TASK_ENTRY-1 (count 2) so first dispatch is just a
; restore+RTS.  RSP at +10 records the RS_bottom base (+76).
TCB_INIT_ASM:
        ; PTRL/H = task, SVL/H = xt
        ldy     #0
        lda     #0
        sta     (PTRL),Y        ; wake_at = 0
        iny
        sta     (PTRL),Y
        iny
        sta     (PTRL),Y        ; *semaphore = 0
        iny
        sta     (PTRL),Y
        iny
        sta     (PTRL),Y        ; *next_task = 0
        iny
        sta     (PTRL),Y
        iny
        lda     #10
        sta     (PTRL),Y        ; priority = 10 (default)
        iny
        lda     #0
        sta     (PTRL),Y
        ; DSP = task+56 at +8.  task+55 is the loop-frame depth
        ; byte (odd offset: stack cells are at even offsets and
        ; the prime cell writes +56/+57 only) and task+58..+73
        ; hold up to 8 loop frames (2 bytes each, the DSPL at
        ; DO entry).  The data stack grows down from +56; its
        ; first PUSH stores at +54/+55, so the depth byte is
        ; written once with the primed TOS (0) and is only
        ; safe while DSP stays <= +54 (a full drain back to
        ; +56 and a further PUSH would clobber it).
        clc
        lda     PTRL
        adc     #56
        sta     SCR1
        lda     PTRH
        adc     #0
        sta     SCR2
        ldy     #8
        lda     SCR1
        sta     (PTRL),Y
        iny
        lda     SCR2
        sta     (PTRL),Y
        ; RSP = task+76 (RS_bottom base) at +10; the saved
        ; hardware-stack segment and its byte count live at
        ; +76..+107 and +75 respectively (see W_MS).
        clc
        lda     PTRL
        adc     #76
        sta     SCR1
        lda     PTRH
        adc     #0
        sta     SCR2
        ldy     #10
        lda     SCR1
        sta     (PTRL),Y
        iny
        lda     SCR2
        sta     (PTRL),Y
        ; zero loop-frame depth byte (+55) and frames (+58..+73)
        ldy     #55
        lda     #0
zi_lp:   sta     (PTRL),Y
        iny
        cpy     #74
        bne     zi_lp
        ; prime DS cell at +56 with xt
        ldy     #56
        lda     SVL
        sta     (PTRL),Y
        iny
        lda     SVH
        sta     (PTRL),Y
        ; first-dispatch sentinel at +74 (unused byte; NOT +57,
        ; which is the xt's high byte written just above)
        ldy     #74
        lda     #$FF
        sta     (PTRL),Y
        ; prime RS frame TASK_ENTRY-1 at +76 (low), +77 (high),
        ; with saved byte count 2 at +75: first dispatch restores
        ; this one frame and RTSes into TASK_ENTRY.
        ldy     #75
        lda     #2
        sta     (PTRL),Y
        lda     #<TASK_ENTRY
        bne     te_low
        lda     #>TASK_ENTRY
        sec
        sbc     #1
        sta     SCR1
        lda     #$FF
        ldy     #76
        sta     (PTRL),Y
        iny
        lda     SCR1
        sta     (PTRL),Y
        rts
te_low: sec
        sbc     #1
        ldy     #76
        sta     (PTRL),Y
        iny
        lda     #>TASK_ENTRY
        sta     (PTRL),Y
        rts

W_TCB_INIT:
        ; ( task_addr xt -- task_addr ) prime the TCB, leave task_addr.
        jsr     POP             ; SV = xt, TOS = task_addr
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2            ; SCR1/2 = xt
        jsr     POP             ; SV = task_addr
        lda     SVL
        sta     PTRL
        lda     SVH
        sta     PTRH
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     TCB_INIT_ASM
        lda     PTRL
        sta     SVL
        lda     PTRH
        sta     SVH
        jsr     PUSH            ; task_addr back on TOS
        rts

TASK_ENTRY:
        jmp     (TASK_XT)

TASK_EXIT:
        ; unlink CUR_TASK from the priority list
        lda     #0
        sta     SCR1
        sta     SCR2            ; prev = 0
        lda     FIRST_TASK
        sta     PTRL
        lda     FIRST_TASK+1
        sta     PTRH            ; node = FIRST_TASK
te_loop:
        lda     PTRL
        ora     PTRH
        beq     te_done
        lda     PTRL
        cmp     CUR_TASK
        bne     te_adv
        lda     PTRH
        cmp     CUR_TASK+1
        bne     te_adv
        ; found: prev->next = node->next (or FIRST_TASK = node->next)
        ldy     #4
        lda     (PTRL),Y
        sta     SCR3
        ldy     #5
        lda     (PTRL),Y
        sta     SCR4            ; SCR3/4 = node->next
        lda     SCR1
        ora     SCR2
        bne     te_link
        lda     SCR3
        sta     FIRST_TASK
        lda     SCR4
        sta     FIRST_TASK+1
        jmp     te_done
te_link:
        ldy     #4
        lda     SCR3
        sta     (SCR1),Y
        ldy     #5
        lda     SCR4
        sta     (SCR1),Y
        jmp     te_done
te_adv:
        lda     PTRL
        sta     SCR1
        lda     PTRH
        sta     SCR2            ; prev = node
        ldy     #4
        lda     (PTRL),Y
        sta     SCR3
        ldy     #5
        lda     (PTRL),Y
        sta     SCR4
        lda     SCR3
        sta     PTRL
        lda     SCR4
        sta     PTRH            ; node = node->next
        jmp     te_loop
te_done:
        ; Push the delay like every other W_MS caller: the save stores
        ; DSP pointing at the stored element below TOS and the resume
        ; POPs it back, so setting TOSL/TOSH by hand and jumping
        ; straight into W_MS would drift DSP by +2 per yield.
        lda     #0
        sta     SVL
        sta     SVH
        jsr     PUSH
        jsr     W_MS            ; yield forever (unlinked)

W_MS:
        ; ( n -- ) TOS = delay in ms.  Save context, scan the
        ; priority list, resume the first ready task.
        ; CALLER CONTRACT: n must be PUSHed (as PAUSE's literal 0 is),
        ; not loaded into TOSL/TOSH by hand.  The save stores DSP
        ; pointing at the element below TOS and load_context POPs it
        ; back; a hand-set TOS leaves DSP pointing at an empty cell
        ; and every resume drifts DSP by +2 (eventually into the RS
        ; segment and the next TCB).  TASK_EXIT, the REPL's PAUSE
        ; and the self-test yields all PUSH their 0 first.
        jsr     GET_MS          ; SV = now
        clc
        lda     SVL
        adc     TOSL
        sta     SCR1
        lda     SVH
        adc     TOSH
        sta     SCR2            ; SCR1/2 = wake_at
        lda     CUR_TASK
        sta     PTRL
        lda     CUR_TASK+1
        sta     PTRH
        ldy     #0
        lda     SCR1
        sta     (PTRL),Y        ; CUR->wake_at
        iny
        lda     SCR2
        sta     (PTRL),Y
        ; --- save the whole hardware-stack segment ---
        ; SP points at the high byte of this JSR's return address.
        ; Copy SP+1..$01FF into RS_bottom (+76..+107, first byte =
        ; top frame low byte), byte count -> +75, then reset SP
        ; to $FF so the next task pushes onto a clean stack.
        ; RS holds 32 bytes (16 return addresses); deeper stacks
        ; keep only the 32 most recent bytes.
        ; tsx (SP -> X), NOT txs (X -> SP): reading SP must not
        ; clobber it with stale X.
        tsx
        txa
        sta     SCR1            ; SP low (SP high is $01)
        clc
        lda     SCR1
        adc     #1
        sta     PTRL
        lda     #$01
        adc     #0
        sta     PTRH            ; PTRL/H = SP+1
        clc
        lda     CUR_TASK
        adc     #76
        sta     SCR3
        lda     CUR_TASK+1
        adc     #0
        sta     SCR4            ; SCR3/4 = RS_bottom dest
        lda     #0
        sta     TMP1            ; byte count
ms_save_lp:
        ldy     #0
        lda     (PTRL),Y
        sta     (SCR3),Y
        inc     TMP1
        inc     SCR3
        bne     ms_save_dok
        inc     SCR4
ms_save_dok:
        inc     PTRL
        bne     ms_save_sok
        inc     PTRH
ms_save_sok:
        lda     PTRH
        cmp     #$01
        bne     ms_save_done    ; past $01FF
        lda     TMP1
        cmp     #32
        bcs     ms_save_done    ; RS_bottom full
        jmp     ms_save_lp
ms_save_done:
        lda     CUR_TASK
        sta     PTRL
        lda     CUR_TASK+1
        sta     PTRH
        ldy     #75
        lda     TMP1
        sta     (PTRL),Y        ; saved frame byte count
        ldx     #$FF
        txs                     ; clean shared stack
        ; save DSP as-is (points at top stored element)
        ldy     #8
        lda     DSPL
        sta     (PTRL),Y
        iny
        lda     DSPH
        sta     (PTRL),Y
        ; pause-yield rule: remember the yielding task and skip it
        ; once on the first scan pass (see DESIGN.md)
        lda     CUR_TASK
        sta     YLD_TASK
        lda     CUR_TASK+1
        sta     YLD_TASK+1
        lda     #1
        sta     MS_SKIP
        jmp     ms_scan_body
ms_scan:   lda     #0
        sta     MS_SKIP
ms_scan_body:
        jsr     GET_MS          ; SV = now
        lda     SVL
        sta     NOWL
        lda     SVH
        sta     NOWN
        lda     FIRST_TASK
        sta     TMP_TASK
        lda     FIRST_TASK+1
        sta     TMP_TASK+1
        lda     #$FF
        sta     FWAKE
        sta     FWAKH           ; FWAKE = $FFFF: only time-not-ready
                                ; tasks (ms_not_ready) lower it; a
                                ; semaphore-blocked task keeps its
                                ; wake_at out of FWAKE, so a gated
                                ; task (the REPL, *UNREAD == 0)
                                ; cannot force a busy rescan while
                                ; another task is sleeping.
ms_loop:
        ; pause-yield rule: skip the yielding task once (first pass)
        lda     MS_SKIP
        beq     ms_check_time
        lda     TMP_TASK
        cmp     YLD_TASK
        bne     ms_check_time
        lda     TMP_TASK+1
        cmp     YLD_TASK+1
        bne     ms_check_time
        lda     #0
        sta     MS_SKIP
        ; Fold the skipped task's wake_at into FWAKE before moving
        ; on: otherwise, when the yielding task is the only ready
        ; one (a REPL PAUSE while a peer sleeps 1000 ms), the scan
        ; reaches the end of the list with FWAKE still holding the
        ; sleeper's future wake_at and drops into ms_sleep for the
        ; whole sleep -- starving the REPL (and spinning on GET_MS)
        ; even though the yielding task is ready now.  With its own
        ; wake_at tracked, the end-of-list test rescans immediately
        ; and redispatches it.  ms_not_ready does the min-track and
        ; falls through to ms_next.
        jmp     ms_not_ready
ms_check_time:
        ; time eligibility: (NOW - wake_at) carry set => NOW >= wake_at
        ldy     #0
        lda     NOWL
        sec
        sbc     (TMP_TASK),Y
        iny
        lda     NOWN
        sbc     (TMP_TASK),Y
        bcs     ms_check_sem
        jmp     ms_not_ready
ms_check_sem:
        ; semaphore check: 0 = ready, else *sem != 0
        ldy     #2
        lda     (TMP_TASK),Y
        sta     SCR1
        iny
        lda     (TMP_TASK),Y
        sta     SCR2
        lda     SCR1
        ora     SCR2
        beq     ms_ready
        ldy     #0
        lda     (SCR1),Y
        bne     ms_ready
        jmp     ms_next         ; semaphore-blocked: do NOT fold
                                ; wake_at into FWAKE (see above)
ms_ready:
        lda     TMP_TASK
        sta     CUR_TASK
        lda     TMP_TASK+1
        sta     CUR_TASK+1
        ldy     #8
        lda     (TMP_TASK),Y
        sta     DSPL
        iny
        lda     (TMP_TASK),Y
        sta     DSPH
        jsr     POP             ; TOS = saved top (or primed xt)
        ldy     #74
        lda     (TMP_TASK),Y
        cmp     #$FF
        bne     ms_resume
        ; first dispatch: TASK_XT = TOS, TOS = 0, DSP = task+56
        lda     #0
        sta     (TMP_TASK),Y
        lda     TOSL
        sta     TASK_XT
        lda     TOSH
        sta     TASK_XT+1
        lda     #0
        sta     TOSL
        sta     TOSH
        clc
        lda     TMP_TASK
        adc     #56
        sta     DSPL
        lda     TMP_TASK+1
        adc     #0
        sta     DSPH
ms_resume:
        ; Restore the saved hardware-stack segment from RS_bottom
        ; into $0100..$01FF (top frame at SP+1), then RTS pops
        ; the first saved frame -- the MS return address, or
        ; TASK_ENTRY-1 on first dispatch.
        ldy     #75
        lda     (TMP_TASK),Y
        sta     TMP1            ; byte count
        lda     #$FF
        sec
        sbc     TMP1
        tax
        txs                     ; SP = $FF - count
        lda     #0
        sec
        sbc     TMP1
        sta     PTRL
        lda     #$02
        sbc     #0
        sta     PTRH            ; PTRL/H = $0200 - count = SP+1
        clc
        lda     TMP_TASK
        adc     #76
        sta     SCR3
        lda     TMP_TASK+1
        adc     #0
        sta     SCR4            ; SCR3/4 = RS_bottom source
        lda     TMP1
        beq     ms_resume_rts   ; unreachable (count >= 2)
ms_res_lp:
        ldy     #0
        lda     (SCR3),Y
        sta     (PTRL),Y
        inc     PTRL
        bne     ms_res_dok
        inc     PTRH
ms_res_dok:
        inc     SCR3
        bne     ms_res_sok
        inc     SCR4
ms_res_sok:
        dec     TMP1
        bne     ms_res_lp
ms_resume_rts:
        rts
ms_not_ready:
        ; track minimum wake_at
        ldy     #0
        lda     (TMP_TASK),Y
        sec
        sbc     FWAKE
        iny
        lda     (TMP_TASK),Y
        sbc     FWAKH
        bcs     ms_next         ; wake_at >= FWAKE
        ldy     #0
        lda     (TMP_TASK),Y
        sta     FWAKE
        iny
        lda     (TMP_TASK),Y
        sta     FWAKH
ms_next:
        ; next_task == 0 ?
        ldy     #4
        lda     (TMP_TASK),Y
        sta     SCR1
        ldy     #5
        lda     (TMP_TASK),Y
        sta     SCR2
        lda     SCR1
        ora     SCR2
        bne     ms_have_next
        ; end of list: if FWAKE > NOW, busy-wait until FWAKE
        lda     NOWL
        sec
        sbc     FWAKE
        lda     NOWN
        sbc     FWAKH
        bcs     ms_rescan       ; NOW >= FWAKE: rescan immediately
        jmp     ms_sleep
ms_rescan:
        jmp     ms_scan
ms_sleep:
        jsr     GET_MS
        lda     SVL
        sec
        sbc     FWAKE
        lda     SVH
        sbc     FWAKH
        bcs     ms_sleep_done   ; reached FWAKE
        jmp     ms_sleep
ms_sleep_done:
        jmp     ms_scan
ms_have_next:
        lda     SCR1
        sta     TMP_TASK
        lda     SCR2
        sta     TMP_TASK+1
        jmp     ms_loop

; --- Compiler emission helpers --------------------------------
; All take their value in SVL/SVH and append to DP.
EMIT_BYTE:
        ldy     #0
        sta     (DPL),Y
        inc     DPL
        bne     eb_done
        inc     DPH
eb_done: rts

EMIT_WORD:
        ldy     #0
        lda     SVL
        sta     (DPL),Y
        iny
        lda     SVH
        sta     (DPL),Y
        clc
        lda     DPL
        adc     #2
        sta     DPL
        bcc     ew_done
        inc     DPH
ew_done: rts

EMIT_JSR:
        lda     #$20            ; JSR opcode
        jsr     EMIT_BYTE
        jsr     EMIT_WORD
        rts

; EMIT_LITERAL: emit the 11-byte literal-push sequence for SV.
EMIT_LITERAL:
        lda     #$A9            ; LDA #lo
        jsr     EMIT_BYTE
        lda     SVL
        jsr     EMIT_BYTE
        lda     #$85            ; STA SVL
        jsr     EMIT_BYTE
        lda     #$04            ; address of SVL
        jsr     EMIT_BYTE
        lda     #$A9            ; LDA #hi
        jsr     EMIT_BYTE
        lda     SVH
        jsr     EMIT_BYTE
        lda     #$85            ; STA SVH
        jsr     EMIT_BYTE
        lda     #$05            ; address of SVH
        jsr     EMIT_BYTE
        lda     #$20            ; JSR PUSH
        jsr     EMIT_BYTE
        lda     #<PUSH
        jsr     EMIT_BYTE
        lda     #>PUSH
        jsr     EMIT_BYTE
        rts

; PATCH_WORD: PTRL/H = address of a .word cell, SV = new value.
PATCH_WORD:
        ldy     #0
        lda     SVL
        sta     (PTRL),Y
        iny
        lda     SVH
        sta     (PTRL),Y
        rts

; Fixup stack (RAM at $0200, 16 entries of 2 bytes).
FIX_PUSH:
        ldy     #0
        lda     SVL
        sta     (FIXL),Y
        iny
        lda     SVH
        sta     (FIXL),Y
        clc
        lda     FIXL
        adc     #2
        sta     FIXL
        bcc     fp_done
        inc     FIXH
fp_done: rts

FIX_POP:
        sec
        lda     FIXL
        sbc     #2
        sta     FIXL
        lda     FIXH
        sbc     #0
        sta     FIXH
        ldy     #0
        lda     (FIXL),Y
        sta     SVL
        iny
        lda     (FIXL),Y
        sta     SVH
        rts

; WRITE_HEADER: NAMBUF name, flags in SCR1.  Writes
; [link][len|flags][name][cfa] at DP, updates LAST, advances DP
; past the header.  CFA = DP after the header (body start).
WRITE_HEADER:
        ldy     #0
        lda     LASTL
        sta     (DPL),Y
        iny
        lda     LASTH
        sta     (DPL),Y
        ldy     #2
        lda     NAMBUF
        ora     SCR1
        sta     (DPL),Y
        ldx     #1
        ldy     #3
        lda     NAMBUF
        sta     SCR1            ; chars remaining
wh_name: lda     NAMBUF,X
        sta     (DPL),Y
        inx
        iny
        dec     SCR1
        bne     wh_name
wh_cfa:  lda     NAMBUF
        clc
        adc     #5              ; offset = 5 + len
        sta     SCR1
        lda     DPL
        adc     SCR1
        sta     SCR1            ; CFA = DP + 5 + len (body start)
        lda     DPH
        adc     #0
        sta     SCR2
        lda     SCR1
        sta     (DPL),Y
        iny
        lda     SCR2
        sta     (DPL),Y
        lda     DPL
        sta     LASTL
        lda     DPH
        sta     LASTH
        lda     NAMBUF
        clc
        adc     #5
        sta     SCR1
        lda     DPL
        adc     SCR1
        sta     DPL
        lda     DPH
        adc     #0
        sta     DPH
        rts

; --- Runtime compiler words ------------------------------------
W_COLON:
        jsr     W_WORD
        lda     NAMBUF
        beq     col_err
        lda     #$80            ; colon flag
        sta     SCR1
        jsr     WRITE_HEADER
        lda     #1
        sta     STATE
        sta     COMPFLG
        lda     #<FIXSTACK
        sta     FIXL
        lda     #>FIXSTACK
        sta     FIXH
        rts
col_err: lda     #'?'
        jsr     WriteCharacter
        rts

W_SEMI:
        lda     #$60            ; RTS
        jsr     EMIT_BYTE
        lda     #0
        sta     STATE
        sta     COMPFLG
        rts

W_IF:
        jsr     emit_0branch_ph ; JSR W_0BRANCH16 + placeholder, push fixup
        rts
emit_0branch_ph:
        lda     SVL
        sta     TMP1
        lda     SVH
        sta     TMP2            ; save SV (unused here, keep habit)
        lda     #<W_0BRANCH16
        sta     SVL
        lda     #>W_0BRANCH16
        sta     SVH
        jsr     EMIT_JSR
        lda     DPL
        sta     SCR1
        lda     DPH
        sta     SCR2            ; placeholder address
        lda     #0
        sta     SVL
        sta     SVH
        jsr     EMIT_WORD
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     FIX_PUSH
        rts

W_THEN:
        jsr     FIX_POP         ; SV = placeholder address
        lda     SVL
        sta     PTRL
        lda     SVH
        sta     PTRH
        lda     DPL
        sta     SVL
        lda     DPH
        sta     SVH
        jsr     PATCH_WORD
        rts

W_ELSE:
        lda     #<W_BRANCH16
        sta     SVL
        lda     #>W_BRANCH16
        sta     SVH
        jsr     EMIT_JSR
        lda     DPL
        sta     SCR1
        lda     DPH
        sta     SCR2            ; ELSE placeholder address
        lda     #0
        sta     SVL
        sta     SVH
        jsr     EMIT_WORD
        jsr     FIX_POP         ; SV = IF placeholder
        lda     SVL
        sta     PTRL
        lda     SVH
        sta     PTRH
        lda     DPL
        sta     SVL
        lda     DPH
        sta     SVH
        jsr     PATCH_WORD      ; IF placeholder = ELSE target
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     FIX_PUSH        ; push ELSE placeholder
        rts

W_BEGIN:
        lda     DPL
        sta     SVL
        lda     DPH
        sta     SVH
        jsr     FIX_PUSH
        rts

W_UNTIL:
        jsr     FIX_POP         ; SV = loop start
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2
        lda     #<W_0BRANCH16
        sta     SVL
        lda     #>W_0BRANCH16
        sta     SVH
        jsr     EMIT_JSR
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     EMIT_WORD
        rts

W_DO_W:
        lda     #<W_DO
        sta     SVL
        lda     #>W_DO
        sta     SVH
        jsr     EMIT_JSR
        clc
        lda     DPL
        adc     #2
        sta     SCR1
        lda     DPH
        adc     #0
        sta     SCR2            ; body start = DP+2
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     EMIT_WORD
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     FIX_PUSH        ; push body-start value
        rts

W_LOOP_W:
        lda     #<W_LOOP
        sta     SVL
        lda     #>W_LOOP
        sta     SVH
        jsr     EMIT_JSR
        lda     DPL
        sta     PTRL
        lda     DPH
        sta     PTRH            ; placeholder address
        lda     #0
        sta     SVL
        sta     SVH
        jsr     EMIT_WORD
        jsr     FIX_POP         ; SV = body start
        jsr     PATCH_WORD
        rts

; W_CREATE: header + stub (literal-push data address, JSR $0000
; placeholder that DOES> patches).  Data field starts at DP+14
; (11-byte literal + 3-byte JSR).  Pushes the stub address on the
; fixup stack for DOES>.
W_CREATE:
        jsr     W_WORD
        lda     NAMBUF
        beq     cr_err
        lda     #0
        sta     SCR1
        jsr     WRITE_HEADER
        lda     DPL
        sta     SCR1
        lda     DPH
        sta     SCR2            ; stub address
        clc
        lda     DPL
        adc     #14
        sta     SVL
        lda     DPH
        adc     #0
        sta     SVH             ; data field address = DP+14
        jsr     EMIT_LITERAL
        lda     #0
        sta     SVL
        sta     SVH
        jsr     EMIT_JSR        ; JSR $0000 placeholder (patched by DOES>)
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     FIX_PUSH        ; push stub address
        lda     #1
        sta     STATE
        sta     COMPFLG
        rts
cr_err:  lda     #'?'
        jsr     WriteCharacter
        rts

W_DOES:
        ; Patch the stub's JSR $0000 operand (stub+12: 11-byte literal,
        ; then JSR opcode at +11, operand at +12) with the body at DP.
        jsr     FIX_POP         ; SV = stub address
        lda     SVL
        sta     PTRL
        lda     SVH
        sta     PTRH
        clc
        lda     PTRL
        adc     #12
        sta     PTRL
        lda     PTRH
        adc     #0
        sta     PTRH            ; PTRL/H = stub+12 (JSR operand)
        ldy     #0
        lda     DPL
        sta     (PTRL),Y        ; JSR body (DP), low
        iny
        lda     DPH
        sta     (PTRL),Y        ; high
        rts

W_VARIABLE:
        jsr     W_WORD
        lda     NAMBUF
        beq     cr_err
        lda     #0
        sta     SCR1
        jsr     WRITE_HEADER
        clc
        lda     DPL
        adc     #12             ; data field = DP+12 (11-byte literal + RTS)
        sta     SVL
        lda     DPH
        adc     #0
        sta     SVH
        jsr     EMIT_LITERAL
        lda     #$60
        jsr     EMIT_BYTE       ; RTS
        ldy     #0
        lda     #0
        sta     (DPL),Y
        iny
        sta     (DPL),Y         ; 2-byte data field, zeroed
        clc
        lda     DPL
        adc     #2
        sta     DPL
        bcc     var_done
        inc     DPH
var_done: rts

W_CONSTANT:
        jsr     POP             ; SV = value
        jsr     W_WORD
        lda     NAMBUF
        beq     cr_err
        lda     #0
        sta     SCR1
        jsr     WRITE_HEADER
        jsr     EMIT_LITERAL
        lda     #$60
        jsr     EMIT_BYTE
        rts

W_IMMEDIATE:
        ldy     #2
        lda     (LASTL),Y
        ora     #$40
        sta     (LASTL),Y
        rts

W_LBRACKET:
        lda     #0
        sta     STATE
        rts

W_RBRACKET:
        lda     #1
        sta     STATE
        rts

W_TICK:
        jsr     W_WORD
        lda     NAMBUF
        beq     tick_err
        jsr     W_FIND
        lda     FNDOK
        beq     tick_err
        lda     FCDL
        sta     SVL
        lda     FCDH
        sta     SVH
        lda     COMPFLG
        bne     tick_compile
        jsr     PUSH
        rts
tick_compile:
        jsr     EMIT_LITERAL
        rts
tick_err:
        lda     #'?'
        jsr     WriteCharacter
        rts

W_LITERAL:
        lda     STATE
        beq     lit_done
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     EMIT_LITERAL
        jsr     W_DROP
lit_done: rts

W_COMMA:
        ; ( byte -- ) store low byte of TOS at DP, DP++
        lda     TOSL
        jsr     EMIT_BYTE
        jsr     W_DROP
        rts

; --- File primitives (kernel group 3, channel forms) ----------
; API order: params -> function -> command.  Push API_ERROR.
W_FOPEN:
        ; ( addr channel mode -- err )
        jsr     POP             ; SV = mode
        lda     SVL
        sta     SCR1            ; save mode
        jsr     POP             ; SV = channel, TOS = addr
        ldy     #0
        lda     SVL
        sta     API_PARAMETERS,Y        ; param 0 = channel
        ldy     #1
        lda     TOSL
        sta     API_PARAMETERS,Y        ; param 1 = addr lo
        iny
        lda     TOSH
        sta     API_PARAMETERS,Y        ; param 2 = addr hi
        jsr     POP             ; discard addr: ( -- err ) below
        ldy     #3
        lda     SCR1
        sta     API_PARAMETERS,Y        ; param 3 = mode
        lda     #4
        sta     API_FUNCTION
        lda     #GRP_FILEIO
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_ERROR
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        rts

W_FCLOSE:
        jsr     POP             ; SV = channel
        ldy     #0
        lda     SVL
        sta     API_PARAMETERS,Y
        lda     #5
        sta     API_FUNCTION
        lda     #GRP_FILEIO
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_ERROR
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        rts

; Shared transfer helper: stack ( channel addr count -- actual ).
; Register A on entry selects function 8 (read) or 9 (write).
file_xfer:
        pha                     ; save function number
        jsr     POP             ; SV = count
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2            ; SCR1/2 = count
        jsr     POP             ; SV = addr, TOS = channel
        ldy     #0
        lda     TOSL
        sta     API_PARAMETERS,Y        ; param 0 = channel (TOS, not SV!)
        ldy     #1
        lda     SVL
        sta     API_PARAMETERS,Y        ; param 1 = addr lo (SV)
        iny
        lda     SVH
        sta     API_PARAMETERS,Y        ; param 2 = addr hi (SV)
        jsr     POP             ; discard channel (TOS): PUSH below
                                ; must land on the caller's stack
        ldy     #3
        lda     SCR1
        sta     API_PARAMETERS,Y        ; param 3 = count lo
        iny
        lda     SCR2
        sta     API_PARAMETERS,Y        ; param 4 = count hi
        pla
        sta     API_FUNCTION
        lda     #GRP_FILEIO
        sta     API_COMMAND
        jsr     WaitMessage
        ldy     #3
        lda     API_PARAMETERS,Y
        sta     SVL
        iny
        lda     API_PARAMETERS,Y
        sta     SVH             ; SV = actual count
        jsr     PUSH
        rts

W_FREAD:
        lda     #8
        jmp     file_xfer

W_FWRITE:
        lda     #9
        jmp     file_xfer

; --- REPL -------------------------------------------------------
; JMP_PTR: trampoline -- jmp (PTRL/H), returning to the caller
; of the jsr that called it when the target RTSes.
JMP_PTR:
        jmp     (PTRL)

EXEC_LINE:
        lda     #0
        sta     INOFF
        ; NUMPEND is deliberately not reset here: a pending literal
        ; at the end of one line must flush when the next word
        ; arrives on the following line (multi-line definitions).
el_loop:
        jsr     W_WORD
        lda     NAMBUF
        bne     el_next
        jmp     el_done
el_next:
        jsr     W_FIND
        lda     FNDOK
        bne     el_found
        jsr     W_NUMBER
        lda     NUMOK
        beq     el_loop         ; unknown word (not a number):
                                ; push nothing -- pushing SV=0
                                ; here corrupted callers' stacks
                                ; (e.g. INCLUDE's src pointer)
        lda     STATE
        bne     el_num_compile
        jsr     PUSH            ; interpret: push the number
        jmp     el_loop
el_num_compile:
        ; a previous pending number must be flushed first, or it is
        ; stranded on the data stack (e.g. `3 0 DO` lost the 3).
        ; SV holds the new number (from W_NUMBER) -- park it first,
        ; the flush overwrites SV with the pending number.
        lda     SVL
        sta     TMP1
        lda     SVH
        sta     TMP2
        lda     NUMPEND
        bne     enc_flush
        jmp     enc_push
enc_flush:
        lda     #0
        sta     NUMPEND
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     EMIT_LITERAL
        jsr     W_DROP
        lda     TMP1
        sta     SVL
        lda     TMP2
        sta     SVH
enc_push:
        jsr     PUSH            ; compile: push, flag as pending
        lda     #1
        sta     NUMPEND
        jmp     el_loop
el_found:
        ; `,` with a pending number stores the byte directly
        lda     FCDL
        cmp     #<W_COMMA
        bne     el_flush_check
        lda     FCDH
        cmp     #>W_COMMA
        bne     el_flush_check
        lda     NUMPEND
        beq     el_exec         ; no pending number: normal execute
        lda     TOSL
        jsr     EMIT_BYTE
        jsr     W_DROP
        lda     #0
        sta     NUMPEND
        jmp     el_loop
el_flush_check:
        lda     NUMPEND
        beq     el_dispatch
        lda     #0
        sta     NUMPEND
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     EMIT_LITERAL
        jsr     W_DROP
el_dispatch:
        lda     FCTY
        and     #$40
        bne     el_exec         ; immediate: execute now
        lda     STATE
        bne     el_compile
el_exec:
        lda     FCDL
        sta     PTRL
        lda     FCDH
        sta     PTRH
        jsr     JMP_PTR
        jmp     el_loop
el_compile:
        lda     FCDL
        sta     SVL
        lda     FCDH
        sta     SVH
        jsr     EMIT_JSR
        jmp     el_loop
el_done: rts

; --- REPL -------------------------------------------------------
; The REPL is a colon-word task (G_REPL in lib/repl.fth), not
; assembly: boot primes MAIN_TCB with its xt and points +2 at
; D_UNREAD, so W_MS gates it on unread input.  The keyboard
; producer G_KBD fills the input ring.  See lib/repl.fth.
;
; --- Static dictionary -----------------------------------------
; Header: [link:2][len|flags:1][name][cfa:2].  Flags: $40
; immediate, $80 colon.  Primitives are not colon definitions.
DEFW .macro pl, ln, cfa, nm
        .word \pl
        .byte \ln
        .text \nm
        .word \cfa
.endm

H_DUP:       DEFW 0,        3,        W_DUP,       "DUP"
H_DROP:      DEFW H_DUP,    4,        W_DROP,      "DROP"
H_SWAP:      DEFW H_DROP,   4,        W_SWAP,      "SWAP"
H_OVER:      DEFW H_SWAP,   4,        W_OVER,      "OVER"
H_NIP:       DEFW H_OVER,   3,        W_NIP,       "NIP"
H_PLUS:      DEFW H_NIP,    1,        W_PLUS,      "+"
H_MINUS:     DEFW H_PLUS,   1,        W_MINUS,     "-"
H_STAR:      DEFW H_MINUS,  1,        W_STAR,      "*"
H_SLASHMOD:  DEFW H_STAR,   4,        W_SLASHMOD,  "/MOD"
H_NEGATE:    DEFW H_SLASHMOD, 6,      W_NEGATE,    "NEGATE"
H_EQ:        DEFW H_NEGATE, 1,        W_EQ,        "="
H_ULT:       DEFW H_EQ,     2,        W_ULT,       "U<"
H_0EQ:       DEFW H_ULT,    2,        W_0EQ,       "0="
H_AT:        DEFW H_0EQ,    1,        W_AT,        "@"
H_STORE:     DEFW H_AT,     1,        W_STORE,     "!"
H_CFETCH:    DEFW H_STORE,  2,        W_CFETCH,    "C@"
H_CSTORE:    DEFW H_CFETCH, 2,        W_CSTORE,    "C!"
H_EMIT:      DEFW H_CSTORE, 4,        W_EMIT,      "EMIT"
H_KEY:       DEFW H_EMIT,   3,        W_KEY,       "KEY"
H_KEYQ:      DEFW H_KEY,    4,        W_KEYQ,      "KEY?"
H_MSQ:       DEFW H_KEYQ,   3,        W_MSQ,       "MS?"
H_MS:        DEFW H_MSQ,    2,        W_MS,        "MS"
H_TCB_INIT:  DEFW H_MS,     8,        W_TCB_INIT,  "TCB_INIT"
H_EXECUTE:   DEFW H_TCB_INIT, 7,      W_EXECUTE,   "EXECUTE"
H_WORD:      DEFW H_EXECUTE, 4,       W_WORD,      "WORD"
H_FIND:      DEFW H_WORD,   4,        W_FIND,      "FIND"
H_NUMBER:    DEFW H_FIND,   6,        W_NUMBER,    "NUMBER"
H_TICK:      DEFW H_NUMBER, 1,        W_TICK,      "'"
H_COMMA:     DEFW H_TICK,   1,        W_COMMA,     ","
H_LITERAL:   DEFW H_COMMA,  7|$40,    W_LITERAL,   "LITERAL"
H_COLON:     DEFW H_LITERAL, 1,       W_COLON,     ":"
H_SEMI:      DEFW H_COLON,  1|$40,    W_SEMI,      ";"
H_IF:        DEFW H_SEMI,   2|$40,    W_IF,       "IF"
H_ELSE:      DEFW H_IF,     4|$40,    W_ELSE,     "ELSE"
H_THEN:      DEFW H_ELSE,   4|$40,    W_THEN,     "THEN"
H_BEGIN:     DEFW H_THEN,   5|$40,    W_BEGIN,    "BEGIN"
H_UNTIL:     DEFW H_BEGIN,  5|$40,    W_UNTIL,   "UNTIL"
H_DO:        DEFW H_UNTIL,  2|$40,    W_DO_W,     "DO"
H_LOOP:      DEFW H_DO,     4|$40,    W_LOOP_W,   "LOOP"
H_I:         DEFW H_LOOP,   1,        W_I,        "I"
H_J:         DEFW H_I,      1,        W_J,        "J"
H_DOES:      DEFW H_J,      5|$40,    W_DOES,     "DOES>"
H_CREATE:    DEFW H_DOES,   6,        W_CREATE,   "CREATE"
H_VARIABLE:   DEFW H_CREATE, 8,        W_VARIABLE, "VARIABLE"
H_CONSTANT:   DEFW H_VARIABLE, 8,      W_CONSTANT, "CONSTANT"
H_IMMEDIATE:  DEFW H_CONSTANT, 9,      W_IMMEDIATE, "IMMEDIATE"
H_LBRACKET:   DEFW H_IMMEDIATE, 1|$40, W_LBRACKET, "["
H_RBRACKET:   DEFW H_LBRACKET, 1|$40, W_RBRACKET, "]"
H_FOPEN:      DEFW H_RBRACKET, 5,      W_FOPEN,    "FOPEN"
H_FCLOSE:     DEFW H_FOPEN,  6,       W_FCLOSE,   "FCLOSE"
H_FREAD:      DEFW H_FCLOSE, 5,       W_FREAD,    "FREAD"
H_FWRITE:     DEFW H_FREAD,  6,       W_FWRITE,   "FWRITE"
H_TASK_EXIT:  DEFW H_FWRITE,  9,        TASK_EXIT, "TASK_EXIT"
H_FILES:      DEFW H_TASK_EXIT, 5,      W_FILES,    "FILES"
H_EDIT:       DEFW H_FILES,    4,        W_EDIT,     "EDIT"

DICT_END = H_EDIT

; --- Main task TCB (static; primed by boot via TCB_INIT_ASM) ---
MAIN_TCB:
        .word 0                  ; +0 wake_at
        .word 0                  ; +2 *semaphore
        .word 0                  ; +4 *next_task
        .word REPL_PRIO          ; +6 priority (boot re-sets it after
                                 ; TCB_INIT_ASM's default of 10)
        .word MAIN_TCB+74        ; +8 DSP (overwritten by TCB_INIT_ASM)
        .word MAIN_TCB+76        ; +10 RSP (RS base; overwritten by
                                 ; TCB_INIT_ASM)
        .fill 64, 0              ; +12 DS_bottom
        .fill 32, 0              ; +76 RS_bottom

.if TESTBOOT
; --- Boot self-test (CI only, -D TESTBOOT=1) -------------------
; Drives the real entry points (TIB + EXEC_LINE) and checks TOS.
; Failing checks emit the test number in hex on the debug port;
; the banner FORTH SELF-TEST: PASS / FAIL goes there too, then a
; system reset (group 1 fn 7) exits the emulator under exitonreset.
TESTFAIL = $0300
SELF_TEST:
        ; Take over as MAIN_TCB (boot left CUR_TASK/FIRST_TASK on the
        ; KBD producer task) and unlink KBD from the list: headless
        ; tests drive MAIN_TCB via ST_YIELD and have no keyboard.
        ; MAIN_TCB's $FF sentinel is cleared here, as boot cleared
        ; it when it dispatched the REPL directly.
        lda     #<MAIN_TCB
        sta     FIRST_TASK
        sta     CUR_TASK
        lda     #>MAIN_TCB
        sta     FIRST_TASK+1
        sta     CUR_TASK+1
        lda     #<MAIN_TCB+56
        sta     DSPL
        lda     #>MAIN_TCB+56
        sta     DSPH
        lda     #0
        sta     TOSL
        sta     TOSH
        ldy     #74
        sta     MAIN_TCB,Y      ; clear first-dispatch sentinel
        lda     #<MAIN_TCB
        sta     PTRL
        lda     #>MAIN_TCB
        sta     PTRH
        ldy     #2
        lda     #0
        sta     (PTRL),Y        ; harness: MAIN_TCB+2 := 0 (always
        iny                     ; ready) -- boot's D_UNREAD gate
        sta     (PTRL),Y        ; would block every ST_YIELD here
        lda     #0
        sta     TESTFAIL
        lda     #'2'
        jsr     DBG_CHAR
        ; T01: 1 2 + -> 3
        lda     #<ST01
        sta     PTRL
        lda     #>ST01
        sta     PTRH
        jsr     ST_RUN
        lda     #3
        jsr     ST_CHECK
        ; T02: 10 3 - -> 7
        lda     #<ST02
        sta     PTRL
        lda     #>ST02
        sta     PTRH
        jsr     ST_RUN
        lda     #7
        jsr     ST_CHECK
        ; T03: 6 7 * -> 42
        lda     #<ST03
        sta     PTRL
        lda     #>ST03
        sta     PTRH
        jsr     ST_RUN
        lda     #42
        jsr     ST_CHECK
        ; T03b: direct W_STAR via PUSH: 6 7 * -> 42
        lda     #6
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        lda     #7
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        jsr     W_STAR
        lda     #42
        jsr     ST_CHECK
        ; T04: 100 7 /MOD -> rem 2, quot 14 (TOS=14, then DROP -> 2)
        lda     #<ST04
        sta     PTRL
        lda     #>ST04
        sta     PTRH
        jsr     ST_RUN
        lda     #14
        jsr     ST_CHECK
        lda     #<ST04B
        sta     PTRL
        lda     #>ST04B
        sta     PTRH
        jsr     ST_RUN          ; 100 7 /MOD DROP -> rem 2
        lda     #2
        jsr     ST_CHECK
        ; T05: 5 NEGATE -> -5
        lda     #<ST05
        sta     PTRL
        lda     #>ST05
        sta     PTRH
        jsr     ST_RUN
        lda     TOSL
        jsr     DBG_HEX
        lda     TOSH
        jsr     DBG_HEX
        lda     #13
        jsr     DBG_CHAR
        lda     #$FF
        jsr     ST_CHECK_HI
        lda     #$FB
        jsr     ST_CHECK

        ; T06: : SQUARE DUP * ; 9 SQUARE -> 81
        lda     #<ST06A
        sta     PTRL
        lda     #>ST06A
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST06B
        sta     PTRL
        lda     #>ST06B
        sta     PTRH
        jsr     ST_RUN
        lda     #81
        jsr     ST_CHECK
        ; T07: IF true branch
        lda     #<ST07
        sta     PTRL
        lda     #>ST07
        sta     PTRH
        jsr     ST_RUN
        lda     #42
        jsr     ST_CHECK
        ; T08: IF false branch
        lda     #<ST08
        sta     PTRL
        lda     #>ST08
        sta     PTRH
        jsr     ST_RUN
        lda     #99
        jsr     ST_CHECK
        ; T09: DO/LOOP counting via VARIABLE
        lda     #<ST09A
        sta     PTRL
        lda     #>ST09A
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST09B
        sta     PTRL
        lda     #>ST09B
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST09C
        sta     PTRL
        lda     #>ST09C
        sta     PTRH
        jsr     ST_RUN
        lda     #3
        jsr     ST_CHECK
        ; T10: DO/LOOP with I
        lda     #<ST10A
        sta     PTRL
        lda     #>ST10A
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST10B
        sta     PTRL
        lda     #>ST10B
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST10C
        sta     PTRL
        lda     #>ST10C
        sta     PTRH
        jsr     ST_RUN
        lda     #3
        jsr     ST_CHECK
        ; T11: DOES> array cell
        lda     #<ST11
        sta     PTRL
        lda     #>ST11
        sta     PTRH
        jsr     ST_RUN
        lda     #5
        lda     #'3'
        jsr     DBG_CHAR
        ; T12: priority order -- B (prio 1) before A (prio 2).
        ; B: SEQ=1, yield, SEQ=2, exit.  A: SEQ=9, yield, SEQ=8,
        ; exit.  Correct order ends with SEQ=8; inverted ends 2.
        lda     #<TASK_B_BODY
        sta     PTRL
        lda     #>TASK_B_BODY
        sta     PTRH
        lda     #1
        jsr     ST_ALLOC_TASK
        lda     #<TASK_A_BODY
        sta     PTRL
        lda     #>TASK_A_BODY
        sta     PTRH
        lda     #2
        jsr     ST_ALLOC_TASK
        lda     #0
        sta     SEQ
        jsr     ST_YIELD         ; dispatch through the scheduler
        lda     #8
        cmp     SEQ
        bne     t12_bad
        ; T13: semaphore gate -- G (prio 1) blocked while SEMG=0,
        ; runs once SEMG=1 (SEQ=7).
        lda     #0
        sta     SEMG
        lda     #<TASK_G_BODY
        sta     PTRL
        lda     #>TASK_G_BODY
        sta     PTRH
        lda     #1
        jsr     ST_ALLOC_TASK
        ; point G's semaphore field at SEMG (task addr in SCR1/SCR2)
        ldy     #2
        lda     #<SEMG
        sta     (SCR1),Y
        iny
        lda     #>SEMG
        sta     (SCR1),Y
        lda     #0
        sta     SEQ
        jsr     ST_YIELD         ; G blocked on semaphore: main resumes
        lda     #0
        cmp     SEQ
        bne     t13_bad
        lda     #1
        sta     SEMG
        jsr     ST_YIELD         ; G now runs: SEQ=7
        lda     #7
        cmp     SEQ
        bne     t13_bad
        jmp     t13_ok
t13_bad: jmp     st_fail_tramp
t12_bad: jmp     st_fail_tramp
t13_ok:
        ; T14: multi-line definition -- compile state and the
        ; pending literal must survive across EXEC_LINE calls:
        ; `: MULTI` Enter `1 +` Enter `;` Enter, then 41 MULTI -> 42
        lda     #<ST14A
        sta     PTRL
        lda     #>ST14A
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST14B
        sta     PTRL
        lda     #>ST14B
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST14C
        sta     PTRL
        lda     #>ST14C
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST14D
        sta     PTRL
        lda     #>ST14D
        sta     PTRH
        jsr     ST_RUN
        lda     #42
        jsr     ST_CHECK
        ; T15: low-priority REPL task (MAIN_TCB priority 100)
        ; resumes after a higher-priority spawned task yields,
        ; with its data stack (sentinel value + DSP) intact.
        ; The spawned task yields from inside a subroutine, the
        ; nested-yield case the RS-segment copy in W_MS covers.
        jsr     ST_T15
        ; T16: Forth-level spawn through the real REPL path --
        ; define TICKY, `SPAWN-PRIO` it from a line, and confirm
        ; the low-priority main task resumes after it yields.
        jsr     ST_T16
        ; T17: the exact REPL line from the bug report must compile
        ; (STATE/NUMPEND clear, T1 header linked), and a finite
        ; BEGIN..UNTIL sibling with MS must execute and leave the
        ; data stack intact.
        jsr     ST_T17
        ; T18: WORDS must not corrupt the state the next line
        ; needs (STATE/NUMPEND/LAST/DP/DSP/BASE), and the exact
        ; line must still compile afterwards.
        jsr     ST_T18
        ; T19: input-ring semaphore gate (lib/repl.fth): IN-PUT
        ; bumps UNREAD, a task gated on D_UNREAD stays blocked at
        ; 0 and runs at 1, IN-GET returns the buffered byte.
        jsr     ST_T19
        ; T20: REPL_CHAR stores into TIB at 1281+TIBLEN and
        ; increments TIBLEN (isolation for the live REPL flow).
        jsr     ST_T20
        ; T21: REPL_CHAR across a PAUSE (live-flow shape: the
        ; REPL yields between characters).
        jsr     ST_T21
        ; T22: FILES helpers -- write a fixture, FB_SCAN it, select
        ; it, FB_LOADPV into $C000 and check the bytes.
        lda     #'Z'
        jsr     DBG_CHAR
        jsr     ST_T22
        ; T23: EDIT helpers -- ED_DETECT_TERM / ED_SYNC /
        ; ED_INSERT_BYTE / ED_DELETE_AT on a preset buffer, then an
        ; ED_WRITE round-trip back from disk.
        jsr     ST_T23
        ; T25: INCLUDE line-copy terminator predicate, isolated:
        ; ch='E' (69) and ch='H' (72) must continue (-1), ch=10
        ; (LF) must terminate (0).  Guards the DUP/OVER/+/U<
        ; accumulator chain in fileio.fth.
        ; T24: INCLUDE must COMPILE definitions, not execute their
        ; body words (regression: the old manual WORD/FIND/EXECUTE
        ; loop ran DUP/*, corrupting the data stack).
        lda     #'Y'
        jsr     DBG_CHAR
        jsr     ST_T24
        lda     #'X'
        jsr     DBG_CHAR
        jsr     ST_T25
        ; T13b passed: skip the fail trampoline (a plain fall-
        ; through here would branch to the very next instruction
        ; with offset 0 and fail unconditionally).
        lda     TESTFAIL
        bne     st_fail_banner
        jmp     st_pass
st_fail_tramp:
        jsr     st_fail
        lda     TESTFAIL
        bne     st_fail_banner
st_pass:
        lda     #'P'
        jsr     DBG_CHAR
        lda     #'A'
        jsr     DBG_CHAR
        lda     #'S'
        jsr     DBG_CHAR
        lda     #'S'
        jsr     DBG_CHAR
        jmp     st_cr
st_fail_banner:
        lda     #'F'
        jsr     DBG_CHAR
        lda     #'A'
        jsr     DBG_CHAR
        lda     #'I'
        jsr     DBG_CHAR
        lda     #'L'
        jsr     DBG_CHAR
st_cr:   lda     #13
        jsr     DBG_CHAR
        ; system reset (group 1 fn 7) -- exits under exitonreset
        lda     #7
        sta     API_FUNCTION
        lda     #GRP_SYSTEM
        sta     API_COMMAND
        jsr     WaitMessage
st_halt: jmp     st_halt

; ST_RUN: PTRL/H -> NUL-terminated string; copy into TIB, EXEC_LINE.
ST_RUN:
        ldx     #0
        ldy     #0
st_r_copy:
        lda     (PTRL),Y
        beq     st_r_fin
        sta     1281,X
        inx
        iny
        jmp     st_r_copy
st_r_fin:
        stx     TIBLEN
        ; No STATE reset: multi-line definitions (T14) must keep
        ; compile state across ST_RUN calls, as at the REPL.
        ; Save DSP and restore it afterwards: the result (or a
        ; pending literal) lives only in the TOS cache until the
        ; next PUSH stores it, so restoring DSP alone isolates
        ; each test line without losing it.  Without this, every
        ; test line leaves its operands on the stack and ~22
        ; lines wrap the 22-cell data-stack segment into the TCB.
        lda     DSPL
        pha
        lda     DSPH
        pha
        jsr     EXEC_LINE
        pla
        sta     DSPH
        pla
        sta     DSPL
        rts

; ST_CHECK: A = expected TOS low byte.  Peeks only; ST_RUN
; restores DSP afterwards, so test lines leave the data stack
; as they found it.  Fail: emit test id + hex.
ST_CHECK:
        cmp     TOSL
        bne     st_fail
        rts
st_fail:
        lda     TESTFAIL
        inc     A
        sta     TESTFAIL
        sta     SCR1
        lda     #'!'
        jsr     DBG_CHAR
        lda     SCR1
        jsr     DBG_HEX
        rts

; ST_CHECK_HI: A = expected TOS high byte.  Peeks only.
ST_CHECK_HI:
        cmp     TOSH
        bne     st_fail
        rts

; ST_YIELD: push a 0 delay and enter W_MS (the PUSH-first form
; W_MS requires).  Resume restores the pre-push TOS and DSP.
ST_YIELD:
        lda     #0
        sta     SVL
        sta     SVH
        jsr     PUSH
        jsr     W_MS
        rts

; --- Task bodies for scheduling tests (assembly) ---------------
; TASK_B_BODY: SEQ=1, yield, SEQ=2, exit.
TASK_B_BODY:
        lda     #1
        sta     SEQ
        jsr     ST_YIELD
        lda     #2
        sta     SEQ
        jmp     TASK_EXIT
; TASK_A_BODY: SEQ=9, yield, SEQ=8, exit.
TASK_A_BODY:
        lda     #9
        sta     SEQ
        jsr     ST_YIELD
        lda     #8
        sta     SEQ
        jmp     TASK_EXIT
TASK_G_BODY:
        lda     #7
        sta     SEQ
        jmp     TASK_EXIT
; TASK_H_BODY (T15): higher-priority spawned task.  Yields from
; inside ST_H_YIELD (nested JSR), so the saved hardware-stack
; segment must be restored whole or this task's RTS pops the
; REPL's frame.  SEQ=1, yield, SEQ=2, yield, SEQ=3, exit.
TASK_H_BODY:
        lda     #1
        sta     SEQ
        jsr     ST_H_YIELD
        lda     #2
        sta     SEQ
        jsr     ST_H_YIELD
        lda     #3
        sta     SEQ
        jmp     TASK_EXIT
ST_H_YIELD:
        jsr     ST_YIELD
        rts

; ST_T15: low-priority main task (priority 100, set at boot)
; must resume after the higher-priority spawned task yields,
; three times, with a sentinel pushed before each yield
; restored as TOS and DSP back at its pre-delay-push value.
; Each failing check jumps to a local trampoline right after
; the iteration (st_fail_tramp is far, past 127 bytes).
ST_T15:
        lda     MAIN_TCB+6
        cmp     #REPL_PRIO
        bne     t15_bad
        lda     MAIN_TCB+7
        cmp     #0
        bne     t15_bad
        jmp     t15_alloc
t15_bad:  jmp     st_fail_tramp
t15_alloc:
        lda     #<TASK_H_BODY
        sta     PTRL
        lda     #>TASK_H_BODY
        sta     PTRH
        lda     #1
        jsr     ST_ALLOC_TASK
        lda     #0
        sta     SEQ
        ; iteration 1: sentinel 77, expect SEQ=1
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        lda     DSPL
        sta     $0330
        lda     DSPH
        sta     $0332
        jsr     ST_YIELD
        lda     TOSL
        cmp     #77
        bne     t15_bad1
        lda     TOSH
        cmp     #0
        bne     t15_bad1
        lda     DSPL
        cmp     $0330
        bne     t15_bad1
        lda     DSPH
        cmp     $0332
        bne     t15_bad1
        lda     SEQ
        cmp     #1
        bne     t15_bad1
        jmp     t15_iter2
t15_bad1: jmp     st_fail_tramp
t15_iter2:
        ; iteration 2: sentinel 78, expect SEQ=2
        lda     #78
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        lda     DSPL
        sta     $0330
        lda     DSPH
        sta     $0332
        jsr     ST_YIELD
        lda     TOSL
        cmp     #78
        bne     t15_bad2
        lda     TOSH
        cmp     #0
        bne     t15_bad2
        lda     DSPL
        cmp     $0330
        bne     t15_bad2
        lda     DSPH
        cmp     $0332
        bne     t15_bad2
        lda     SEQ
        cmp     #2
        bne     t15_bad2
        jmp     t15_iter3
t15_bad2: jmp     st_fail_tramp
t15_iter3:
        ; iteration 3: sentinel 79, expect SEQ=3 (H then exits)
        lda     #79
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        lda     DSPL
        sta     $0330
        lda     DSPH
        sta     $0332
        jsr     ST_YIELD
        lda     TOSL
        cmp     #79
        bne     t15_bad3
        lda     TOSH
        cmp     #0
        bne     t15_bad3
        lda     DSPL
        cmp     $0330
        bne     t15_bad3
        lda     DSPH
        cmp     $0332
        bne     t15_bad3
        lda     SEQ
        cmp     #3
        bne     t15_bad3
        rts
t15_bad3: jmp     st_fail_tramp

; ST_T16: drive SPAWN-PRIO through EXEC_LINE (the path T12/T13
; bypass with ST_ALLOC_TASK).  TICKY (address 769 = $0301 = SEQ):
; SEQ:=SEQ+1, sleep 1 ms, SEQ:=99, TASK_EXIT.  SEQ must be 1
; after the first yield (TICKY slept, main resumed).  The second
; phase yields until SEQ becomes 99: a 0-delay yield redispatches
; the yielding task as soon as it is the earliest-ready task, so
; one yield may resume main before TICKY's 1 ms elapses.
ST_T16:
        lda     #<ST16A
        sta     PTRL
        lda     #>ST16A
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST16B
        sta     PTRL
        lda     #>ST16B
        sta     PTRH
        jsr     ST_RUN
        lda     #0
        sta     SEQ
        jsr     ST_YIELD
        lda     SEQ
        cmp     #1
        bne     t16_bad1
        lda     #<1000
        sta     $0330            ; up to 1000 yields for the 1 ms
        lda     #>1000           ; phase: host timer ticks are 10 ms,
        sta     $0331            ; so yields must outlast one tick
t16_y2:
        jsr     ST_YIELD
        lda     SEQ
        cmp     #99
        beq     t16_ok
        dec     $0330
        bne     t16_y2
        dec     $0331
        bne     t16_y2
        jmp     t16_bad2
t16_bad1: jmp     st_fail_tramp
t16_bad2: jmp     st_fail_tramp
t16_ok:  rts

; ST_T17: compile the exact reported line and check the result,
; then execute a finite BEGIN..UNTIL/MS sibling and check TOS.
ST_T17:
        lda     #<ST17A
        sta     PTRL
        lda     #>ST17A
        sta     PTRH
        jsr     ST_RUN
        lda     STATE
        bne     t17_bad
        lda     NUMPEND
        bne     t17_bad
        ldy     #2
        lda     (LASTL),Y
        cmp     #$82            ; len 2 | colon flag
        bne     t17_bad
        ldy     #3
        lda     (LASTL),Y
        cmp     #'T'
        bne     t17_bad
        ldy     #4
        lda     (LASTL),Y
        cmp     #'1'
        bne     t17_bad
        lda     #<ST17B
        sta     PTRL
        lda     #>ST17B
        sta     PTRH
        jsr     ST_RUN
        lda     #<ST17C
        sta     PTRL
        lda     #>ST17C
        sta     PTRH
        jsr     ST_RUN
        lda     #77
        jsr     ST_CHECK
        rts
t17_bad: jmp     st_fail_tramp

; ST_T18: WORDS, then invariant checks, then the exact line.
; Fail markers: a=STATE, b=NUMPEND, c=LAST, d=DP, e=DSP, f=BASE,
; g=compile-after-WORDS.
ST_T18:
        lda     DSPL
        sta     822
        lda     DSPH
        sta     824            ; save DSP for the post-WORDS check
        lda     LASTL
        sta     $033a
        lda     LASTH
        sta     $033c            ; save LAST
        lda     DPL
        sta     $033e
        lda     DPH
        sta     $0340            ; save DP (T17 already advanced both)
        lda     #<ST18A
        sta     PTRL
        lda     #>ST18A
        sta     PTRH
        jsr     ST_RUN           ; WORDS
        lda     STATE
        bne     t18_bad_a
        lda     NUMPEND
        bne     t18_bad_b
        lda     $033a
        cmp     LASTL
        bne     t18_bad_c
        lda     $033c
        cmp     LASTH
        bne     t18_bad_c
        lda     $033e
        cmp     DPL
        bne     t18_bad_d
        lda     $0340
        cmp     DPH
        bne     t18_bad_d
        lda     822
        cmp     DSPL
        bne     t18_bad_e
        lda     824
        cmp     DSPH
        bne     t18_bad_e
        lda     BASE
        cmp     #10
        bne     t18_bad_f
        lda     #<ST17A
        sta     PTRL
        lda     #>ST17A
        sta     PTRH
        jsr     ST_RUN
        lda     STATE
        bne     t18_bad_g
        lda     NUMPEND
        bne     t18_bad_g
        ldy     #2
        lda     (LASTL),Y
        cmp     #$82
        bne     t18_bad_g
        ldy     #3
        lda     (LASTL),Y
        cmp     #'T'
        bne     t18_bad_g
        rts
t18_bad_a: lda     #'a'
        jsr     DBG_CHAR
        jmp     st_fail_tramp
t18_bad_b: lda     #'b'
        jsr     DBG_CHAR
        jmp     st_fail_tramp
t18_bad_c: lda     #'c'
        jsr     DBG_CHAR
        jmp     st_fail_tramp
t18_bad_d: lda     #'d'
        jsr     DBG_CHAR
        jmp     st_fail_tramp
t18_bad_e: lda     #'e'
        jsr     DBG_CHAR
        jmp     st_fail_tramp
t18_bad_f: lda     #'f'
        jsr     DBG_CHAR
        jmp     st_fail_tramp
t18_bad_g: lda     #'g'
        jsr     DBG_CHAR
        jmp     st_fail_tramp

; ST_T19: REPL input-ring / semaphore gate.  Allocate G (prio 1,
; SEQ=7 on run) gated on D_UNREAD.  UNREAD=0: ST_YIELD must leave
; SEQ=0.  `65 IN-PUT` must make UNREAD=1 (the semaphore cell), so
; the next ST_YIELD runs G (SEQ=7, TASK_EXIT).  Then `IN-GET`
; must return 65.
ST_T19:
        lda     #0
        sta     D_UNREAD
        lda     #<TASK_G_BODY
        sta     PTRL
        lda     #>TASK_G_BODY
        sta     PTRH
        lda     #1
        jsr     ST_ALLOC_TASK
        ldy     #2
        lda     #<D_UNREAD
        sta     (SCR1),Y
        iny
        lda     #>D_UNREAD
        sta     (SCR1),Y        ; G+2 := &UNREAD
        lda     #0
        sta     SEQ
        jsr     ST_YIELD         ; UNREAD=0: G blocked, main resumes
        lda     #0
        cmp     SEQ
        bne     t19_bad
        lda     #<ST19A
        sta     PTRL
        lda     #>ST19A
        sta     PTRH
        jsr     ST_RUN           ; 65 IN-PUT: UNREAD := 1
        jsr     ST_YIELD         ; UNREAD=1: G runs, SEQ=7
        lda     #7
        cmp     SEQ
        bne     t19_bad
        lda     #<ST19B
        sta     PTRL
        lda     #>ST19B
        sta     PTRH
        jsr     ST_RUN           ; IN-GET -> TOS = 65
        lda     #65
        jsr     ST_CHECK
        rts
t19_bad: jmp     st_fail_tramp

; ST_T20: REPL_CHAR isolation, called directly (not via ST_RUN:
; ST_RUN sets TIBLEN to the line length, which REPL_CHAR would
; then append after -- the live REPL resets TIBLEN to 0 before
; consuming).  Reset TIBLEN, store 'A' then 'B', check 1281/
; 1282 and TIBLEN==2.
ST_T20:
        lda     #0
        sta     14              ; TIBLEN := 0
        lda     #65
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        jsr     G_REPL_CHAR
        lda     #66
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        jsr     G_REPL_CHAR
        lda     1281
        cmp     #65
        bne     t20_bad
        lda     1282
        cmp     #66
        bne     t20_bad
        lda     14
        cmp     #2
        bne     t20_bad
        rts
t20_bad: jmp     st_fail_tramp

; ST_T21: REPL_CHAR across a PAUSE (ST_YIELD, the PUSH-first 0-delay
; form PAUSE uses).  Same checks as T20 but yielding between the
; two stores, as the live REPL does per character.
ST_T21:
        lda     #0
        sta     14              ; TIBLEN := 0
        lda     #65
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        jsr     G_REPL_CHAR
        jsr     ST_YIELD         ; PAUSE between characters
        lda     #66
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        jsr     G_REPL_CHAR
        lda     1281
        cmp     #65
        bne     t21_bad
        lda     1282
        cmp     #66
        bne     t21_bad
        lda     14
        cmp     #2
        bne     t21_bad
        rts
t21_bad: jmp     st_fail_tramp

; ST_T22: FILES scan/preview helpers (ui.asm).  Writes fixture
; T22.TXT ("HELLO\r\nWORLD") via F_OPEN/FIO_TRIG, FB_SCANs ".",
; finds the entry, FB_LOADPVs it into INCRED and checks bytes and
; FB_END.  The fixture is left in storage/ (no delete API used).
ST_T22:
        lda     #7
        sta     NAMBUF
        ldx     #0
t22_nm:
        lda     T22_NAME,X
        sta     NAMBUF+1,X
        inx
        cpx     #7
        bne     t22_nm
        lda     #3                        ; mode 3: create/truncate
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     t22_f1
        ldx     #0
t22_wd:
        lda     T22_DATA,X
        sta     $0400,X
        inx
        cpx     #12
        bne     t22_wd
        lda     #1
        sta     API_PARAMETERS+0          ; channel
        lda     #<$0400
        sta     API_PARAMETERS+1
        lda     #>$0400
        sta     API_PARAMETERS+2
        lda     #12
        sta     API_PARAMETERS+3
        lda     #0
        sta     API_PARAMETERS+4
        lda     #FILE_WRITE
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     t22_f1
        jsr     F_CLOSE
        lda     API_ERROR
        bne     t22_f1
        jmp     t22_scan
t22_f1: jmp     st_fail_tramp
t22_scan:
        jsr     FB_SCAN
        lda     FBCOUNT
        beq     t22_bad
        lda     #0
        sta     $0344                     ; search index
t22_find:
        lda     $0344
        cmp     FBCOUNT
        bcs     t22_bad                   ; not found (CPX-safe: A vs mem)
        lda     $0344
        jsr     FB_ENTRY_PTR
        ldy     #0
        lda     (PTRL),Y
        cmp     #7
        bne     t22_next
        ldy     #1
        ldx     #0
t22_cmp:
        lda     T22_NAME,X
        cmp     (PTRL),Y
        bne     t22_next
        iny
        inx
        cpx     #7
        bne     t22_cmp
        lda     $0344
        sta     FBSEL
        jmp     t22_pv
t22_next:
        inc     $0344
        jmp     t22_find
t22_pv:
        jsr     FB_LOADPV
        lda     FBLOADED
        cmp     #1
        bne     t22_bad
        lda     INCRED
        cmp     #'H'
        bne     t22_bad
        lda     INCRED+6
        cmp     #$0A
        bne     t22_bad
        lda     INCRED+11
        cmp     #'D'
        bne     t22_bad
        lda     FB_ENDL
        cmp     #<$C00C
        bne     t22_bad
        lda     FB_ENDH
        cmp     #>$C00C
        bne     t22_bad
        rts
t22_bad: jmp     st_fail_tramp
T22_NAME: .text "T22.TXT"
T22_DATA: .text "HELLO"
        .byte $0D,$0A
        .text "WORLD"

; ST_T23: EDIT helpers (ui.asm) on a preset $C000 buffer
; "AB\r\nCD".  ED_DETECT_TERM -> CRLF (2); ED_SYNC at $C003 ->
; line 2, col 0; insert 'X' at $C000 -> "XAB\r\nCD", EDEND $C007;
; delete at $C001 -> "XB\r\nCD", EDEND $C006; ED_WRITE to T23.TXT
; and read it back via F_OPEN/FILE_SIZE/FILE_READ.
ST_T23:
        lda     #'A'
        sta     INCRED
        lda     #'B'
        sta     INCRED+1
        lda     #$0D
        sta     INCRED+2
        lda     #$0A
        sta     INCRED+3
        lda     #'C'
        sta     INCRED+4
        lda     #'D'
        sta     INCRED+5
        lda     #<INCRED
        sta     EDCUR
        lda     #>INCRED
        sta     EDCUR+1
        lda     #<($C006)
        sta     EDEND
        lda     #>($C006)
        sta     EDEND+1
        jsr     ED_DETECT_TERM
        lda     EDTERM
        cmp     #2
        bne     t23_f1
        lda     #<($C003)
        sta     EDCUR
        lda     #>($C003)
        sta     EDCUR+1
        jsr     ED_SYNC
        lda     EDNUM
        cmp     #2
        bne     t23_f1
        lda     EDNUM+1
        bne     t23_f1
        lda     EDCOL
        bne     t23_f1
        jmp     t23_ins
t23_f1: jmp     st_fail_tramp
t23_ins:
        lda     #<INCRED
        sta     EDCUR
        lda     #>INCRED
        sta     EDCUR+1
        lda     #'X'
        jsr     ED_INSERT_BYTE
        lda     INCRED
        cmp     #'X'
        bne     t23_f2
        lda     INCRED+6
        cmp     #'D'
        bne     t23_f2
        lda     EDEND
        cmp     #<($C007)
        bne     t23_f2
        lda     EDEND+1
        cmp     #>($C007)
        bne     t23_f2
        lda     EDMOD
        cmp     #1
        bne     t23_f2
        lda     #<($C001)
        sta     EDCUR
        lda     #>($C001)
        sta     EDCUR+1
        jsr     ED_DELETE_AT
        lda     INCRED+1
        cmp     #'B'
        bne     t23_f2
        lda     INCRED+2
        cmp     #$0D
        bne     t23_f2
        lda     EDEND
        cmp     #<($C006)
        bne     t23_f2
        jmp     t23_write
t23_f2: jmp     st_fail_tramp
t23_write:
        lda     #7
        sta     EDNAME
        ldx     #0
t23_nm:
        lda     T23_NAME,X
        sta     EDNAME+1,X
        inx
        cpx     #7
        bne     t23_nm
        jsr     ED_WRITE
        bcc     t23_bad                   ; carry = success
        lda     EDMOD
        bne     t23_bad
        lda     EDMSG
        cmp     #1
        bne     t23_bad
        lda     #0
        sta     FMODE
        jsr     F_OPEN                    ; F_OPEN reads NAMBUF (ED_WRITE set it)
        lda     FERR
        bne     t23_bad
        lda     #1
        sta     API_PARAMETERS+0
        lda     #FILE_SIZE
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     t23_bad
        lda     API_PARAMETERS+1
        cmp     #6
        bne     t23_bad
        lda     API_PARAMETERS+2
        bne     t23_bad
        lda     #6
        sta     API_PARAMETERS+3
        lda     #0
        sta     API_PARAMETERS+4
        lda     #<$0400
        sta     API_PARAMETERS+1
        lda     #>$0400
        sta     API_PARAMETERS+2
        lda     #1
        sta     API_PARAMETERS+0
        lda     #FILE_READ
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     t23_bad
        jsr     F_CLOSE
        lda     $0400
        cmp     #'X'
        bne     t23_bad
        lda     $0401
        cmp     #'B'
        bne     t23_bad
        lda     $0402
        cmp     #$0D
        bne     t23_bad
        lda     $0405
        cmp     #'D'
        bne     t23_bad
        rts
t23_bad: jmp     st_fail_tramp
T23_NAME: .text "T23.TXT"

; ST_T24: INCLUDE compiles definitions.  Writes T24.TXT
; ("HELLO FROM LIVE\n: T24SQ DUP * ;\n", LF only, junk line plus
; trailing newline -- mirrors LIVE.TXT) via F_OPEN/FIO_TRIG,
; ST_RUNs "INCLUDE T24.TXT", then checks 5 T24SQ = 25 and
; 6 T24SQ = 36, with STATE back to 0.  On the pre-fix manual
; interpret loop the body words executed and the stack broke.
ST_T24:
        lda     #7
        sta     NAMBUF
        ldx     #0
t24_nm:
        lda     T24_NAME,X
        sta     NAMBUF+1,X
        inx
        cpx     #7
        bne     t24_nm
        lda     #3
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     t24_f1
        ldx     #0
t24_wd:
        lda     T24_DATA,X
        sta     $0400,X
        inx
        cpx     #32
        bne     t24_wd
        lda     #1
        sta     API_PARAMETERS+0
        lda     #<$0400
        sta     API_PARAMETERS+1
        lda     #>$0400
        sta     API_PARAMETERS+2
        lda     #32
        sta     API_PARAMETERS+3
        lda     #0
        sta     API_PARAMETERS+4
        lda     #FILE_WRITE
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     t24_f1
        jsr     F_CLOSE
        lda     API_ERROR
        bne     t24_f1
        jmp     t24_run
t24_f1: jmp     st_fail_tramp
t24_run:
        lda     #<T24_INC
        sta     PTRL
        lda     #>T24_INC
        sta     PTRH
        jsr     ST_RUN           ; INCLUDE T24.TXT
        lda     STATE
        bne     t24_bad
        lda     #<T24_A
        sta     PTRL
        lda     #>T24_A
        sta     PTRH
        jsr     ST_RUN           ; 5 T24SQ . -> TOS = 25
        lda     #25
        jsr     ST_CHECK
        lda     #<T24_B
        sta     PTRL
        lda     #>T24_B
        sta     PTRH
        jsr     ST_RUN           ; 6 T24SQ -> TOS = 36 (second call)
        lda     #36
        jsr     ST_CHECK
        rts
t24_bad: jmp     st_fail_tramp
T24_NAME: .text "T24.TXT"
T24_DATA: .text "HELLO FROM LIVE"
        .byte $0A
        .text ": T24SQ DUP * ;"
        .byte $0A
T24_INC: .text "INCLUDE T24.TXT"
        .byte 0
T24_A:   .text "5 T24SQ"
        .byte 0
T24_B:   .text "6 T24SQ"
        .byte 0

; ST_T25: predicate isolation.  Each string pushes ( $0700 ch ),
; runs the copy-loop accumulator chain, then DUP 0= leaves the
; continue flag on TOS: -1 (TOSL $FF) for ordinary chars, 0 for
; a line terminator.  822/824 are set to realistic values
; first (len 1, total 32) so the U< checks run as in INCLUDE.
ST_T25:
        ; 5 DUP -> TOSL 5
        lda     #'d'
        jsr     DBG_CHAR
        lda     #<T25_D5
        sta     PTRL
        lda     #>T25_D5
        sta     PTRH
        jsr     ST_RUN
        lda     TOSL
        jsr     DBG_HEX
        lda     TOSH
        jsr     DBG_HEX
        lda     FCDL
        jsr     DBG_HEX
        lda     FCDH
        jsr     DBG_HEX
        lda     #5
        jsr     ST_CHECK
        lda     #1
        sta     822
        lda     #32
        sta     824
        lda     #<T25_E
        sta     PTRL
        lda     #>T25_E
        sta     PTRH
        jsr     ST_RUN
        lda     #'E'
        jsr     DBG_CHAR
        lda     #$FF
        jsr     ST_CHECK
        lda     #<T25_H
        sta     PTRL
        lda     #>T25_H
        sta     PTRH
        jsr     ST_RUN
        lda     #'H'
        jsr     DBG_CHAR
        lda     #$FF
        jsr     ST_CHECK
        lda     #<T25_LF
        sta     PTRL
        lda     #>T25_LF
        sta     PTRH
        jsr     ST_RUN
        lda     #'L'
        jsr     DBG_CHAR
        lda     #0
        jsr     ST_CHECK
        ; stage-by-stage for ch='E' (69): every stage must be 0
        lda     #<T25_S1
        sta     PTRL
        lda     #>T25_S1
        sta     PTRH
        jsr     ST_RUN
        lda     #'1'
        jsr     DBG_CHAR
        lda     #0
        jsr     ST_CHECK
        lda     #<T25_S2
        sta     PTRL
        lda     #>T25_S2
        sta     PTRH
        jsr     ST_RUN
        lda     #'2'
        jsr     DBG_CHAR
        lda     #0
        jsr     ST_CHECK
        lda     #<T25_S3
        sta     PTRL
        lda     #>T25_S3
        sta     PTRH
        jsr     ST_RUN
        lda     #'3'
        jsr     DBG_CHAR
        lda     #0
        jsr     ST_CHECK
        lda     #<T25_S4
        sta     PTRL
        lda     #>T25_S4
        sta     PTRH
        jsr     ST_RUN
        lda     #'4'
        jsr     DBG_CHAR
        lda     #0
        jsr     ST_CHECK
        lda     #<T25_S5
        sta     PTRL
        lda     #>T25_S5
        sta     PTRH
        jsr     ST_RUN
        lda     #'5'
        jsr     DBG_CHAR
        lda     #0
        jsr     ST_CHECK
        ; OVER+NIP: 1792 32 OVER + NIP -> 1824 (TOSL $20)
        lda     #'O'
        jsr     DBG_CHAR
        lda     #<T25_OV
        sta     PTRL
        lda     #>T25_OV
        sta     PTRH
        jsr     ST_RUN
        lda     #$20
        jsr     ST_CHECK
        ; OVER alone: 1792 32 OVER -> TOS = 1792 (TOSL $00, TOSH $07)
        lda     #'P'
        jsr     DBG_CHAR
        lda     #<T25_OV2
        sta     PTRL
        lda     #>T25_OV2
        sta     PTRH
        jsr     ST_RUN
        lda     #7
        jsr     ST_CHECK_HI
        lda     #0
        jsr     ST_CHECK

        ; DUP: 1792 DUP -> TOSL 0, TOSH 7
        lda     #'D'
        jsr     DBG_CHAR
        lda     #<T25_DUP
        sta     PTRL
        lda     #>T25_DUP
        sta     PTRH
        jsr     ST_RUN
        lda     #7
        jsr     ST_CHECK_HI
        lda     #0
        jsr     ST_CHECK

        ; SWAP: 1792 32 SWAP -> TOSL 0, TOSH 7
        lda     #'W'
        jsr     DBG_CHAR
        lda     #<T25_SWP
        sta     PTRL
        lda     #>T25_SWP
        sta     PTRH
        jsr     ST_RUN
        lda     #7
        jsr     ST_CHECK_HI
        lda     #0
        jsr     ST_CHECK

        ; bare literal: 1792 -> TOSL 0, TOSH 7
        lda     #'L'
        jsr     DBG_CHAR
        lda     #<T25_LIT
        sta     PTRL
        lda     #>T25_LIT
        sta     PTRH
        jsr     ST_RUN
        lda     #7
        jsr     ST_CHECK_HI
        lda     #0
        jsr     ST_CHECK

        ; 5 6 SWAP -> TOSL 5
        lda     #'w'
        jsr     DBG_CHAR
        lda     #<T25_W56
        sta     PTRL
        lda     #>T25_W56
        sta     PTRH
        jsr     ST_RUN
        lda     #5
        jsr     ST_CHECK
        ; 1792 32 -> TOSL 32 (two literals only)
        lda     #'t'
        jsr     DBG_CHAR
        lda     #<T25_TWO
        sta     PTRL
        lda     #>T25_TWO
        sta     PTRH
        jsr     ST_RUN
        lda     #32
        jsr     ST_CHECK
        ; bare 5 -> dump TOS
        lda     #'j'
        jsr     DBG_CHAR
        lda     #<T25_J5
        sta     PTRL
        lda     #>T25_J5
        sta     PTRH
        jsr     ST_RUN
        lda     TOSL
        jsr     DBG_HEX
        lda     TOSH
        jsr     DBG_HEX
        ; 5 DROP -> dump TOS (should be junk below, whatever)
        lda     #'k'
        jsr     DBG_CHAR
        lda     #<T25_J5D
        sta     PTRL
        lda     #>T25_J5D
        sta     PTRH
        jsr     ST_RUN
        lda     TOSL
        jsr     DBG_HEX
        lda     TOSH
        jsr     DBG_HEX
        rts
T25_E:  .text "1792 69 DUP 13 = OVER 10 = + OVER 0 = + DUP 824 @ 1792 + U< 0= + DUP 822 @ 250 U< 0= + DUP 0="
        .byte 0
T25_H:  .text "1792 72 DUP 13 = OVER 10 = + OVER 0 = + DUP 824 @ 1792 + U< 0= + DUP 822 @ 250 U< 0= + DUP 0="
        .byte 0
T25_LF: .text "1792 10 DUP 13 = OVER 10 = + OVER 0 = + DUP 824 @ 1792 + U< 0= + DUP 822 @ 250 U< 0= + DUP 0="
        .byte 0
T25_S1: .text "1792 69 DUP 13 ="
        .byte 0
T25_S2: .text "1792 69 DUP 13 = OVER 10 = +"
        .byte 0
T25_S3: .text "1792 69 DUP 13 = OVER 10 = + OVER 0 = +"
        .byte 0
T25_S4: .text "1792 69 DUP 13 = OVER 10 = + OVER 0 = + DUP 824 @ 1792 + U< 0= +"
        .byte 0
T25_S5: .text "1792 69 DUP 13 = OVER 10 = + OVER 0 = + DUP 824 @ 1792 + U< 0= + DUP 822 @ 250 U< 0= +"
        .byte 0
T25_OV: .text "1792 32 OVER + NIP"
        .byte 0
T25_OV2: .text "1792 32 OVER"
        .byte 0
T25_DUP: .text "1792 DUP"
        .byte 0
T25_SWP: .text "1792 32 SWAP"
        .byte 0
T25_LIT: .text "1792"
        .byte 0
T25_D5:  .text "5 DUP"
        .byte 0
T25_W56: .text "5 6 SWAP"
        .byte 0
T25_TWO: .text "1792 32"
        .byte 0
T25_J5:  .text "5"
        .byte 0
T25_J5D: .text "5 DROP"
        .byte 0

; ST_ALLOC_TASK: PTRL/H = body, A = priority.  Allocates a 108-byte
; TCB at DP, inits it, sets priority, inserts into the sorted list.
; Leaves task address in SCR1/SCR2.
ST_ALLOC_TASK:
        sta     $32             ; task priority
        lda     PTRL
        sta     TMP1            ; body low
        lda     PTRH
        sta     TMP2            ; body high
        lda     DPL
        sta     SCR1
        lda     DPH
        sta     SCR2            ; SCR1/2 = task address
        clc
        lda     DPL
        adc     #108
        sta     DPL
        lda     DPH
        adc     #0
        sta     DPH             ; DP += 108
        lda     SCR1
        sta     PTRL
        lda     SCR2
        sta     PTRH            ; PTRL/H = task
        lda     TMP1
        sta     SVL
        lda     TMP2
        sta     SVH             ; SV = body
        jsr     TCB_INIT_ASM
        ; TCB_INIT_ASM clobbers SCR1/2; restore task address from
        ; PTRL/H (preserved across the call) for the insert below
        ; and for the caller (T13 writes G+2 via SCR1/2).
        lda     PTRL
        sta     SCR1
        lda     PTRH
        sta     SCR2
        ldy     #6
        lda     $32
        sta     (PTRL),Y        ; priority
        ; sorted insert: prev in TMP1/TMP2, node in SCR3/SCR4
        lda     #0
        sta     TMP1
        sta     TMP2            ; prev = 0
        lda     FIRST_TASK
        sta     SCR3
        lda     FIRST_TASK+1
        sta     SCR4            ; node = FIRST_TASK
st_ins_lp:
        lda     SCR3
        ora     SCR4
        beq     st_ins_tail     ; end of list
        ldy     #6
        lda     (SCR3),Y
        cmp     $32             ; node->priority < task priority?
        bcc     st_ins_walk     ; yes: keep walking
        jmp     st_ins_before   ; no: insert before node
st_ins_walk:
        lda     SCR3
        sta     TMP1
        lda     SCR4
        sta     TMP2            ; prev = node
        ldy     #4
        lda     (TMP1),Y
        sta     SCR3
        ldy     #5
        lda     (TMP1),Y
        sta     SCR4            ; node = prev->next
        jmp     st_ins_lp
st_ins_before:
        ldy     #4
        lda     SCR3
        sta     (SCR1),Y        ; task->next = node
        ldy     #5
        lda     SCR4
        sta     (SCR1),Y
        lda     TMP1
        ora     TMP2
        bne     st_ins_prev
        lda     SCR1
        sta     FIRST_TASK
        lda     SCR2
        sta     FIRST_TASK+1
        rts
st_ins_prev:
        ldy     #4
        lda     SCR1
        sta     (TMP1),Y
        ldy     #5
        lda     SCR2
        sta     (TMP1),Y
        rts
st_ins_tail:
        ldy     #4
        lda     #0
        sta     (SCR1),Y        ; task->next = 0
        ldy     #5
        sta     (SCR1),Y
        lda     TMP1
        ora     TMP2
        bne     st_ins_prev
        lda     SCR1
        sta     FIRST_TASK
        lda     SCR2
        sta     FIRST_TASK+1
        rts

SEQ = $0301
SEMG = $0302
ST01:  .text "1 2 +"
        .byte 0
ST02:  .text "10 3 -"
        .byte 0
ST03:  .text "6 7 *"
        .byte 0
ST04:  .text "100 7 /MOD"
        .byte 0
ST04B: .text "100 7 /MOD DROP"
        .byte 0
ST05:  .text "5 NEGATE"
        .byte 0
ST06A:  .text ": SQUARE DUP * ;"
        .byte 0
ST06B:  .text "9 SQUARE"
        .byte 0
ST07:  .text ": TESTIF 1 IF 42 ELSE 99 THEN ; TESTIF"
        .byte 0
ST08:  .text ": TESTIF2 0 IF 42 ELSE 99 THEN ; TESTIF2"
        .byte 0
ST09A: .text "VARIABLE CNT"
        .byte 0
ST09B: .text ": CNT3 CNT 0 ! 3 0 DO CNT @ 1 + CNT ! LOOP ;"
        .byte 0
ST09C: .text "CNT3 CNT @"
        .byte 0
ST10A: .text "VARIABLE SI"
        .byte 0
ST10B: .text ": SUMI SI 0 ! 3 0 DO SI @ I + SI ! LOOP ;"
        .byte 0
ST10C: .text "SUMI SI @"
        .byte 0
ST11:  .text "CREATE FIVE 5 , DOES> @ ; FIVE"
        .byte 0
ST14A:  .text ": MULTI"
        .byte 0
ST14B:  .text "1 +"
        .byte 0
ST14C:  .text ";"
        .byte 0
ST14D:  .text "41 MULTI"
        .byte 0
ST16A:  .text ": TICKY 769 @ 1 + 769 ! 1 MS 99 769 ! TASK_EXIT ;"
        .byte 0
ST16B:  .text "' TICKY 1 SPAWN-PRIO DROP"
        .byte 0
ST17A:  .text ": t1 begin 1 . 5000 ms 0 until ;"
        .byte 0
ST17B:  .text ": T2 BEGIN 1 . CR 5 MS 1 UNTIL 77 ;"
        .byte 0
ST17C:  .text "T2"
        .byte 0
ST18A:  .text "WORDS"
        .byte 0
ST19A:  .text "65 IN-PUT"
        .byte 0
ST19B:  .text "IN-GET"
        .byte 0
ST20A:  .text "0 14 C!"
        .byte 0
ST20B:  .text "65 REPL-CHAR 66 REPL-CHAR"
        .byte 0
ST20C:  .text "1281 C@"
        .byte 0
ST20D:  .text "1282 C@"
        .byte 0
ST20E:  .text "14 C@"
        .byte 0
ST21A:  .text "65 REPL-CHAR PAUSE 66 REPL-CHAR"
        .byte 0
.endif

; === END PART 8 ===







