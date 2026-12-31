;***************************************************************
; forth-subr entry point: one contiguous image loaded at $0800.
; runtime.asm  -- assembly kernel + static dictionary + self-test
; dict_generated.asm -- cross-compiled colon words (crossforth.py)
;***************************************************************
* = $800
.include "neo6502.asm.inc"
.include "runtime.asm"
.include "ui.asm"
.include "dict_generated.asm"
