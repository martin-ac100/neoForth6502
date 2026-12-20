;***************************************************************
; Hello World for the Neo6502
;
; Sounds the startup beep, prints "Hello, World!" on the console
; at the home position, and mirrors the text to the debug port
; (the emulator's stderr, the Pico's UART on real hardware).
; The debug-port copy makes the program verifiable headlessly,
; see test.sh.
;
; Build and run from this directory:
;   ./run.sh          assemble and run in the Neo6502 emulator
;   ./test.sh         headless end-to-end test
;
; Or manually:
;   64tass --mw65c02 --nostart -I ../neo6502-firmware/examples/assembly \
;          --list hello.lst --output=hello.neo hello.asm
;   ../neo6502-firmware/bin/neo hello.neo@800 cold
;***************************************************************

; Load address: the emulator is started with 'cold', which boots
; the 6502 from $0800.
* = $800

; Neo6502 kernel API constants, jump vectors and convenience
; macros (WriteCharacter, SendMessage, WaitMessage, API_*).
; Shipped with the firmware: ../neo6502-firmware/examples/assembly/
; Note: the API_* constants embed the '#' immediate marker, so
; they are used as 'lda API_xxx' (immediate), not 'lda #API_xxx'.
.include "neo6502.asm.inc"


;---------------------------------------------------------------;
; Main program                                                    ;
;---------------------------------------------------------------;

start:
        cld                     ; decimal mode off
        ldx     #$ff
        txs                     ; standalone programs set up their own stack

        ;-----------------------------------------------;
        ; Startup beep - API Group 8, Function 3        ;
        ; (API::sound->beep)                            ;
        ;-----------------------------------------------;

        lda     API_FN_BEEP     ; beep function         (API::sound->beep)
        sta     API_FUNCTION    ; set API 'Function'
        lda     API_GROUP_SOUND ; 'Sound' API group     (API::sound)
        sta     API_COMMAND     ; trigger the message
        jsr     WaitMessage     ; wait for it to be accepted

        ;-----------------------------------------------;
        ; Cursor to home position - API Group 2, Function 7
        ; (API::console->cursor)                        ;
        ;-----------------------------------------------;

        lda     #0              ; cursor 'X' coordinate (API::console->cursor->x)
        sta     API_PARAMETERS + 0
        sta     API_PARAMETERS + 1         ; cursor 'Y' coordinate (API::console->cursor->y)
        lda     API_FN_SET_CURSOR_POS      ; cursor function       (API::console->cursor)
        sta     API_FUNCTION
        lda     API_GROUP_CONSOLE          ; 'Console' API group   (API::console)
        sta     API_COMMAND
        jsr     WaitMessage

        ;-----------------------------------------------;
        ; Print the message on the console              ;
        ; (API Group 2, Function 6, one character at a time.
        ;  The WriteCharacter ROM routine waits for the
        ;  console to be free and preserves A.)
        ;-----------------------------------------------;

        ldx     #0              ; string index
print_console:
        lda     hello_msg, x
        beq     print_debug     ; null byte: console output is finished
        jsr     WriteCharacter  ; $fff1: write A at the cursor
        inx
        jmp     print_console

        ;-----------------------------------------------;
        ; Mirror the message to the debug port          ;
        ; (API Group 1, Function 10)                    ;
        ;-----------------------------------------------;

print_debug:
        ldx     #0              ; restart the string index
print_debug_loop:
        lda     hello_msg, x
        beq     end             ; null byte: all done
        jsr     WaitMessage     ; wait for the API to be free
        sta     API_PARAMETERS + 0          ; character            (API::system->debug)
        lda     API_FN_DEBUG_WRITE          ; debug write function (API::system)
        sta     API_FUNCTION
        lda     API_GROUP_SYSTEM            ; 'System' API group   (API::system)
        sta     API_COMMAND
        inx
        jmp     print_debug_loop

end:
        jmp     end             ; sit here; close the emulator window to quit


;---------------------------------------------------------------;
; Program data                                                    ;
;---------------------------------------------------------------;

hello_msg:
        .text "Hello, World!"   ; the message
        .text 13                ; carriage return (newline on the console)
        .byte 0                 ; null terminator