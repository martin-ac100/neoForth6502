; tests/stub.asm -- host-side assemble-check stub for crossforth output.
;
; Defines every W_* primitive label from INTERFACE.md as a bare RTS routine,
; plus the runtime labels the generated code references (PUSH for literal
; pushes, DICT_END as the static-dictionary terminator) and an origin.
; Used by tests/test_crossforth.py (and manually) to prove that
; dict_generated.asm assembles cleanly with 64tass:
;
;   python3 crossforth.py lib/core.fth lib/io.fth lib/sched.fth \
;       lib/fileio.fth > /tmp/opencode/gen.asm
;   cat tests/stub.asm /tmp/opencode/gen.asm > /tmp/opencode/combined.asm
;   64tass --mw65c02 --nostart --output=/tmp/opencode/stub.neo \
;       /tmp/opencode/combined.asm
;
; This file is NOT part of the shipped image (runtime.asm owns the real
; primitives); it exists only so the generated dictionary can be checked on
; a host without the runtime.

        * = $800

; static-dictionary terminator: the first generated header links here
DICT_END:
        rts

; runtime stack primitive referenced by every literal push
PUSH:
        rts

; zero-page scratch pair used by the literal-push sequence (INTERFACE.md
; zero page map: $04/$05)
SVL     = $04
SVH     = $05

; ---- INTERFACE.md primitive table (bare RTS stubs) ----
W_DUP:          rts
W_DROP:         rts
W_SWAP:         rts
W_OVER:         rts
W_NIP:          rts
W_PLUS:         rts
W_MINUS:        rts
W_STAR:         rts
W_SLASHMOD:     rts
W_NEGATE:       rts
W_EQ:           rts
W_ULT:          rts
W_AT:           rts
W_STORE:        rts
W_CFETCH:       rts
W_CSTORE:       rts
W_EMIT:         rts
W_KEY:          rts
W_KEYQ:         rts
W_MSQ:          rts
W_DO:           rts
W_LOOP:         rts
W_I:            rts
W_J:            rts
W_BRANCH16:     rts
W_0BRANCH16:    rts
W_MS:           rts
W_TCB_INIT:     rts
W_EXECUTE:      rts
W_WORD:         rts
W_FIND:         rts
W_NUMBER:       rts
W_TICK:         rts
W_COMMA:        rts
W_LITERAL:      rts
W_COLON:        rts
W_SEMI:         rts
W_IF:           rts
W_ELSE:         rts
W_THEN:         rts
W_BEGIN:        rts
W_UNTIL:        rts
W_DO_W:         rts
W_LOOP_W:       rts
W_DOES:         rts
W_CREATE:       rts
W_VARIABLE:     rts
W_CONSTANT:     rts
W_IMMEDIATE:    rts
W_FOPEN:        rts
W_FCLOSE:       rts
W_FREAD:        rts
W_FWRITE:       rts
W_0EQ:          rts
TASK_EXIT:      rts
EXEC_LINE:      rts

; end of stub (generated dictionary follows)