;***************************************************************
; Neo6502 Forth  --  a 6502 Forth system
;
; Phase 2: dictionary, FIND, NUMBER, word parsing, interpreter,
;   colon definitions (: ;), control flow, core word set, boot
;   self-test and interactive loop.
; Phase 3: file I/O -- SAVE / LOAD store and restore the runtime
;   dictionary to/from storage via the kernel file API (group 3).
;   The filename is the next word on the line:
;       SAVE myname      LOAD myname
; Phase 4: screen editor -- EDIT opens the kernel's multi-line
;   editor (API group 13) on a source buffer; on ESC the edited
;   lines are interpreted (run) in order.
; INCLUDE name  reads a whole text file of definitions into the
;   $C000 buffer and interprets it line by line (CR or LF separated);
;   nesting-guarded, and a file that ends mid-definition rolls the
;   dictionary back to its pre-INCLUDE state and reports ?E.
;
; Build & test (from the forth/ directory):
;   ./run.sh     assemble + run in the emulator (window)
;   ./test.sh    headless CI build: -D TESTBOOT=1, runs the 55-test
;                boot self-test (debug port -> stderr)
;   ./make_hw.sh real-hardware image (FORTHBOOT.neo)
; TESTBOOT selects the boot path: =1 (CI) assembles in and runs the
; 55-test boot self-test; =0 (production: run.sh, make_hw.sh) assembles
; the self-test -- code, helpers, messages and data -- OUT entirely and
; boots straight to logo + banner + REPL. 64tass has no "is-defined"
; test, so TESTBOOT must always be passed with -D (a bare
; "64tass forth.asm" needs -D TESTBOOT=0 or 1).
;
; One contiguous image loaded at $0800 (overwrites BASIC).
;
; Emulator quirk (do not port blindly): the neo6502-firmware
; 65C02 core implements absolute CPX/CPY (and absolute CMP/SBC)
; as 8-bit compares against a single byte, ignoring the high
; byte of the operand word. This code relies on that throughout
; (e.g. cpx TIBBASE / cpx NAMBUF compare the register against
; the length/count byte only). On a spec-compliant 6502 those
; instructions compare against a 16-bit word and every such
; site would hang -- rewriting them requires a register-swap
; compare idiom, not a one-byte patch.
;
; Memory map:
;   $0000-$004F  zero-page hot variables
;   $0050-$0055  editor move pointers (zero page, for (,Y))
;   $0060-$009F  NAMBUF word-parse buffer (zero page, 63-char names)
;   $00A0-$00AF  ZP: INCLUDE/EDIT line walker + saved thread/DP pointers,
;                fixture-writer and T47 scratch (see the ZP equates below)
;   $0100-$01FF 6502 hardware stack only (no Forth variables)
;   $0200-$02FF return stack (grows up)
;   $0300-$0314 absolute variables (LAST/DP/FIND/NUM/TIB, TESTFAIL + test
;                stashes, INCLUDE nest guard INCFLAG + buffer region end)
;   $0400-$04FF editor line buffer (EDLINEBUF)
;   $0500-$05FF terminal input buffer (TIB)
;   $0600-$07FF file-I/O + editor scratch (save header, errors, vars)
;   $0800-      code, then the dictionary (grows up)
;   $8000-      editor text store (grows up; keep clear of dictionary)
;   $B000-$BFF0 data stack (grows down)
;   $C000-$FBFF INCRED: INCLUDE reads the whole text file here (free RAM
;                above the data stack, below the kernel at $FC00)
;
; Cell = 16-bit little-endian. TOS mirrored at $00/$01.
; Dictionary header: [link:2][len:1][name][cfa:2]
;   len bit7 set => colon definition (CFA = first body cell).
;   len bit6 set => immediate (executed at compile time).
; Colon body (DTC): the CFA holds [$20,<DOCOL,>DOCOL] = "jsr DOCOL";
; DOCOL saves the caller's IP on the Forth return stack and threads
; the 2-byte xt cells that follow, ending with .word W_EXIT.
; Threaded primitives end with "jmp NEXT"; literals are [W_LIT][value].
;***************************************************************

        * = $0800

;---------------------------------------------------------------;
; Zero-page variables                                             ;
;---------------------------------------------------------------;
TOSL    = $00
TOSH    = $01
DSPL    = $02
DSPH    = $03
SVL     = $04
SVH     = $05
RSPL    = $06
RSPH    = $07
BASE    = $08
STATE   = $09
WL      = $0A                         ; DTC work register: xt low byte for
WH      = $0B                         ; NEXT's jmp (WL). ($0A avoids the
                                      ; JMP ($xxFF) page-boundary bug)
IPL     = $0C                         ; DTC instruction pointer: address of
IPH     = $0D                         ; the next xt cell (replaces CPTRL/H)
JSRPL   = $0A                         ; legacy alias = WL: generic 16-bit
JSRPH   = $0B                         ; scratch pointer used by memory words
HPTRL   = $0E                         ; FIND dictionary walk pointer
HPTRH   = $0F
NAMBUF  = $060                        ; [0]=count [1..63]=upper-case name.
                                      ; Relocated from $10 to the free
                                      ; $060-$09F region: 64 bytes hold a
                                      ; full 63-char name (the dictionary's
                                      ; 6-bit length limit). At the old $10
                                      ; the buffer ended at $1F, so any word
                                      ; of 16+ chars overran into SCRPTL and
                                      ; the rest of zero page (R1).
SCRPTL  = $020                         ; scratch 16-bit pointer (LOOP etc.)
SCRPTH  = $21
; --- Phase 4: cooperative-multitasking scheduler state ($22-$2C) ---
FIRST_TASK= $022                       ; scheduler: head of priority-sorted TCB list
CUR_TASK  = $024                       ; scheduler: currently executing TCB
TMP_TASK  = $026                       ; scheduler: list traversal pointer
NOWL      = $028                       ; scheduler: current ms timestamp (16-bit)
NOWH      = $029
FWAKE_L   = $02A                       ; scheduler: earliest upcoming wake_at
FWAKE_H   = $02B
HAS_WAIT  = $02C                       ; scheduler: 1 if any task waits on a future timer
DP0L    = $010                         ; test-only DP stash: $10-$1F is free
DP0H    = $011                         ; ever since NAMBUF moved to $060.
                                       ; Used by T27 because NUMBER/UDMOD
                                       ; clobbers SCR1-SCR4.
WBPTL   = $012                         ; WORDS_BUILD: 16-bit write pointer
WBPTH   = $013                         ; (destination WBSDAT)
WBCNTL  = $014                         ; WORDS_BUILD: 16-bit length of the
WBCNTH  = $015                         ; built " NAME1 NAME2 ..." list
T43A    = $016                         ; T43: &BG_CNT stash ($16/$17)
T43B    = $018                         ; T43: safety-cap counter ($18/$19)
T51A    = $01A                         ; T51: &T51CNT stash for the poll
T51B    = $01C                         ; T51: safety-cap counter ($1C/$1D)
COMPFLG = $01E                         ; 1 while a colon definition is open:
                                       ; set by W_COLON, cleared by W_SEMI and
                                       ; by the INCLUDE truncation rollback.
                                       ; Lets ' tell "inside a definition"
                                       ; from top level: [ ' NAME ] compiles
                                       ; the xt as a literal (repeatable)
                                       ; instead of pushing it once at compile
                                       ; time. $1E/$1F: last free ZP pair.
T49BPL  = $0B0                         ; T49: DSP baseline stash for the
T49BPH  = $0B1                         ; native PRIO!/SEM! checks. $B0/$B1
                                       ; are free; SCR1/SCR2 cannot hold the
                                       ; baseline because W_PRIO_SET/
                                       ; W_SEM_SET use them as pointer
                                       ; scratch (the '!'/'C!' checks keep
                                       ; their baseline in SCR1/SCR2 --
                                       ; W_STORE/W_CSTORE don't touch them).
TIBPTR  = $30                         ; TIB address (usually $0500)
INOFF   = $31                         ; parse offset within TIB
CNT     = $32                         ; loop counter
SGN     = $33                         ; NUMBER sign flag
DIG     = $34                         ; digit value
IDX     = $35                         ; digit index / misc
SCR1    = $36
SCR2    = $37
SCR3    = $38
SCR4    = $39
SCR5    = $3A
SCR6    = $3B
FIXL    = $3C                         ; pending branch fixup pointer
FIXH    = $3D
CURTEST = $3E                         ; self-test: current test number (1-9)
DBGBUF  = $40                         ; 16-byte scratch for U. output

;---------------------------------------------------------------;
; Absolute variables ($0300 page)                                 ;
; Moved off the $0100 page so page 1 is reserved exclusively for   ;
; the 6502 hardware stack (SP starts at $FF, grows down into       ;
; $0100-$010D otherwise -- evaluator Phase 1.1). $0300-$03FF is    ;
; free RAM above the $0200-$02FF Forth return-stack region.        ;
;---------------------------------------------------------------;
LASTL   = $0300
LASTH   = $0301
DPL     = $0302                       ; dictionary pointer
DPH     = $0303
FCDL    = $0304                       ; FIND: code field address
FCDH    = $0305
FCTY    = $0306                       ; FIND: length byte (bit7 = colon)
FNDOK   = $0307                       ; FIND: 1 = found
NUMOK   = $0308                       ; NUMBER: 1 = ok
TIBLEN  = $0309                       ; length of current input line
TIBLO   = $030A
TIBHI   = $030B
ERRFLG  = $030C                       ; ? error flag

;---------------------------------------------------------------;
; Fixed addresses                                                 ;
;---------------------------------------------------------------;
RETBASE = $0200
NAMBUFB = $0400
TIBBASE = $0500
DATASTK = $BFF0
WBSDAT  = $A000                       ; WORDS_BUILD scratch: the built list
                                      ; goes to $A000 -- above the runtime
                                      ; dictionary ceiling (EDTXTBASE $8000):
                                      ; a user can define words up to $8000,
                                      ; so a list built below that (the old
                                      ; $4400) would be written over live
                                      ; headers while WORDS_BUILD walks them
                                      ; (LAST itself lands in the list zone),
                                      ; breaking every later FIND. $A000
                                      ; clears the whole dictionary zone with
                                      ; room for the list and stays below the
                                      ; data stack ($BFF0). T38's move
                                      ; scratch is DP-relative (the first
                                      ; page above DP) -- a fixed address
                                      ; collides with the dictionary as the
                                      ; image grows. The old
                                      ; WRDBUF at $0640 had an 8-bit index
                                      ; -- the list wrapped/truncated past
                                      ; 255 bytes (WORDS regression, T39).

;---------------------------------------------------------------;
; TCB layout (Phase 4): 108-byte task control blocks              ;
;---------------------------------------------------------------;
TCB_WAKE  = 0                           ; TCB byte offsets (108-byte block)
TCB_SEM   = 2
TCB_NEXT  = 4
TCB_PRIO  = 6
TCB_DSP   = 8
TCB_RSP   = 10
TCB_DS_BOT= 12                          ; 32-cell data stack, grows down from +76
TCB_RS_BOT= 76                          ; 16-cell return stack, grows up from +76
TCB_SIZE  = 108

;---------------------------------------------------------------;
; Neo6502 kernel API                                              ;
;---------------------------------------------------------------;
API_COMMAND   = $FF00
API_FUNCTION  = $FF01
API_ERROR     = $FF02
API_STATUS    = $FF03
API_PARAMS    = $FF04
WriteCharacter= $FFF1
ReadCharacter = $FFEE
ReadLine      = $FFEB
WaitMessage   = $FFF4
SendMessage   = $FFF7

FN_DEBUG_WRITE= $0A
GRP_SYSTEM    = $01
GRP_CONSOLE   = $02
FN_READ_CHAR  = $01

;---------------------------------------------------------------;
; File I/O API (group 3)                                          ;
;---------------------------------------------------------------;
GRP_FILEIO    = $03
FN_LOAD_FIL   = $02                         ; 3,2 load file by name
FN_STORE_FIL  = $03                         ; 3,3 store file by name
FN_FILE_OPEN  = $04                         ; 3,4 open channel
FN_FILE_CLOSE = $05                         ; 3,5 close channel
FN_FILE_READ  = $08                         ; 3,8 read from channel
FN_FILE_WRITE = $09                         ; 3,9 write to channel
FN_FILE_SIZE  = $0A                         ; 3,10 file size (u32 -> params 1-4)
FN_DIR_OPEN   = $11                         ; 3,17 open directory (params 0,1 = [len][name] ptr)
FN_DIR_READ   = $12                         ; 3,18 read directory entry (params 0,1 = name buffer ptr; 2..5 = size, 6 = attrib, bit0 = directory)
FN_DIR_CLOSE  = $13                         ; 3,19 close directory
FN_CON_SIZE   = $09                         ; 2,9 screen size in chars (params 0 = width, 1 = height)

FCHAN         = $01                         ; channel used by SAVE/LOAD

; INCLUDE state: the whole text file is read into $C000-$FBFF --
; free RAM above the data stack ($BFF0, grows down) and below the
; kernel ($FC00). The line walker needs a 16-bit pointer in ZP (for
; (ptr),Y reads): $00A0-$00AD is taken by the INCLUDE/EDIT/test
; state below; $00AE-$00FF is free. INEND/INCFLAG live on page 3,
; free above $0311 (the T33 stashes end there).
INCRED  = $C000                       ; INCLUDE buffer: whole text file
INCCAP = $3C00                       ; buffer capacity ($C000-$FBFF)
INCPTL  = $00A0                       ; line walker: source pointer (ZP)
INCPTH  = $00A1
INCSVL  = $00A2                       ; saved caller thread pointer: the
INCSVH  = $00A3                       ; inner EXEC_LINE runs reset IPL/IPH
                                      ; to the trampoline, so a threaded
                                      ; word that runs lines must restore
                                      ; them before its final jmp NEXT
EDSVL   = $00A4                       ; EDIT: same save pair for W_EDIT
EDSVH   = $00A5
INCDPL  = $00A6                       ; DP/LAST at INCLUDE entry: a file
INCDSH  = $00A7                       ; truncated mid-definition rolls
INCLPL  = $00A8                       ; back to these at incl_done, so
INCLSH  = $00A9                       ; no half-built word survives
WFDATL  = $00AA                       ; fixture-write scratch (STWR macro):
WFDATH  = $00AB                       ; body pointer and length for
WFDLENL = $00AC                       ; st_wrfile, shared by T46/T47
WFDLENH = $00AD
T47DP1  = $00AE                       ; T47 fixture-2 DP stash: the
T47DP2  = $00AF                       ; INCLUDE's inner compilation
                                      ; clobbers SCR1/SCR2, so the
                                      ; before/after DP comparison
                                      ; needs bytes it leaves alone
INCFLAG = $0312                       ; re-entrance guard: 1 while including
INENDL  = $0313                       ; buffer region end (16-bit address)
INENDH  = $0314

; File scratch (free RAM $0600-$07FF, between the TIB and the code).
; Save image header: [DP:2][LAST:2] then the runtime dictionary.
HDRBUF        = $0600
FMODE         = $0604                       ; open mode for F_OPEN
FERR          = $0605                       ; last API error code

; FILES (file browser) state -- free RAM $0700-$07FF, between the
; file/editor scratch above and the code at $0800. The entry table
; lives at FBENT ($A000: test-build WORDS_BUILD also uses $A000, but
; only during the boot self-test, never concurrently) and the preview
; text in INCRED ($C000, same cap as INCLUDE).
FBENT         = $A000                       ; [len][name..32][size:2][attrib], stride 36, max 64 entries
FBNAMEBUF     = $0780                       ; ReadDir scratch: [len][name]
FBCOUNT       = $0700                       ; number of entries scanned
FBSEL         = $0701                       ; selected entry index
FBTOP         = $0702                       ; first visible list index
FBPV          = $0703                       ; first visible preview line
FBWIDTH       = $0704                       ; console width in chars
FBHEIGHT      = $0705                       ; console height in chars
FBLW          = $0706                       ; left pane width (divider column)
FBPVW         = $0707                       ; preview pane width
FBSVL         = $0708                       ; saved IPL/IPH for FB_ACTION
FBSVH         = $0709
FBLOADED      = $070A                       ; 1 = preview buffer holds FBSEL
FB_TMP        = $070B                       ; scratch byte
FB_I          = $070C                       ; list row index
FB_R          = $070D                       ; current screen row
FB_ENDL       = $070E                       ; preview region end (16-bit)
FB_ENDH       = $070F
FB_CNT        = $0710                       ; scratch counter
FB_VIS        = $0711                       ; visible list rows (HEIGHT-2)
FB_ACT        = $0713                       ; FB_ACTION: 0 = INCLUDE, 1 = LOAD

;---------------------------------------------------------------;
; Screen editor API (group 13) -- callback state machine.        ;
; The host owns the text; the editor owns the screen/keys.       ;
; Drive: 13,1 (initialise) then loop { read callback from        ;
; param0, service it, 13,2 (continue) } until param0 == 0.       ;
;---------------------------------------------------------------;
GRP_EDITOR    = $0D
FN_ED_INIT    = $01                         ; 13,1 initialise editor
FN_ED_CONT    = $02                         ; 13,2 re-enter / continue
EX_EXIT       = $00                         ; callback: done (ESC)
EX_INITIALISE = $01                         ; callback: report line count
EX_GETLINE    = $02                         ; callback: supply line N
EX_GETKEY     = $03                         ; callback: supply a key
EX_PUTLINE    = $04                         ; callback: line N was edited
EX_INSERTLINE = $05                         ; callback: insert blank at N
EX_DELETELINE = $06                         ; callback: delete line N
FN_CON_KEY    = $01                         ; 2,1 non-blocking read key
FN_CON_CLR    = $0C                         ; 2,12 clear screen (graphics + console)
FN_CON_POS    = $07                         ; 2,7 set cursor position (x,y chars)
FN_CON_FB     = $0F                         ; 2,15 set fore/back colour
FN_SYS_KEYMOD = $02                         ; 1,2 key state + modifiers byte

; Kernel control codes and the modifier mask, used by ED_GETKEY's
; SHIFT+ENTER -> CC_ESC translation (kbdcodes.h: KEY_SHIFT is
; LSHIFT|RSHIFT = $02|$20; the kernel samples modifiers at key-down).
CC_ENTER      = $0D                         ; CONTROL('M'): ENTER
CC_ESC        = $1B                         ; CONTROL('[']: ESCAPE
KEY_SHIFT     = $22                         ; LSHIFT|RSHIFT modifier mask

;---------------------------------------------------------------;
; Graphics API (group 5). Coordinates are 16-bit little-endian in ;
; API_PARAMS: x1=+0/+1 y1=+2/+3 x2=+4/+5 y2=+6/+7 (verified in   ;
; gfxcommands.cpp GFXGraphicsCommand / GFXSetDefaults).          ;
;---------------------------------------------------------------;
GRP_GRAPHICS  = $05
FN_GFX_LINE   = $02                         ; 5,2 draw line   x1 y1 x2 y2
FN_GFX_RECT   = $03                         ; 5,3 draw rect   x1 y1 x2 y2
FN_GFX_ELLIPSE= $04                         ; 5,4 draw ellipse x1 y1 x2 y2
FN_GFX_PIXEL  = $05                         ; 5,5 draw pixel  x y
FN_GFX_COLOR  = $40                         ; 5,64 set draw colour (param0)
FN_GFX_SOLID  = $41                         ; 5,65 solid-fill flag (param0)

;---------------------------------------------------------------;
; Sprite API (group 6). SPRUpdate params (sprites.cpp):           ;
;  +0=id  +1/+2=x  +3/+4=y  +5=image  +6=flip  +7=anchor.        ;
; A value of $80 (x/y: $8080) means "do not update". NOTE: a      ;
; real image id is resolved against gfxObjectMemory, which is     ;
; empty unless a graphics file is loaded to $FFFF (FIO 3,2) --    ;
; then SPRUpdate returns error 2. On a bare emulator only the     ;
; $80 no-update sentinel is valid for SPR-SET.                    ;
;---------------------------------------------------------------;
GRP_SPRITES   = $06
FN_SPR_RESET  = $01                         ; 6,1 reset all sprites
FN_SPR_SET    = $02                         ; 6,2 set/update one sprite
FN_SPR_HIDE   = $03                         ; 6,3 hide one sprite
FN_SPR_HIT    = $04                         ; 6,4 collision -> param0 flag

;---------------------------------------------------------------;
; Sound API (group 8). Channel count is the compile-time          ;
; CHANNEL_COUNT (4), so channel 0 is valid even headless. NOTE    ;
; (8,4 Queue Sound) param layout verified in dispatch_code.h:     ;
;  +0=ch  +1/+2=freq  +3/+4=duration  +5/+6=slide  +7=source      ;
;  (fn 4 ignores source; it forces type 0 / volume 100).          ;
;---------------------------------------------------------------;
GRP_SOUND     = $08
FN_SND_RESET  = $01                         ; 8,1 reset all channels
FN_SND_CHRESET= $02                         ; 8,2 reset one channel (param0)
FN_SND_BEEP   = $03                         ; 8,3 startup beep (PICO only)
FN_SND_QUEUE  = $04                         ; 8,4 queue a note
FN_SND_SFX    = $05                         ; 8,5 play a sound effect

;---------------------------------------------------------------;
; Editor memory                                                   ;
;---------------------------------------------------------------;
EDTXTBASE = $8000                          ; text store: lines 1..N,
                                           ; each [len:1][chars...].
                                           ; Sits above the runtime
                                           ; dictionary (which grows up
                                           ; from DICT_END to here:
                                           ; ~17 KB CI / ~24 KB production
                                           ; of new-word room) and
                                           ; below WBSDAT ($A000) and the
                                           ; data stack ($BFF0).
EDLINEMAX = 255                           ; longest editable line
EDLINEBUF = $0400                         ; [len][chars] scratch for
                                           ; the GETLINE/PUTLINE pair
                                           ; (EDSTATBUF is a data label
                                           ;  in the image, see below)

; Editor variables. Pointers dereferenced with indirect (,Y)
; addressing MUST live in zero page. The kernel ROM touches no
; zero page above $01, and Forth's hot variables are $00-$4F, so
; $50-$55 (these editor pointers) and $60-$9F (NAMBUF, see top)
; are free for our use. The remaining counters/flags are plain
; bytes/words in $0620+.
EDLCNT      = $0620                       ; number of lines in store
EDLINENO    = $0622                       ; requested line number (2)
EDLEN       = $0624                       ; line length scratch
EDFOUND     = $0625                       ; FINDLINE: 1 = past the end
EDIDX       = $0626                       ; generic 8-bit scratch
EDCNT       = $0627                       ; move byte count (2)
EDTXTEND    = $0629                       ; one past the last store byte (2)
EDSRC       = $50                         ; move source pointer (2, zero page)
EDDST       = $52                         ; move dest pointer (2, zero page)
EDTXTPT     = $54                         ; walk pointer into store (2, zero page)

;***************************************************************
; Entry / reset
;***************************************************************
entry:
        sei
        cld
        ldx     #$FF
        txs
.if TESTBOOT
        lda     #'1'
        jsr     DEBUG_EMIT
.endif
        jsr     FORTH_INIT
.if TESTBOOT
        ; CI build (-D TESTBOOT=1): run the 55-test boot self-test.
        ; On PASS, st_pp_done wipes the console, draws the logo band
        ; and prints the banner; a FAIL halts at boot_fail.
        lda     #'2'
        jsr     DEBUG_EMIT
        jsr     SELF_TEST
        lda     #'3'
        jsr     DEBUG_EMIT
        lda     TESTFAIL
        bne     boot_fail             ; self-test failed: stop here
        ; st_pp_done (SELF_TEST's PASS path) already wiped the console,
        ; drew the logo band and printed the startup banner.
.else
        ; Production build (-D TESTBOOT=0): no self-test. FORTH_INIT
        ; left DP/LAST/stacks/tasks at boot state, so run the clean
        ; video startup (console clear + logo + banner) and go.
        jsr     STARTUP_VIDEO
.endif
main_loop:
        jsr     PROMPT
        jsr     READ_LINE
        jsr     EXEC_LINE
        jmp     main_loop
.if TESTBOOT
boot_fail:
        ; one console line so a failed boot is visible on the video
        ; console -- the debug-port FAIL banner never reaches it, and
        ; without this a failed boot looks exactly like a dead machine.
        ldx     #0
bf_loop:
        lda     FAIL_MSG,X
        beq     bf_cr
        jsr     WriteCharacter
        inx
        jmp     bf_loop
bf_cr:
        lda     #13
        jsr     WriteCharacter
halt:   jmp     halt
.endif

;***************************************************************
; FORTH_INIT
;***************************************************************
FORTH_INIT:
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        lda     #<RETBASE
        sta     RSPL
        lda     #>RETBASE
        sta     RSPH
        lda     #<DICT_END
        sta     DPL
        lda     #>DICT_END
        sta     DPH
        lda     #<LAST_WORD
        sta     LASTL
        lda     #>LAST_WORD
        sta     LASTH
        lda     #10
        sta     BASE
        lda     #0
        sta     STATE
        stz     COMPFLG
        lda     #<TIBBASE
        sta     TIBPTR
        sta     TIBLO
        lda     #>TIBBASE
        sta     TIBPTR+1
        sta     TIBHI
        lda     #0
        sta     ERRFLG
        ; --- Phase 4: scheduler boot ---
        lda     #10
        sta     MAIN_TCB+TCB_PRIO
        stz     MAIN_TCB+TCB_PRIO+1
        stz     MAIN_TCB+TCB_WAKE
        stz     MAIN_TCB+TCB_WAKE+1
        stz     MAIN_TCB+TCB_SEM
        stz     MAIN_TCB+TCB_SEM+1
        stz     MAIN_TCB+TCB_NEXT
        stz     MAIN_TCB+TCB_NEXT+1
        lda     #<MAIN_TCB
        sta     FIRST_TASK
        sta     CUR_TASK
        lda     #>MAIN_TCB
        sta     FIRST_TASK+1
        sta     CUR_TASK+1
        stz     HAS_WAIT
        rts

;***************************************************************
; Stack engine
;***************************************************************

; PUSH: SV -> TOS, old TOS -> memory at DSPL-2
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

; POP: TOS -> SV, NOS -> TOS, DSPL += 2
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
        bcc     pop1
        inc     DSPH
pop1:
        rts

; RSPUSH: SV -> return stack (grows up)
RSPUSH:
        clc
        lda     RSPL
        adc     #2
        sta     RSPL
        bcc     rsp1
        inc     RSPH
rsp1:   ldy     #0
        lda     SVL
        sta     (RSPL),Y
        iny
        lda     SVH
        sta     (RSPL),Y
        rts

; RSPOP: return stack top -> SV
RSPOP:
        ldy     #0
        lda     (RSPL),Y
        sta     SVL
        iny
        lda     (RSPL),Y
        sta     SVH
        sec
        lda     RSPL
        sbc     #2
        sta     RSPL
        bcs     rsp2
        dec     RSPH
rsp2:
        rts

;***************************************************************
; Primitive word bodies (CFAs point here)
;***************************************************************

; --- arithmetic ---

; + ( a b -- a+b )
W_PLUS:
        jsr     POP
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

; - ( a b -- a-b )
W_MINUS:
        jsr     POP
        sec
        lda     TOSL
        sbc     SVL
        sta     SVL
        lda     TOSH
        sbc     SVH
        sta     SVH
        lda     SVL
        sta     TOSL
        lda     SVH
        sta     TOSH
        jmp     NEXT

; NEGATE ( n -- -n )
W_NEGATE:
        sec
        lda     #0
        sbc     TOSL
        sta     TOSL
        lda     #0
        sbc     TOSH
        sta     TOSH
        jmp     NEXT

; NEGK: rts-style kernel duplicate of W_NEGATE for internal callers
; (W_DOT). Threaded primitives end in "jmp NEXT", so code that must
; jsr them needs an rts-terminated twin.
NEGK:
        sec
        lda     #0
        sbc     TOSL
        sta     TOSL
        lda     #0
        sbc     TOSH
        sta     TOSH
        rts

; MUL16 ( a b -- a*b )  16x16 -> 16 shift-and-add.
; a = TOS, b = NOS. Result in TOS. Clobbers SCR1-SR6.
W_MUL:
        jsr     POP                 ; SV = b, TOS = a
        lda     SVL                 ; copy both operands into SCR1..SCR4
        sta     SCR1
        lda     SVH
        sta     SCR2
        lda     TOSL
        sta     SCR3
        lda     TOSH
        sta     SCR4
        jsr     MUL16               ; SCR5/6 = SCR1/2 * SCR3/4 = b * a
        lda     SCR5
        sta     TOSL
        lda     SCR6
        sta     TOSH
        jmp     NEXT

; = ( a b -- flag )
W_EQUAL:
        jsr     POP
        lda     SVL
        cmp     TOSL
        bne     eq_no
        lda     SVH
        cmp     TOSH
        bne     eq_no
        lda     #1
        sta     TOSL
        lda     #0
        sta     TOSH
        jmp     NEXT
eq_no:  lda     #0
        sta     TOSL
        sta     TOSH
        jmp     NEXT

; < ( a b -- flag )  unsigned, a < b
W_ULESS:
        jsr     POP                 ; SV = b, TOS = a
        lda     TOSH
        cmp     SVH
        bne     ul_high
        lda     TOSL
        cmp     SVL
        bcs     ul_no               ; a >= b
ul_yes: lda     #1
        sta     TOSL
        lda     #0
        sta     TOSH
        jmp     NEXT
ul_high:
        bcc     ul_yes              ; TOSH < SVH -> a < b
ul_no:  lda     #0
        sta     TOSL
        sta     TOSH
        jmp     NEXT

; --- stack manipulation ---

; DUP ( a -- a a )
W_DUP:
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     PUSH
        jmp     NEXT

; DROP ( a -- )
W_DROP:
        jsr     POP
        jmp     NEXT

; SWAP ( a b -- b a )
W_SWAP:
        ldy     #0
        lda     (DSPL),Y
        sta     SVL
        iny
        lda     (DSPL),Y
        sta     SVH
        ldy     #0
        lda     TOSL
        sta     (DSPL),Y
        iny
        lda     TOSH
        sta     (DSPL),Y
        lda     SVL
        sta     TOSL
        lda     SVH
        sta     TOSH
        jmp     NEXT

; OVER ( a b -- a b a )  duplicate the second item (NOS, at (DSPL)).
W_OVER:
        ldy     #0
        lda     (DSPL),Y
        sta     SVL
        iny
        lda     (DSPL),Y
        sta     SVH
        jsr     PUSH
        jmp     NEXT

; NIP ( a b -- b )  drop the second item.
; Before: [.. x a b]  TOS=b, (DSPL)=a.  After DSP+=2 the NOS slot is
; skipped, so TOS=b stays and x becomes NOS. No data move needed.
W_NIP:
        clc
        lda     DSPL
        adc     #2
        sta     DSPL
        bcc     nip1
        inc     DSPH
nip1:
        jmp     NEXT                        ; TOS (= b) is already correct

; --- memory ---

; @ ( addr -- val )
W_FETCH:
        lda     TOSL
        sta     JSRPL
        lda     TOSH
        sta     JSRPH
        ldy     #0
        lda     (JSRPL),Y
        sta     TOSL
        iny
        lda     (JSRPL),Y
        sta     TOSH
        jmp     NEXT

; ! ( x addr -- )   (ANS: value deeper, address on top)
W_STORE:
        jsr     POP                 ; SV = addr, TOS = x
        lda     SVL
        sta     JSRPL
        lda     SVH
        sta     JSRPH
        ldy     #0
        lda     TOSL                ; x low
        sta     (JSRPL),Y
        iny
        lda     TOSH                ; x high
        sta     (JSRPL),Y
        jsr     POP                 ; pop x -- both cells consumed
        jmp     NEXT

; C@ ( addr -- c )
W_CFETCH:
        lda     TOSL
        sta     JSRPL
        lda     TOSH
        sta     JSRPH
        ldy     #0
        lda     (JSRPL),Y
        sta     TOSL
        lda     #0
        sta     TOSH
        jmp     NEXT

; C! ( c addr -- )   (ANS: value deeper, address on top)
W_CSTORE:
        jsr     POP                 ; SV = addr, TOS = c
        lda     SVL
        sta     JSRPL
        lda     SVH
        sta     JSRPH
        ldy     #0
        lda     TOSL                ; c
        sta     (JSRPL),Y
        jsr     POP                 ; pop c -- both cells consumed
        jmp     NEXT

; --- I/O ---

; EMIT ( c -- )
W_EMIT:
        lda     TOSL
        jsr     WriteCharacter
        jsr     POP
        jmp     NEXT

; CR ( -- )
W_CR:
        lda     #13
        jsr     WriteCharacter
        jmp     NEXT

; SPACE ( -- )
W_SPACE:
        lda     #32
        jsr     WriteCharacter
        jmp     NEXT

; KEY is a static colon definition (KEYDEF, Phase 9): cooperative
; poll-KEY?/PAUSE loop, suspension-safe. The old native blocking
; W_KEY (kernel ReadCharacter $FFEE) is gone.

; TYPE ( addr u -- )  print u characters at addr
W_TYPE:
        jsr     POP                 ; SV = u, TOS = addr
        lda     TOSL
        sta     JSRPL
        lda     TOSH
        sta     JSRPH               ; JSRPL/H = source address
        lda     SVH
        ora     SVL
        beq     ty_done             ; u == 0: print nothing
        clc
        lda     JSRPL
        adc     SVL
        sta     SCR1
        lda     JSRPH
        adc     SVH
        sta     SCR2                ; SCR1/2 = end = addr + u
ty_loop:
        ldy     #0
ty_char:
        lda     (JSRPL),Y
        jsr     WriteCharacter
        inc     JSRPL               ; advance source (WriteCharacter
        bne     ty_next             ; preserves JSRPL/H = $0A/$0B)
        inc     JSRPH
ty_next:
        lda     JSRPL               ; 16-bit end compare: the old
        cmp     SCR1                ; "cpy SVH" exit never fired for
        bne     ty_loop             ; 1 <= u <= 255 (SVH == 0) and the
        lda     JSRPH               ; loop ran away past the buffer
        cmp     SCR2
        bne     ty_loop
ty_done:
        jsr     POP                 ; discard addr -- both cells consumed
        jmp     NEXT

;***************************************************************
; Output helpers
;***************************************************************

DEBUG_EMIT:                         ; A -> debug port
        pha
        sta     API_PARAMS
        lda     #FN_DEBUG_WRITE
        sta     API_FUNCTION
        lda     #GRP_SYSTEM
        sta     API_COMMAND
        jsr     WaitMessage         ; after issuing: wait for handler
        pla
        rts

; Debug-port hex dump helpers -- called only by the boot self-test,
; so they are assembled out of the production image (CI builds only).
.if TESTBOOT
DEBUG_HEX:                          ; A -> debug port as two hex digits
        pha
        lsr     A
        lsr     A
        lsr     A
        lsr     A                   ; high nibble
        jsr     dbg_hex_char
        jsr     DEBUG_EMIT
        pla
        and     #$0F                ; low nibble
        jsr     dbg_hex_char
        jsr     DEBUG_EMIT
        rts
dbg_hex_char:                        ; A = nibble 0-15 -> hex char (clobbers A)
        cmp     #10
        bcc     dbg_hex_digit
        sec
        sbc     #10
        clc
        adc     #'A'
        rts
dbg_hex_digit:
        adc     #'0'
        rts
.endif

; PDEC16: SV = unsigned 16-bit value -> print it decimal on the video
; console (native rts-style; the threaded W_UDOT prints in BASE and
; ends in jmp NEXT, so boot code cannot jsr it). Digits are collected
; least-significant-first in DBGBUF, then printed reversed -- same
; algorithm as W_UDOT, divisor forced to 10. UDMOD clobbers A and
; CNT (its result is read from SCR1-SCR4); WriteCharacter preserves
; A/X/Y/ZP (Z/N dead), and no flag-dependent branch follows a
; clobbering call without re-establishing flags.
PDEC16:
        lda     SVL
        ora     SVH
        bne     pdec_nz
        lda     #'0'
        jsr     WriteCharacter
        rts
pdec_nz:
        stz     IDX
        lda     #10
        sta     SCR5
        stz     SCR6
pdec_loop:
        jsr     UDMOD                   ; SCR1/2 = rem, SCR3/4 = quot
        lda     SCR3
        sta     SVL
        lda     SCR4
        sta     SVH                     ; SV = quotient
        lda     SCR1
        ora     #'0'                    ; rem 0..9 -> '0'..'9'
        ldx     IDX
        sta     DBGBUF,X
        inc     IDX
        lda     SCR3
        ora     SCR4
        bne     pdec_loop
        ; print digits reversed (last stored = most significant)
        ldx     IDX
        dex
pdec_ploop:
        lda     DBGBUF,X
        jsr     WriteCharacter
        dex
        bpl     pdec_ploop
        rts

; BANNER: startup message on the video console, printed by STARTUP_VIDEO
; right after the logo and the cursor park:
;   NEO6502 FORTH  (65C02 DTC + MULTITASKING)
;   [55/55 TESTS OK -- ]N BYTES FREE -- TYPE WORDS
;   (the "55/55 TESTS OK -- " prefix appears only in the CI build,
;   -D TESTBOOT=1; the blank line lets the > prompt start neatly)
; N = EDTXTBASE - DP: the runtime dictionary's growth room below the
; $8000 editor text store (LOAD enforces the same bound).
BANNER:
        ldx     #0
bn_l1:
        lda     BNR1_MSG,X
        beq     bn_c1
        jsr     WriteCharacter
        inx
        jmp     bn_l1
bn_c1:
        lda     #13
        jsr     WriteCharacter
        ldx     #0
.if TESTBOOT
bn_l2:                            ; "55/55 TESTS OK -- " prefix (CI only)
        lda     BNR2_MSG,X
        beq     bn_num
        jsr     WriteCharacter
        inx
        jmp     bn_l2
.endif
bn_num:
        sec
        lda     #<EDTXTBASE
        sbc     DPL
        sta     SVL                     ; the two sbcs stay adjacent
        lda     #>EDTXTBASE            ; (a cmp between them would eat
        sbc     DPH                    ; the borrow) and each half is
        sta     SVH                     ; stored before use
        jsr     PDEC16
        ldx     #0
bn_suf:
        lda     BNR3_MSG,X
        beq     bn_cr
        jsr     WriteCharacter
        inx
        jmp     bn_suf
bn_cr:
        lda     #13
        jsr     WriteCharacter
        lda     #13                     ; blank line
        jsr     WriteCharacter
        rts

; console banner strings (BANNER) and the editor's status-bar text
; (group 13 reads [len][chars]) -- kept next to their users so the
; production image carries no self-test data. ASCII 32-127 only.
BNR1_MSG:
        .text "NEO6502 FORTH  (65C02 DTC + MULTITASKING)"
        .byte 0
.if TESTBOOT
BNR2_MSG:
        .text "55/55 TESTS OK -- "
        .byte 0
.endif
BNR3_MSG:
        .text " BYTES FREE -- TYPE WORDS"
        .byte 0
EDSTATBUF:
        .byte 32                          ; [len][chars]: the kernel's
        .text "FORTH EDITOR -- SHIFT+ENTER RUNS"
                                         ; status bar reads cpuMemory[buf]
                                         ; as the length (was missing: it
                                         ; read 'F' = 70 as the length)

;***************************************************************
; Numeric: UDMOD, number output, base control
;***************************************************************

; UDMOD: SV = dividend, SCR5/SCR6 = divisor (unsigned 16-bit).
; Result: SCR1/SCR2 = remainder, SCR3/SCR4 = quotient.
; Shift-subtract, MSB first. Clobbers CNT.
UDMOD:
        lda     #16
        sta     CNT
        lda     #0
        sta     SCR1
        sta     SCR2
        sta     SCR3
        sta     SCR4
udm_loop:
        asl     SVL
        rol     SVH                 ; carry = next dividend bit
        rol     SCR1                ; rem = rem*2 + bit (low byte)
        rol     SCR2                ; rem high byte: bit-7 carry of
                                   ; SCR1 lands here; the bit-16
                                   ; carry out is tested below
        bcc     udm_cmp           ; no overflow: compare rem vs div
        ; bit-16 overflow: rem*2+bit >= 65536 > div, so always
        ; subtract (the sbc result wraps mod 65536, which is the
        ; correct remainder in this case too)
        sec
        lda     SCR1
        sbc     SCR5
        tax
        lda     SCR2
        sbc     SCR6
        bra     udm_sub
udm_cmp:
        sec
        lda     SCR1
        sbc     SCR5
        tax                         ; low result of rem-div
        lda     SCR2
        sbc     SCR6
        bcc     udm_nosub           ; rem < div
udm_sub:
        stx     SCR1
        sta     SCR2                ; rem -= div
        asl     SCR3
        rol     SCR4
        inc     SCR3
        bne     udm_next
        inc     SCR4
        bra     udm_next
udm_nosub:
        asl     SCR3
        rol     SCR4
udm_next:
        dec     CNT
        bne     udm_loop
        rts

; W_UDOT ( n -- )  print TOS unsigned in current BASE
W_UDOT:
        jsr     POP                 ; SV = value
        lda     SVL
        ora     SVH
        bne     udot_nz
        lda     #'0'
        jsr     WriteCharacter
        jmp     NEXT
udot_nz:
        lda     #0
        sta     IDX
udot_loop:
        lda     BASE
        sta     SCR5
        lda     #0
        sta     SCR6
        jsr     UDMOD               ; SCR1/2 = rem, SCR3/4 = quot
        lda     SCR3
        sta     SVL
        lda     SCR4
        sta     SVH                 ; SV = quotient
        lda     SCR1
        cmp     #10
        bcs     udot_letter
        ora     #'0'
        bra     udot_store
udot_letter:
        sbc     #10                ; rem-10 (0..5); C=1 (no borrow, rem>=10)
        clc                       ; clear carry so adc adds just 'A'
        adc     #'A'              ; 'A'+(0..5) = 'A'..'F' (ora corrupted odd digits)
udot_store:
        ldx     IDX
        sta     DBGBUF,X
        inc     IDX
        lda     SCR3
        ora     SCR4
        bne     udot_loop
        ; print digits reversed (last stored = most significant)
udot_print:
        ldx     IDX
        dex
udot_ploop:
        lda     DBGBUF,X
        jsr     WriteCharacter
        dex
        bpl     udot_ploop
        jmp     NEXT

; W_DOT ( n -- )  print TOS signed
W_DOT:
        lda     TOSH
        bpl     wdot_pos
        lda     #'-'                   ; negative: emit sign before negating
        jsr     WriteCharacter
        jsr     NEGK                    ; kernel negate (threaded words can't jsr)
wdot_pos:
        jmp     W_UDOT                ; tail-call the threaded U. (ends jmp NEXT)

; W_DOTS ( -- )  print the data stack, signed decimal, "< ... >",
; bottom item first, TOS last. Stack is left unchanged: the walk
; reads (DSPL)..(DATASTK-4) then the TOS mirror, using SCRPT as
; the walk pointer (PDEC16 clobbers SCR1-SCR6/IDX/CNT/SV only).
; DSP points at NOS, so the slot at DATASTK-2 holds the phantom
; pre-first-push TOS and is never printed; a single item is TOS
; alone (SCRPT=$BFEC < DSPL=$BFEE, so the walk is skipped).
; Empty stack prints "< >".
W_DOTS:
        lda     #'<' 
        jsr     WriteCharacter
        lda     DSPL
        cmp     #<DATASTK
        bne     ds_notempty
        lda     DSPH
        cmp     #>DATASTK
        bne     ds_notempty
        jmp     ds_close             ; empty: skip walk and TOS
ds_notempty:
        lda     #$EC                ; DATASTK-4 = $BFEC
        sta     SCRPTL
        lda     #$BF
        sta     SCRPTH             ; SCRPT = deepest real slot
ds_check:
        lda     SCRPTH
        cmp     DSPH
        bcc     ds_tos             ; SCRPT high < DSP high: walk done
        bne     ds_print           ; high >: print this cell
        lda     SCRPTL
        cmp     DSPL
        bcc     ds_tos             ; low <: walk done
        ; fall through: SCRPT >= DSPL, print the cell at SCRPT
ds_print:
        ldy     #0
        lda     (SCRPTL),Y
        sta     SVL
        iny
        lda     (SCRPTL),Y
        sta     SVH
        lda     #' '
        jsr     WriteCharacter
        jsr     ds_ps              ; signed decimal (preserves SCRPT)
        sec
        lda     SCRPTL
        sbc     #2
        sta     SCRPTL
        lda     SCRPTH
        sbc     #0
        sta     SCRPTH             ; SCRPT -= 2 (adjacent sbcs)
        jmp     ds_check
ds_tos:
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        lda     #' '
        jsr     WriteCharacter
        jsr     ds_ps
ds_close:
        lda     #' '
        jsr     WriteCharacter
        lda     #'>'
        jsr     WriteCharacter
        jmp     NEXT
ds_ps:                           ; SV = signed value -> print signed decimal
        lda     SVH
        and     #$80
        beq     ds_ps_pos
        lda     #'-'
        jsr     WriteCharacter
        sec
        lda     #0
        sbc     SVL
        sta     SVL
        lda     #0
        sbc     SVH
        sta     SVH
ds_ps_pos:
        jsr     PDEC16             ; unsigned decimal, divisor forced 10
        rts

; W_HEX ( -- )  BASE := 16
W_HEX:
        lda     #16
        sta     BASE
        jmp     NEXT

; W_DEC ( -- )  BASE := 10
W_DEC:
        lda     #10
        sta     BASE
        jmp     NEXT

; W_SETBASE ( n -- )  BASE := n (min 2)
W_SETBASE:
        jsr     POP
        lda     SVL
        cmp     #2
        bcs     wsb_ok
        lda     #2
wsb_ok:
        sta     BASE
        jmp     NEXT

;***************************************************************
; FIND -- search the dictionary for the name in NAMBUF.
; Header: [link:2][len:1][name][cfa:2]; len bit7 = colon def.
; Result: FNDOK=1, FCDL/FCDH = code field, FCTY = len byte
; (bit7 set => colon). FNDOK=0 if not found.
;***************************************************************
FIND:
        lda     LASTL
        sta     HPTRL
        lda     LASTH
        sta     HPTRH
find_loop:
        lda     HPTRL
        ora     HPTRH
        beq     find_nf             ; walked off the end
        ldy     #2
        lda     (HPTRL),Y           ; len byte
        and     #$3F                ; bits 0-5 = length (bits 6,7 = flags)
        cmp     NAMBUF
        bne     find_next           ; length mismatch
        ldx     #0                  ; character index
find_charloop:
        cpx     NAMBUF
        beq     find_matched
        txa
        clc
        adc     #3
        tay                         ; Y = X+3 (header name offset)
        lda     (HPTRL),Y           ; header name[X]
        cmp     NAMBUF+1,X          ; input name[X]
        bne     find_next
        inx
        jmp     find_charloop
find_matched:
        ; The cfa field sits at header offset (3 + len) and holds the
        ; 16-bit CODE address (primitive routine or colon body start).
        ; Read that value into FCDL/FCDH -- not the field's own address.
        ldx     NAMBUF              ; matched name length
        txa
        clc
        adc     #3
        tay                         ; Y = 3 + len = cfa field offset
        lda     (HPTRL),Y           ; code address, low byte
        sta     FCDL
        iny
        lda     (HPTRL),Y           ; code address, high byte
        sta     FCDH
        ldy     #2
        lda     (HPTRL),Y
        sta     FCTY                ; keep flag bits (bit7 colon, bit6 imm)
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
find_nf:
        lda     #0
        sta     FNDOK
        rts

; WORDS_BUILD is called only by the boot self-test (the production
; WORDS = W_WORDS streams straight to the console), so it is
; assembled out of the production image (CI builds only).
.if TESTBOOT
;***************************************************************
; WORDS_BUILD -- build the string " NAME1 NAME2 ... NAMEn"
; (newest first, one space before each name) at WBSDAT ($A000
; scratch), with the 16-bit length left at WBCNT. Walks the
; header link chain from LAST back to the first header (link ==
; 0). Header: [link:2][len:1][name][cfa:2]; len bits 0-5 = name
; length. No length limit: the write pointer WBPT and the count
; WBCNT are both 16-bit (the old 8-bit WRDBUF index wrapped at
; 256 -- see T39). Clobbers A, X, Y, HPTRL/H, IDX, SCR1-3; no
; kernel calls, so all state is plain RAM.
;***************************************************************
WORDS_BUILD:
        lda     LASTL                   ; start at the most recent header
        sta     HPTRL
        lda     LASTH
        sta     HPTRH
        lda     #<WBSDAT
        sta     WBPTL
        lda     #>WBSDAT
        sta     WBPTH
        stz     WBCNTL
        stz     WBCNTH
wb_loop:
        lda     HPTRL
        ora     HPTRH
        beq     wb_done                 ; walked past the first header
        ldy     #0
        lda     #' '                    ; separator before each name
        sta     (WBPTL),Y
        jsr     wb_bump                 ; WBPT++, WBCNT++
        ldy     #2
        lda     (HPTRL),Y               ; len byte
        and     #$3F                    ; bits 0-5 = name length
        sta     SCR1
        beq     wb_next                 ; length 0: no name
        lda     #0
        sta     IDX                     ; character index = 0
wb_char:
        lda     IDX
        cmp     SCR1
        beq     wb_next                 ; name complete
        clc
        adc     #3
        tay                             ; Y = 3 + char index
        lda     (HPTRL),Y               ; name char
        ldy     #0
        sta     (WBPTL),Y
        jsr     wb_bump
        inc     IDX
        jmp     wb_char
wb_next:
        ldy     #0                      ; HPTR = link (first 2 bytes)
        lda     (HPTRL),Y
        sta     SCR2
        iny
        lda     (HPTRL),Y
        sta     SCR3
        lda     SCR2
        sta     HPTRL
        lda     SCR3
        sta     HPTRH
        jmp     wb_loop
wb_done:
        rts                             ; WBCNT = total length built

; wb_bump: WBPT += 1 and WBCNT += 1, both 16-bit. Clobbers nothing.
wb_bump:
        inc     WBPTL
        bne     wb_b1
        inc     WBPTH
wb_b1:
        inc     WBCNTL
        bne     wb_b2
        inc     WBCNTH
wb_b2:
        rts
.endif

;***************************************************************
; WORDS ( -- )  print every dictionary name, newest first,
; streaming straight to the console with WriteCharacter -- no
; intermediate buffer, so there is no 255-byte limit (the old
; WRDBUF path truncated/wrapped past 255). Ends with CR. Does
; not touch the data stack.
;
; The kernel's WriteCharacter entry ($FFF1) is PHA/PLA-wrapped:
; it preserves A, X, Y, the zero page and C/V, clobbering only
; the Z/N flags (its WaitMessage does LDA $FF00). So the walk
; state in HPTRL/H and SCR1 survives the calls, and the Z/N-
; sensitive branches below re-establish flags with CMP/CPY/AND
; after every call.
;***************************************************************
W_WORDS:
        lda     LASTL                   ; start at the most recent header
        sta     HPTRL
        lda     LASTH
        sta     HPTRH
ww_loop:
        lda     HPTRL
        ora     HPTRH
        beq     ww_done                 ; walked past the first header
        lda     #' '                    ; separator before each name
        jsr     WriteCharacter          ; (preserves A/X/Y/ZP; Z/N dead)
        ldy     #2
        lda     (HPTRL),Y               ; len byte
        and     #$3F                    ; bits 0-5 = name length
        beq     ww_next                 ; length 0: no name (Z from AND)
        clc
        adc     #3                      ; A = 3 + len = one past last char
        sta     SCR1                    ; end offset (survives calls)
        ldy     #3                      ; Y = first char offset
ww_char:
        cpy     SCR1
        beq     ww_next                 ; name complete (Z from CPY)
        lda     (HPTRL),Y               ; name char -> A
        jsr     WriteCharacter          ; A preserved by the kernel (PHA/PLA)
        iny                             ; Y preserved; Z/N dead again
        jmp     ww_char
ww_next:
        ldy     #0                      ; HPTR = link (first 2 bytes)
        lda     (HPTRL),Y
        sta     SCR2
        iny
        lda     (HPTRL),Y
        sta     SCR3
        lda     SCR2
        sta     HPTRL
        lda     SCR3
        sta     HPTRH
        jmp     ww_loop
ww_done:
        jmp     W_CR                    ; trailing newline (tail call)

;***************************************************************
; NUMBER -- parse NAMBUF as a number in BASE into SV.
; NUMOK=1 on success, 0 on failure. Optional leading '-'.
;***************************************************************
NUMBER:
        lda     #0
        sta     SVL
        sta     SVH
        lda     #0
        sta     SGN
        ldx     #0                  ; 0-based index into the digit area
        lda     NAMBUF+1            ; first char
        cmp     #'-'
        bne     num_loop
        lda     #1
        sta     SGN
        ldx     #1                  ; skip the '-'
num_loop:
        cpx     NAMBUF
        bcs     num_done            ; X >= count: all digits consumed
        lda     NAMBUF+1,X          ; digit char (X=0 -> NAMBUF[1])
        jsr     CHAR2DIG            ; A = digit, C=1 valid / C=0 bad
        bcc     num_fail
        sta     DIG
        cmp     BASE
        bcs     num_fail            ; digit >= base: invalid
        ; SV = SV * BASE + DIG
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2
        lda     BASE
        sta     SCR3
        lda     #0
        sta     SCR4
        jsr     MUL16               ; SCR5/6 = SV * BASE (low 16)
        lda     SCR5
        clc
        adc     DIG
        sta     SVL
        lda     SCR6
        adc     #0
        sta     SVH
        inx
        jmp     num_loop
num_done:
        lda     SGN
        beq     num_pos
        sec
        lda     #0
        sbc     SVL
        sta     SVL
        lda     #0
        sbc     SVH
        sta     SVH
num_pos:
        lda     #1
        sta     NUMOK
        rts
num_fail:
        lda     #0
        sta     NUMOK
        rts

; CHAR2DIG: A = character -> A = digit value, C=1 valid, C=0 invalid.
; No side effects other than flags/A.
CHAR2DIG:
        cmp     #'0'
        bcc     c2d_fail
        cmp     #'0'+10
        bcs     c2d_letter
        sec
        sbc     #'0'
        bra     c2d_ok
c2d_letter:
        cmp     #'A'
        bcc     c2d_fail
        cmp     #'A'+26
        bcs     c2d_fail
        sec
        sbc     #'A'
        clc
        adc     #10
c2d_ok:
        sec                         ; C=1: valid
        rts
c2d_fail:
        clc                         ; C=0: invalid
        rts

;***************************************************************
; MUL16: SCR1/2 * SCR3/4 -> SCR5/6 (low 16 bits). Clobbers CNT.
;***************************************************************
MUL16:
        lda     #0
        sta     SCR5
        sta     SCR6
        lda     #16
        sta     CNT
mul16_loop:
        lda     SCR3
        and     #1
        beq     mul16_nadd
        clc
        lda     SCR5
        adc     SCR1
        sta     SCR5
        lda     SCR6
        adc     SCR2
        sta     SCR6
mul16_nadd:
        asl     SCR1            ; multiplicand <<= 1
        rol     SCR2
        lsr     SCR3            ; multiplier >>= 1 (next bit into carry)
        ror     SCR4
        dec     CNT
        bne     mul16_loop
        rts

;***************************************************************
; Parsing: UPPER, WORD, READ_LINE, EXEC_LINE
;***************************************************************

; UPPER: A = char -> A = upper-case char (a-z -> A-Z). Clobbers nothing.
UPPER:
        cmp     #'a'
        bcc     up_done
        cmp     #'z'+1
        bcs     up_done
        and     #$DF
up_done:
        rts

;***************************************************************
; WORD: parse the next whitespace-delimited word from the TIB
; into NAMBUF (upper-cased). Advances INOFF. NAMBUF[0]=0 means
; end of input. TIB[0]=length, chars at TIB[1..length].
;***************************************************************
WORD:
        lda     #0
        sta     NAMBUF
        ldy     #0                  ; Y = NAMBUF count
        lda     INOFF
        tax
word_skip:                          ; skip leading spaces
        cpx     TIBBASE
        beq     word_skip_last      ; X == length: final character
        bcs     word_eof            ; X > length: end of input
        lda     TIBBASE,X
        cmp     #' '
        bne     word_gotstart
        inx
        stx     INOFF
        jmp     word_skip
word_skip_last:
        ; X == length points at the LAST character of the line. It is
        ; still valid: a non-space starts a word, a space ends parsing.
        lda     TIBBASE,X
        cmp     #' '
        beq     word_eof
        bra     word_gotstart
word_eof:
        sty     NAMBUF
        rts
word_gotstart:
word_read:
        cpx     TIBBASE
        beq     word_last
        bcs     word_done           ; X > length: end of input
        lda     TIBBASE,X
        cmp     #' '
        beq     word_done
        bra     word_store
word_last:
        lda     TIBBASE,X
        cmp     #' '
        beq     word_done
word_store:
        cpy     #63                   ; R1 fix: the dictionary name field
        bcs     word_cap              ; is 6 bits (FIND masks $3F), so 63
                                      ; chars is the max. Overflow chars are
                                      ; dropped (INOFF still advances) instead
                                      ; of overrunning NAMBUF into zero page.
        jsr     UPPER
        sta     NAMBUF+1,Y
        iny
word_cap:
        inx
        stx     INOFF
        jmp     word_read
word_done:
        sty     NAMBUF
        rts

;***************************************************************
; READ_LINE: cooperative console line read. Runs the RDLDEF colon
; definition (poll KEY? / PAUSE / RL_CHAR) through the EXEC_XT
; trampoline so every idle cycle yields to background tasks: a
; NATIVE wait loop could not survive a scheduler suspension (W_MS
; resumes the task at the next xt in the thread stream, never via
; rts). TIB[0] is reset on entry, so each line starts at length 0
; instead of appending to the previous one. Result: TIB[0]=length,
; TIB[1..length]=chars, TIBLEN=length, INOFF=1. The prompt is
; printed by PROMPT and is never captured in the buffer, so no
; PROMPTLEN skip is needed.
;***************************************************************
READ_LINE:
        stz     TIBBASE                 ; fresh line: length 0
        lda     #<RDLDEF
        sta     SVL
        lda     #>RDLDEF
        sta     SVH
        jsr     EXEC_XT                 ; W_RETURN rts back here
        rts

;***************************************************************
; EXEC_LINE: interpret the TIB as a command line. Loops calling
; WORD; for each word, FIND then NUMBER; execute or compile.
;***************************************************************
EXEC_LINE:
        lda     #<TIBBASE
        sta     TIBLO
        lda     #>TIBBASE
        sta     TIBHI
el_loop:
        jsr     WORD
        lda     NAMBUF
        beq     el_done             ; no more words
        ; ." special: token '.' + '"' must be handled in both modes
        ; (immediate words are skipped at interpret level, and a
        ; non-immediate xt would parse a stale stream at runtime),
        ; so intercept here and run W_DOTQUOTE directly (rts-style).
        lda     NAMBUF
        cmp     #2
        bne     el_find
        lda     NAMBUF+1
        cmp     #'.'
        beq     el_dotq
        cmp     #'S'
        beq     el_squote
        bra     el_find
el_dotq:
        lda     NAMBUF+2
        cmp     #'"'
        bne     el_find
        jsr     W_DOTQUOTE
        bra     el_loop
el_squote:
        lda     NAMBUF+2
        cmp     #'"'
        bne     el_find
        jsr     W_SQUOTE
        bra     el_loop
el_find:
        jsr     FIND
        lda     FNDOK
        beq     el_number           ; not a word: try as number
        ; --- found in dictionary ---
        lda     STATE
        bne     el_compile          ; compiling: add to definition
        ; interpret: execute now. Both primitives and colon-definition
        ; CFAs are plain 16-bit xts: run the one in FCDL/FCDH through
        ; the DTC trampoline (EXEC_XT); W_RETURN rts back here.
        lda     FCTY
        and     #$40
        bne     el_loop             ; immediate word at interpret level: skip
        lda     FCDL
        sta     SVL
        lda     FCDH
        sta     SVH
        jsr     EXEC_XT
        bra     el_loop
el_number:
        jsr     NUMBER
        lda     NUMOK
        beq     el_error            ; neither word nor number
        lda     STATE
        bne     el_compile_num
        ; interpret: push the number (PUSH saves the old TOS; storing
        ; SV straight into TOS would overwrite the previous item)
        jsr     PUSH
        bra     el_loop
el_error:
        lda     #'?'
        jsr     WriteCharacter      ; console: mark the bad word
        lda     #'E'
        jsr     DEBUG_EMIT          ; debug port: same, for logs
        bra     el_loop             ; skip the bad word
el_done:
        rts

; --- compile path (STATE <> 0) ---

; Word found while compiling: if it is immediate (bit6), execute it
; now; otherwise compile its xt as a 2-byte cell.
el_compile:
        lda     FCTY
        and     #$40
        beq     el_comp_exec
        lda     FCDL
        sta     JSRPL
        lda     FCDH
        sta     JSRPH
        jsr     EXEC_INDIRECT       ; compile-time execution (rts-style)
        jmp     el_loop
el_comp_exec:
        lda     FCDL
        sta     SCR1
        lda     FCDH
        sta     SCR2
        jsr     COMPILE_WORD        ; [xt]
        jmp     el_loop

; Number while compiling: compile [W_LIT][value].
el_compile_num:
        lda     #<W_LIT
        sta     SCR1
        lda     #>W_LIT
        sta     SCR2
        jsr     COMPILE_WORD
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2
        jsr     COMPILE_WORD
        jmp     el_loop

;***************************************************************
; EXEC_INDIRECT: trampoline -- jump to the routine whose address
; is in JSRPL/JSRPH. The target's rts returns to our caller's
; caller... no: jsr EXEC_INDIRECT pushed the return address, so
; the target's rts comes back here, and we fall through.
;***************************************************************
EXEC_INDIRECT:
        jmp     (JSRPL)

;***************************************************************
; DTC inner interpreter (Phase 2)
;
; NEXT fetches the 16-bit xt at (IPL), advances IP by 2 and jumps
; to it. Threaded primitives end with "jmp NEXT". A colon definition's
; CFA holds [$20,<DOCOL,>DOCOL] = "jsr DOCOL": DOCOL saves the caller's
; IP on the Forth return stack, points IP at the first xt cell after
; the jsr, and threads the body. W_EXIT restores IP and continues.
;
; EXEC_XT runs any xt from rts-style code (EXEC_LINE, self-tests):
; IPL/IPH point at TRAMPOLINE, whose second cell is W_RETURN -- when
; the xt chain ends, W_RETURN's rts comes back to EXEC_XT's caller.
;***************************************************************

NEXT:
        lda     (IPL)               ; 65C02 zp-indirect: byte at [IPL:IPH]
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
        jmp     (WL)                ; JMP ($000A): target = [WL:WH]

DOCOL:
        lda     IPL                 ; save caller's IP on the Forth
        sta     SVL                 ; return stack (shared with the
        lda     IPH                 ; loop frame and compiler fixups)
        sta     SVH
        jsr     RSPUSH
        pla                         ; pull hardware return addr (the
        clc                         ; byte after "jsr DOCOL" = first
        adc     #1                  ; threaded xt in the colon body)
        sta     IPL
        pla
        adc     #0
        sta     IPH
        jmp     NEXT

W_EXIT:
        jsr     RSPOP             ; SV = caller's IP
        lda     SVL
        sta     IPL
        lda     SVH
        sta     IPH
        jmp     NEXT

; W_LIT ( -- n )  push the 16-bit literal that follows in the body
W_LIT:
        lda     (IPL)               ; low byte of the literal
        sta     SVL
        ldy     #1
        lda     (IPL),Y
        sta     SVH
        clc
        lda     IPL
        adc     #2
        sta     IPL
        bcc     wl1
        inc     IPH
wl1:    jsr     PUSH
        jmp     NEXT

; W_BRANCH ( -- )  jump to the 16-bit target that follows in the body
W_BRANCH:
        lda     (IPL)
        sta     WL
        ldy     #1
        lda     (IPL),Y
        sta     WH
        lda     WL
        sta     IPL
        lda     WH
        sta     IPH
        jmp     NEXT

; W_0BRANCH ( f -- )  if TOS == 0 (popped), jump to the target that
; follows in the body; otherwise skip the target cell.
W_0BRANCH:
        jsr     POP                 ; SV = TOS
        lda     SVL
        ora     SVH
        beq     w0b_taken
        clc
        lda     IPL
        adc     #2                  ; skip the target word
        sta     IPL
        bcc     w0b1
        inc     IPH
w0b1:   jmp     NEXT
w0b_taken:
        jmp     W_BRANCH            ; IP still points at the target

; W_LOOP_R: close a DO...LOOP. Increment the index at (RSPL) and
; compare with the limit at (RSPL-2). Not equal -> fall through to
; the [W_BRANCH][target] cells that follow this xt (NEXT picks up
; W_BRANCH, which jumps back to the body start). Equal -> pop the
; 4-byte loop frame, skip those two cells and continue.
W_LOOP_R:
        sec
        lda     RSPL
        sbc     #2
        sta     SCRPTL
        lda     RSPH
        sbc     #0
        sta     SCRPTH              ; SCRPT -> limit cell
        ldy     #0
        lda     (SCRPTL),Y
        sta     SCR5                ; limit low
        iny
        lda     (SCRPTL),Y
        sta     SCR6                ; limit high
        ; increment the index at (RSPL)
        ldy     #0
        lda     (RSPL),Y
        clc
        adc     #1
        sta     SCR3
        bcc     wlr_hi
        iny
        lda     (RSPL),Y
        clc
        adc     #0
        sta     SCR4
        bra     wlr_stoi
wlr_hi:
        iny
        lda     (RSPL),Y
        sta     SCR4
wlr_stoi:
        ldy     #0
        lda     SCR3
        sta     (RSPL),Y
        iny
        lda     SCR4
        sta     (RSPL),Y
        ; index == limit ?
        lda     SCR3
        cmp     SCR5
        bne     wlr_jump
        lda     SCR4
        cmp     SCR6
        beq     wlr_exit
wlr_jump:
        jmp     NEXT                ; fall through: [W_BRANCH][target]
wlr_exit:
        sec
        lda     RSPL
        sbc     #4
        sta     RSPL
        bcs     wlr_ex1
        dec     RSPH
wlr_ex1:
        clc
        lda     IPL
        adc     #4                  ; skip [W_BRANCH][target]
        sta     IPL
        bcc     wlr_ex2
        inc     IPH
wlr_ex2:
        jmp     NEXT

;---------------------------------------------------------------;
; Phase 3: timer helper and core dictionary words.
;---------------------------------------------------------------;

; GET_MS: SV = system timer in milliseconds (16-bit, wraps).
; Neo6502 kernel group 1 function 1 returns the 32-bit 100Hz tick
; count (10ms/tick) in API_PARAMS+0..3. Take the low 16 bits and
; convert: ms = ticks*10 = (ticks<<3) + (ticks<<1).
GET_MS:
        ; API order matters: the emulator dispatches synchronously on
        ; the write to API_COMMAND ($FF00), so FUNCTION (and any params)
        ; must be set BEFORE the command byte, or the handler fires with
        ; the previous message's stale function/params.
        lda     #1                        ; function 1: read 100Hz timer
        sta     API_FUNCTION
        lda     #GRP_SYSTEM
        sta     API_COMMAND               ; command last: triggers dispatch
        jsr     WaitMessage
        ldy     #0
        lda     API_PARAMS,Y              ; ticks low
        sta     SCR1
        iny
        lda     API_PARAMS,Y              ; ticks high
        sta     SCR2
        lda     SCR1
        sta     SCR3                      ; unshifted copy of ticks
        lda     SCR2
        sta     SCR4
        asl     SCR1
        rol     SCR2                      ; ticks * 2
        asl     SCR1
        rol     SCR2                      ; ticks * 4
        asl     SCR1
        rol     SCR2                      ; ticks * 8
        asl     SCR3
        rol     SCR4                      ; ticks * 2 (from the copy)
        clc
        lda     SCR1
        adc     SCR3
        sta     SVL
        lda     SCR2
        adc     SCR4
        sta     SVH
        rts

; MS? ( -- u ): current system time in milliseconds.
W_MSQ:
        jsr     GET_MS
        jsr     PUSH
        jmp     NEXT

; ' ( -- xt ): parse the next word and produce its execution token.
; It parses the INPUT STREAM, so at top level (COMPFLG = 0) it pushes
; the xt as usual. Inside a colon definition -- reached via the [ ]
; window, which drops STATE to 0 so ' executes -- COMPFLG is still 1,
; so ' COMPILES [W_LIT][xt] into the definition body instead: every
; execution of the definition then pushes a fresh xt, which makes the
; [ ' NAME ] idiom repeatable. (Pushing at compile time would leave
; the xt on the data stack for exactly one run -- a second run of the
; definition would underflow and spawn a task on a garbage xt.) A
; bare ' compiled into a body runs at runtime with COMPFLG = 0 and
; parses a stale stream: unchanged legacy behaviour. The error path
; (no name / unknown word) compiles or pushes nothing and marks the
; debug port.
W_TICK:
        jsr     WORD
        lda     NAMBUF
        beq     wt_nf                     ; no name: error
        jsr     FIND
        lda     FNDOK
        beq     wt_nf                     ; unknown word: error
        lda     FCDL
        sta     SVL
        lda     FCDH
        sta     SVH
        lda     COMPFLG
        beq     wt_push                   ; top level: push the xt
        ; inside a definition: compile [W_LIT][xt] -- same shape as
        ; EXEC_LINE's number-compile path. SV keeps the xt across the
        ; first COMPILE_WORD (which clobbers only SCR1/SCR2,
        ; SCRPTL/SCRPTH and Y).
        lda     #<W_LIT
        sta     SCR1
        lda     #>W_LIT
        sta     SCR2
        jsr     COMPILE_WORD
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2
        jsr     COMPILE_WORD
        jmp     NEXT
wt_push:
        jsr     PUSH
        jmp     NEXT
wt_nf:
        lda     #'E'
        jsr     DEBUG_EMIT
        jmp     NEXT

; HERE ( -- addr ): next free dictionary byte.
W_HERE:
        lda     DPL
        sta     SVL
        lda     DPH
        sta     SVH
        jsr     PUSH
        jmp     NEXT

; ALLOT ( n -- ): allocate n bytes of dictionary space.
W_ALLOT:
        jsr     POP                     ; SV = n
        clc
        lda     DPL
        adc     SVL
        sta     DPL
        lda     DPH
        adc     SVH
        sta     DPH
        jmp     NEXT

; DOCONST: code field of a CONST. Entered via "jsr DOCONST" from
; its CFA; pushes the 16-bit constant stored in the 2 bytes right
; after the jsr, then resumes threading.
DOCONST:
        pla
        clc
        adc     #1                      ; first constant byte after the jsr
        sta     SVL
        pla
        adc     #0
        sta     SVH                    ; SV = address of the constant
        ldy     #0
        lda     (SVL),Y               ; stash value in SCR1/SCR2
        sta     SCR1
        iny
        lda     (SVL),Y
        sta     SCR2
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH                    ; SV = constant value
        jsr     PUSH
        jmp     NEXT

; CONST: value CONST name. Pop the value, parse a name, create a
; header whose code field is "jsr DOCONST", followed by the 2-byte
; constant value. Executing the word pushes that value.
W_CONST:
        jsr     WORD
        lda     NAMBUF
        bne     wcst_cont
        jmp     NEXT                    ; no name: abort (value kept)
wcst_cont:
        jsr     POP                     ; SV = constant value
        ; SCRPT = header start (DP)
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH
        ldy     #0
        lda     LASTL
        sta     (SCRPTL),Y
        iny
        lda     LASTH
        sta     (SCRPTL),Y
        iny
        lda     NAMBUF                  ; plain length (no flags)
        sta     (SCRPTL),Y
        iny
        ldx     #0
wcst_name:
        cpx     NAMBUF
        bcs     wcst_name_done
        lda     NAMBUF+1,X
        sta     (SCRPTL),Y
        iny
        inx
        jmp     wcst_name
wcst_name_done:
        ; CFA = SCRPT + Y + 2 (start of the jsr DOCONST sequence)
        tya
        clc
        adc     #2
        tax
        txa
        clc
        adc     SCRPTL
        sta     SCR1
        lda     SCRPTH
        bcc     wcst_hi
        inc     A
wcst_hi:
        sta     SCR2                    ; SCR1:SCR2 = CFA
        ; store CFA into the cfa field at (SCRPT),Y
        lda     SCR1
        sta     (SCRPTL),Y
        iny
        lda     SCR2
        sta     (SCRPTL),Y
        iny                             ; Y = CFA offset
        ; write "jsr DOCONST" at the CFA: [$20,<DOCONST,>DOCONST]
        lda     #$20
        sta     (SCRPTL),Y
        iny
        lda     #<DOCONST
        sta     (SCRPTL),Y
        iny
        lda     #>DOCONST
        sta     (SCRPTL),Y
        iny                             ; Y = CFA + 3
        ; DP := CFA + 3 (start of the 2-byte constant area)
        tya
        clc
        adc     SCRPTL
        sta     DPL
        lda     SCRPTH
        bcc     wcst_dp1
        inc     A
wcst_dp1:
        sta     DPH
        ; LAST := header start
        lda     SCRPTL
        sta     LASTL
        lda     SCRPTH
        sta     LASTH
        ; constant area: 2 value bytes at DP, DP += 2
        ; (DPL/H live on page 3: route the indexed store via SCRPT)
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH
        ldy     #0
        lda     SVL
        sta     (SCRPTL),Y
        iny
        lda     SVH
        sta     (SCRPTL),Y
        clc
        lda     DPL
        adc     #2
        sta     DPL
        bcc     wcst_done
        inc     DPH
wcst_done:
        jmp     NEXT

; DOVAR: code field of a VARIABLE. Entered via "jsr DOVAR" from
; its CFA; pushes the address of the data area (the bytes right
; after the jsr) on the data stack, then resumes threading.
DOVAR:
        pla
        clc
        adc     #1                      ; first data byte after the jsr
        sta     SVL
        pla
        adc     #0
        sta     SVH
        jsr     PUSH
        jmp     NEXT

; VARIABLE: parse a name, create a header whose code field is
; "jsr DOVAR", followed by 2 zero bytes of storage.
W_VAR:
        jsr     WORD
        lda     NAMBUF
        bne     wv_cont
        jmp     NEXT                    ; no name: abort
wv_cont:
        ; SCRPT = header start (DP)
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH
        ldy     #0
        lda     LASTL
        sta     (SCRPTL),Y
        iny
        lda     LASTH
        sta     (SCRPTL),Y
        iny
        lda     NAMBUF                  ; plain length (no flags)
        sta     (SCRPTL),Y
        iny
        ldx     #0
wv_name:
        cpx     NAMBUF
        bcs     wv_name_done
        lda     NAMBUF+1,X
        sta     (SCRPTL),Y
        iny
        inx
        jmp     wv_name
wv_name_done:
        ; CFA = SCRPT + Y + 2 (start of the jsr DOVAR sequence)
        tya
        clc
        adc     #2
        tax
        txa
        clc
        adc     SCRPTL
        sta     SCR1
        lda     SCRPTH
        bcc     wv_hi
        inc     A
wv_hi:
        sta     SCR2                    ; SCR1:SCR2 = CFA
        ; store CFA into the cfa field at (SCRPT),Y
        lda     SCR1
        sta     (SCRPTL),Y
        iny
        lda     SCR2
        sta     (SCRPTL),Y
        iny                             ; Y = CFA offset
        ; write "jsr DOVAR" at the CFA: [$20,<DOVAR,>DOVAR]
        lda     #$20
        sta     (SCRPTL),Y
        iny
        lda     #<DOVAR
        sta     (SCRPTL),Y
        iny
        lda     #>DOVAR
        sta     (SCRPTL),Y
        iny                             ; Y = CFA + 3
        ; DP := CFA + 3 (start of the 2-byte data area)
        tya
        clc
        adc     SCRPTL
        sta     DPL
        lda     SCRPTH
        bcc     wv_dp1
        inc     A
wv_dp1:
        sta     DPH
        ; LAST := header start
        lda     SCRPTL
        sta     LASTL
        lda     SCRPTH
        sta     LASTH
        ; data area: 2 zero bytes at DP, DP += 2
        ; (DPL/H live on page 3: route the indexed store via SCRPT)
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH
        ldy     #0
        lda     #0
        sta     (SCRPTL),Y
        iny
        sta     (SCRPTL),Y
        clc
        lda     DPL
        adc     #2
        sta     DPL
        bcc     wv_done
        inc     DPH
wv_done:
        jmp     NEXT

; >R ( n -- ): move TOS to the return stack.
W_TO_R:
        jsr     POP                     ; SV = TOS
        jsr     RSPUSH                  ; push on the Forth RS
        jmp     NEXT

; R> ( -- n ): move the top of the return stack to TOS.
W_FROM_R:
        jsr     RSPOP                   ; SV = RS top
        jsr     PUSH                    ; push SV: the item below TOS
                                        ; must survive (a direct TOSL/H
                                        ; overwrite would clobber it)
        jmp     NEXT

; I ( n -- n ): the DO..LOOP index (top of the loop frame).
W_I:
        ldy     #0
        lda     (RSPL),Y
        sta     SVL
        iny
        lda     (RSPL),Y
        sta     SVH
        jsr     PUSH
        jmp     NEXT

;***************************************************************
; Phase 4: cooperative multitasking
;***************************************************************

; PAUSE ( -- ): yield immediately. Pushes a 0 dummy cell (the
; resume-time POP in load_context needs one cell under TOS) and
; falls through into W_MS, which suspends the task for 0 ms --
; i.e. wake_at = now, so the task is immediately eligible again.
W_PAUSE:
        stz     SVL
        stz     SVH
        jsr     PUSH                ; push 0
        ; fall through to W_MS

; MS ( n -- ): suspend current task for n ms, switch to highest-
; priority ready task. wake_at = now + n is stored in the TCB;
; n itself is consumed here -- it is NOT left on the data stack.
; The 0 pushed by PAUSE (and the cell below MS's n) stays cached
; in TOS/mem[DSP] and is restored by load_context's POP, so the
; suspended task resumes with the same stack depth it yielded at.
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

; --- inline cooperative scheduler ---------------------------------
; Runs to completion inside W_MS (never yields itself). Scans the
; priority-sorted TCB list from the head; the first task that is
; time-ready AND semaphore-ready gets load_context'd. If none is
; ready: with a future timer pending, sleep until the earliest
; wake_at (FWAKE); otherwise (all blocked on semaphores) re-poll.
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
        bne     sched_wait_loop
        jmp     sched_start         ; all tasks blocked on semaphores: re-poll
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

; W_TASK_HALT: end of a task's trampoline ([xt][W_TASK_HALT]).
; The task is finished: unlink CUR_TASK from the list, then yield
; (wake=now) so the scheduler picks the next ready task. The saved
; IP is never used again - this task will not be re-selected.
W_TASK_HALT:
        jsr     ht_unlink           ; remove CUR from the list (if present)
ht_yield:
        stz     TOSL
        stz     TOSH
        jmp     W_MS

; ht_unlink: remove CUR_TASK from the FIRST_TASK list; no-op when it
; is not in the list (already removed). jsr/rts-balanced so tests
; can drive it directly (jsr ht_unlink) without the scheduler.
ht_unlink:
        ; Head check -- 16-bit: a low-byte-only compare would treat
        ; CUR as the head whenever it merely shares FIRST's low byte,
        ; clobbering FIRST_TASK with the foreign ->next.
        lda     CUR_TASK
        cmp     FIRST_TASK
        bne     ht_walk
        lda     CUR_TASK+1
        cmp     FIRST_TASK+1
        bne     ht_walk
        ; CUR is the head: FIRST_TASK = CUR->next. The walk below
        ; looks for a node whose ->next is CUR, and the head has no
        ; such node (it is only referenced from FIRST_TASK), so it
        ; can never remove the head itself.
        ldy     #TCB_NEXT
        lda     (CUR_TASK),Y
        sta     FIRST_TASK
        iny
        lda     (CUR_TASK),Y
        sta     FIRST_TASK+1
        rts
ht_walk:
        lda     FIRST_TASK
        sta     TMP_TASK
        lda     FIRST_TASK+1
        sta     TMP_TASK+1
ht_loop:
        ldy     #TCB_NEXT
        lda     (TMP_TASK),Y
        sta     SCR1
        iny
        lda     (TMP_TASK),Y
        sta     SCR2                ; SCR1/2 = TMP->next
        ora     SCR1
        beq     ht_rts              ; not in list (already removed)
        lda     SCR1
        cmp     CUR_TASK
        bne     ht_next
        lda     SCR2
        cmp     CUR_TASK+1
        bne     ht_next
        ; found CUR after TMP: splice it out (mid-list case)
        ldy     #TCB_NEXT
        lda     (CUR_TASK),Y
        sta     SCR3
        iny
        lda     (CUR_TASK),Y
        sta     SCR4                ; SCR3/4 = CUR->next
        ldy     #TCB_NEXT
        lda     SCR3
        sta     (TMP_TASK),Y
        iny
        lda     SCR4
        sta     (TMP_TASK),Y
ht_rts:
        rts
ht_next:
        lda     SCR1
        sta     TMP_TASK
        lda     SCR2
        sta     TMP_TASK+1
        jmp     ht_loop

; W_CREATE_TASK ( xt -- task_addr ): allocate and initialize a 108-byte
; TCB plus a 4-byte trampoline [xt][W_TASK_HALT] at DP.
W_CREATE_TASK:
        lda     TOSL                ; SV = xt -- read TOS directly: a POP
        sta     SVL                 ; would move the item below xt into
        lda     TOSH                ; TOS, where the task_addr result
        sta     SVH                 ; below would clobber it
        lda     DPL                 ; task_addr = DP
        sta     SCR1
        lda     DPH
        sta     SCR2
        clc
        lda     DPL
        adc     #<TCB_SIZE
        sta     DPL
        lda     DPH
        adc     #>TCB_SIZE
        sta     DPH
        ; zero TCB_WAKE(0,1), TCB_SEM(2,3), TCB_NEXT(4,5)
        ldy     #0
        lda     #0
        sta     (SCR1),Y
        iny
        sta     (SCR1),Y
        iny
        sta     (SCR1),Y
        iny
        sta     (SCR1),Y
        iny
        sta     (SCR1),Y
        iny
        sta     (SCR1),Y
        iny                         ; Y = 6
        ; TCB_PRIO(6,7) = 10
        lda     #10
        sta     (SCR1),Y
        iny
        lda     #0
        sta     (SCR1),Y
        iny                         ; Y = 8
        ; data stack dummy: 0 cell at task+74, TCB_DSP = task+74
        clc
        lda     SCR1
        adc     #74
        sta     SCR3
        lda     SCR2
        adc     #0
        sta     SCR4
        ldy     #0
        lda     #0
        sta     (SCR3),Y
        iny
        sta     (SCR3),Y            ; dummy 0 at task+74..75
        ldy     #TCB_DSP
        lda     SCR3
        sta     (SCR1),Y
        iny
        lda     SCR4
        sta     (SCR1),Y            ; TCB_DSP = task+74
        ; trampoline at the post-TCB DP: [xt][W_TASK_HALT]
        lda     DPL
        sta     SCR5
        lda     DPH
        sta     SCR6
        clc
        lda     DPL
        adc     #4
        sta     DPL
        lda     DPH
        adc     #0
        sta     DPH
        ldy     #0
        lda     SVL
        sta     (SCR5),Y            ; trampoline cell 0: xt
        iny
        lda     SVH
        sta     (SCR5),Y
        iny
        lda     #<W_TASK_HALT       ; trampoline cell 1: end-of-task
        sta     (SCR5),Y
        iny
        lda     #>W_TASK_HALT
        sta     (SCR5),Y
        ; Initial return stack (doc 4.3 step 5): store the
        ; trampoline address at task+TCB_RS_BOT+2 and point
        ; TCB_RSP at that cell. load_context's RSPOP then
        ; loads IPL with the TRAMPOLINE address, so NEXT
        ; reads cell 0 (the task's xt) and jumps into the
        ; task body; RSP lands on task+TCB_RS_BOT (+76), the
        ; empty-stack top, and the first nested RSPUSH reuses
        ; the consumed trampoline-copy cell at +78. (Setting
        ; TCB_RSP = tramp+2 instead would make RSPOP load
        ; IPL with W_TASK_HALT's CODE address - the xt cell
        ; would never execute.)
        clc
        lda     SCR1
        adc     #(TCB_RS_BOT+2)
        sta     SCR3
        lda     SCR2
        adc     #0
        sta     SCR4                ; SCR3/4 = task+78
        ldy     #TCB_RS_BOT+2
        lda     SCR5
        sta     (SCR1),Y            ; mem[task+78] = tramp_addr
        iny
        lda     SCR6
        sta     (SCR1),Y
        ldy     #TCB_RSP
        lda     SCR3
        sta     (SCR1),Y            ; TCB_RSP = task+78
        iny
        lda     SCR4
        sta     (SCR1),Y
        ; result: overwrite TOS (the xt slot) with task_addr; the
        ; item below xt is preserved -> ( xt -- task_addr )
        lda     SCR1
        sta     TOSL
        lda     SCR2
        sta     TOSH
        jmp     NEXT

; ADD_TASK ( task_addr -- ): insert the task into the priority-
; sorted list (lower prio value = runs first). Head-insert when
; the new task is at least as good as the head; otherwise walk to
; the first node whose next->prio >= new->prio and splice in
; front of it (stable: equal priorities keep list order).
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
        ; 16-bit subtract with carry chain: C=1 (bcs) <=> next >= new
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

;---------------------------------------------------------------;
; EXEC_XT trampoline: run the xt in SVL/SVH, rts back to the
; caller of EXEC_XT (via W_RETURN in the trampoline).
;---------------------------------------------------------------;
EXEC_XT:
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

;***************************************************************
; Compiler helpers
;***************************************************************

; COMPILE_WORD: compile the 16-bit xt in SCR1/SCR2 at DP, DP += 2.
; Clobbers Y. Uses SCRPTL/SCRPTH.
COMPILE_WORD:
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH
        ldy     #0
        lda     SCR1
        sta     (SCRPTL),Y
        iny
        lda     SCR2
        sta     (SCRPTL),Y
        clc
        lda     DPL
        adc     #2
        sta     DPL
        bcc     cw1
        inc     DPH
cw1:
        rts

; PATCH_DP: write DP (low,high) into the word at SCRPTL+2.
; SCRPTL points at a branch xt cell (W_0BRANCH/W_BRANCH); its
; 2-byte operand target word follows the xt.
PATCH_DP:
        ldy     #2
        lda     DPL
        sta     (SCRPTL),Y
        iny
        lda     DPH
        sta     (SCRPTL),Y
        rts

;***************************************************************
; Compiler words (all IMMEDIATE -- executed at compile time).
; Header len byte: bit7 = colon flag, bit6 = immediate.
;***************************************************************

; W_IF: compile [W_0BRANCH][placeholder]; push the 0BRANCH cell
; address for THEN/ELSE to patch.
W_IF:
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH            ; remember the 0BRANCH cell to patch
        lda     #<W_0BRANCH
        sta     SCR1
        lda     #>W_0BRANCH
        sta     SCR2
        jsr     COMPILE_WORD       ; [W_0BRANCH]
        lda     SCRPTL             ; the 0BRANCH xt cell -- COMPILE_WORD
        sta     SVL                ; clobbers SCRPT on the next call, so
        lda     SCRPTH             ; stash it now (PATCH_DP needs the xt
        sta     SVH                ; cell, not the placeholder)
        lda     #0
        sta     SCR1
        sta     SCR2
        jsr     COMPILE_WORD       ; [placeholder target]
        ; push the 0BRANCH xt cell onto the return stack (fixup stack)
        jsr     RSPUSH
        rts

; W_ELSE: patch the pending IF target to here, then compile
; [W_BRANCH][placeholder] and push the branch cell for THEN.
W_ELSE:
        jsr     RSPOP             ; SV = pending IF cell address
        lda     SVL
        sta     SCRPTL
        lda     SVH
        sta     SCRPTH
        jsr     PATCH_DP          ; IF target = here (start of ELSE body)
        lda     #<W_BRANCH
        sta     SCR1
        lda     #>W_BRANCH
        sta     SCR2
        jsr     COMPILE_WORD       ; [W_BRANCH]
        lda     SCRPTL             ; the W_BRANCH xt cell (COMPILE_WORD
        sta     SVL                ; clobbers SCRPT below) -- stash now
        lda     SCRPTH
        sta     SVH
        lda     #0
        sta     SCR1
        sta     SCR2
        jsr     COMPILE_WORD       ; [placeholder target]
        jsr     RSPUSH             ; push the W_BRANCH xt cell for THEN
        rts

; W_THEN: patch the pending branch target(s) to here.
; Pops one fixup address per pending branch. IF and ELSE each
; leave one entry, so we pop until... simplest: pop one and patch.
; (Nested IF/ELSE handled by the fixup stack discipline.)
W_THEN:
        jsr     RSPOP             ; SV = cell address to patch
        lda     SVL
        sta     SCRPTL
        lda     SVH
        sta     SCRPTH
        jsr     PATCH_DP
        rts

; W_BEGIN: push current DP (loop start) onto the fixup stack.
W_BEGIN:
        lda     DPL
        sta     SVL
        lda     DPH
        sta     SVH
        jsr     RSPUSH
        rts

; W_UNTIL: compile [W_0BRANCH][target = BEGIN position] (backward).
W_UNTIL:
        jsr     RSPOP             ; SV = BEGIN position
        lda     SVL
        sta     SCR3
        lda     SVH
        sta     SCR4              ; SCR3/4 = backward target
        lda     #<W_0BRANCH
        sta     SCR1
        lda     #>W_0BRANCH
        sta     SCR2
        jsr     COMPILE_WORD       ; [W_0BRANCH]
        lda     SCR3
        sta     SCR1
        lda     SCR4
        sta     SCR2
        jsr     COMPILE_WORD       ; [target]
        rts

; W_DO_C ( compile-time "DO" ): compile [W_DO_R]; push the position
; after it as LOOP's branch-back target.
W_DO_C:
        lda     #<W_DO_R
        sta     SCR1
        lda     #>W_DO_R
        sta     SCR2
        jsr     COMPILE_WORD       ; [W_DO_R]
        ; LOOP's branch-back target = DP (cell after DO)
        lda     DPL
        sta     SVL
        lda     DPH
        sta     SVH
        jsr     RSPUSH
        rts

; W_LOOP_C ( compile-time "LOOP" ): compile
; [W_LOOP_R][W_BRANCH][target]; pop target (pushed by DO).
W_LOOP_C:
        jsr     RSPOP             ; SV = loop-back target
        lda     SVL
        sta     SCR3
        lda     SVH
        sta     SCR4              ; SCR3/4 = target
        lda     #<W_LOOP_R
        sta     SCR1
        lda     #>W_LOOP_R
        sta     SCR2
        jsr     COMPILE_WORD       ; [W_LOOP_R]
        lda     #<W_BRANCH
        sta     SCR1
        lda     #>W_BRANCH
        sta     SCR2
        jsr     COMPILE_WORD       ; [W_BRANCH]
        lda     SCR3
        sta     SCR1
        lda     SCR4
        sta     SCR2
        jsr     COMPILE_WORD       ; [target]
        rts

; W_DO_R ( runtime DO ): ( n1 n2 -- ) n1=limit (NOS), n2=index (TOS).
; Pops both from the data stack; pushes limit then index onto the
; return stack (index on top, at (RSPL)).
W_DO_R:
        jsr     POP               ; SV = index (n2), TOS = limit (n1)
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2              ; save index
        jsr     POP               ; SV = limit (n1), both data slots gone
        jsr     RSPUSH            ; push limit
        lda     SCR1
        sta     SVL
        lda     SCR2
        sta     SVH
        jsr     RSPUSH            ; push index (top)
        jmp     NEXT

; W_SEMI ( ; ): compile [W_EXIT], STATE := 0, COMPFLG := 0.
W_SEMI:
        lda     #<W_EXIT
        sta     SCR1
        lda     #>W_EXIT
        sta     SCR2
        jsr     COMPILE_WORD
        lda     #0
        sta     STATE
        stz     COMPFLG                   ; no definition open any more
        rts

;***************************************************************
; W_LBRACK ( [ ): enter interpretive state (STATE := 0).
; IMMEDIATE: at compile time EXEC_INDIRECT runs it (rts-style,
; ends below); at interpret level the immediate-skip in EXEC_LINE
; makes it a harmless no-op (STATE is already 0 there). Lets a
; definition interpret part of its own line -- e.g. [ ' NAME ]
; resolves NAME against the live input stream; COMPFLG is still 1
; inside the definition, so ' compiles the xt as a literal and
; every execution of the definition pushes a fresh one (repeatable)
; for the compiled tail to consume.
;***************************************************************
W_LBRACK:
        lda     #0
        sta     STATE
        rts

;***************************************************************
; W_RBRACK ( ] ): resume compile state (STATE := 1). NON-immediate
; and threaded-style (ends jmp NEXT): after [ it is interpreted
; (STATE = 0), so EXEC_XT runs it and the thread must continue on
; to W_RETURN. COMPFLG is untouched by [ and ] -- it tracks the
; open definition, not the compile state. Accepted rough edge:
; typing ] at top level sets STATE = 1 with no definition open --
; the next word compiles as dictionary garbage until a stray ';'
; clears STATE (ANS leaves ] at top level undefined too).
;***************************************************************
W_RBRACK:
        lda     #1
        sta     STATE
        jmp     NEXT

;***************************************************************
; W_DOTQUOTE ( rts-style ): ." string"
; EXEC_LINE intercepts the token ." before FIND (see el_dotquote),
; so this runs in both modes: it must end in rts, not jmp NEXT.
; At interpret level (STATE = 0) print the characters until the
; closing '"' and advance INOFF past it. At compile level
; (STATE <> 0) compile one xt [W_DQPRINT], then a length byte,
; then the string bytes. W_DQPRINT (runtime) reads the length
; byte at IP, prints that many bytes starting at IP+1, advances
; IP past the string and continues with NEXT -- so the string
; bytes sit in the thread between the xt and the following xts,
; and the thread resumes correctly after them.
; A missing closing '"' ends the string at end-of-line.
;***************************************************************
W_DOTQUOTE:
        lda     INOFF
        tax                         ; X = TIB index
        cpx     TIBBASE             ; X > length: no characters at all;
        beq     dq_start           ; X == length: last char is still valid
        bcs     dq_eof
        lda     TIBBASE,X
        cmp     #' '
        bne     dq_start           ; first char is not the delimiter
        inx                         ; skip the single delimiter space
        bra     dq_start           ; (do not fall into dq_eof below)
dq_eof:                        ; placed here: bcs from entry is short
        lda     STATE
        bne     dq_c_count       ; compile: empty string (count pass ends
        jmp     dq_i_end          ; at once: X > TIBBASE)
dq_start:
        lda     STATE
        bne     dq_c_count       ; compile (near): short branch
        jmp     dq_interp        ; interpret: jmp (beq would be too far)
        ; --- compile mode: count the string, compile [W_DQPRINT],
        ; then store [len][string] at DP. COMPILE_WORD clobbers
        ; only SCRPTL/SCRPTH and Y, so the start index survives
        ; in SCR6.
dq_c_count:
        stx     SCR6              ; save string start index
        stz     CNT               ; string length
dq_c_loop:
        cpx     TIBBASE
        beq     dq_c_check        ; X == length: last char is still valid
        bcs     dq_c_count_done   ; end of line: unterminated -> end
dq_c_check:
        lda     TIBBASE,X
        cmp     #'"'
        beq     dq_c_count_close
        inc     CNT
        inx
        jmp     dq_c_loop
dq_c_count_close:
        inx                         ; consume the closing '"'
dq_c_count_done:
        stx     INOFF
        lda     #<W_DQPRINT
        sta     SCR1
        lda     #>W_DQPRINT
        sta     SCR2
        jsr     COMPILE_WORD     ; [W_DQPRINT]
        ; store [len] then the string bytes at DP
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH
        ldy     #0
        lda     CNT
        sta     (SCRPTL),Y       ; length byte
        inc     SCRPTL
        bne     dq_c_len_adv
        inc     SCRPTH
dq_c_len_adv:
        ldx     SCR6
dq_c_store:
        cpx     TIBBASE
        beq     dq_c_scheck       ; X == length: last char is still valid
        bcs     dq_c_store_done   ; end of line: unterminated -> end
dq_c_scheck:
        lda     TIBBASE,X
        cmp     #'"'
        beq     dq_c_store_done   ; closing '"' ends the string
        ldy     #0
        sta     (SCRPTL),Y
        inc     SCRPTL
        bne     dq_c_store_adv
        inc     SCRPTH
dq_c_store_adv:
        inx
        jmp     dq_c_store
dq_c_store_done:
        lda     SCRPTL
        sta     DPL
        lda     SCRPTH
        sta     DPH              ; DP = end of string bytes
        rts
dq_interp:
        ; --- interpret mode: print until the closing '"' ---
dq_i_loop:
        cpx     TIBBASE
        beq     dq_i_check        ; X == length: last char is still valid
        bcs     dq_i_end
dq_i_check:
        lda     TIBBASE,X
        cmp     #'"'
        beq     dq_i_close
        jsr     WriteCharacter    ; preserves A/X/Y/ZP; loop re-flags
        inx
        jmp     dq_i_loop
dq_i_close:
        inx                         ; consume the closing '"'
dq_i_end:
        stx     INOFF
        rts

;***************************************************************
; W_DQPRINT ( -- )  runtime for compiled ." : IP (already past
; the xt, via NEXT) points at a length byte followed by that
; many string bytes in the thread. Print them, advance IP past
; the string and continue with NEXT. WriteCharacter preserves
; A/X/Y and zero page, so CNT survives the print loop.
;***************************************************************
W_DQPRINT:
        lda     (IPL)             ; length byte at IP
        sta     CNT
        inc     IPL
        bne     dq_p_adv
        inc     IPH
dq_p_adv:
        lda     CNT
        beq     dq_p_done        ; empty string: nothing to print
dq_p_loop:
        lda     (IPL)
        jsr     WriteCharacter
        inc     IPL
        bne     dq_p_next
        inc     IPH
dq_p_next:
        dec     CNT
        bne     dq_p_loop
dq_p_done:
        jmp     NEXT

;***************************************************************
; W_SQUOTE ( rts-style ): S" string" -- ANS string word. Interpret:
; copy the string into the $C000 buffer and push its address
; (deeper) and the length (on top) -- a TIB address would be
; overwritten by the next input line. Compile: count the string,
; compile [W_SQPRINT] then store [len][string] at DP, like ." .
; Mirrors W_DOTQUOTE's entry and loops (last-char beq fix).
;***************************************************************
W_SQUOTE:
        lda     INOFF
        tax                         ; X = TIB index
        cpx     TIBBASE             ; X > length: no characters at all;
        beq     sq_start           ; X == length: last char is still valid
        bcs     sq_eof
        lda     TIBBASE,X
        cmp     #' '
        bne     sq_start           ; first char is not the delimiter
        inx                         ; skip the single delimiter space
        bra     sq_start           ; (do not fall into sq_eof below)
sq_eof:                        ; placed here: bcs from entry is short
        lda     STATE
        bne     sq_c_count       ; compile: empty string (count pass ends
        jmp     sq_i_end          ; at once: X > TIBBASE)
sq_start:
        lda     STATE
        bne     sq_c_count       ; compile (near): short branch
        jmp     sq_interp        ; interpret: jmp (beq would be too far)
        ; --- compile mode: count the string, compile [W_SQPRINT],
        ; then store [len][string] at DP. COMPILE_WORD clobbers
        ; only SCRPTL/SCRPTH and Y, so the start index survives
        ; in SCR6.
sq_c_count:
        stx     SCR6              ; save string start index
        stz     CNT               ; string length
sq_c_loop:
        cpx     TIBBASE
        beq     sq_c_check        ; X == length: last char is still valid
        bcs     sq_c_count_done   ; end of line: unterminated -> end
sq_c_check:
        lda     TIBBASE,X
        cmp     #'"'
        beq     sq_c_count_close
        inc     CNT
        inx
        jmp     sq_c_loop
sq_c_count_close:
        inx                         ; consume the closing '"'
sq_c_count_done:
        stx     INOFF
        lda     #<W_SQPRINT
        sta     SCR1
        lda     #>W_SQPRINT
        sta     SCR2
        jsr     COMPILE_WORD     ; [W_SQPRINT]
        ; store [len] then the string bytes at DP
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH
        ldy     #0
        lda     CNT
        sta     (SCRPTL),Y       ; length byte
        inc     SCRPTL
        bne     sq_c_len_adv
        inc     SCRPTH
sq_c_len_adv:
        ldx     SCR6
sq_c_store:
        cpx     TIBBASE
        beq     sq_c_scheck       ; X == length: last char is still valid
        bcs     sq_c_store_done   ; end of line: unterminated -> end
sq_c_scheck:
        lda     TIBBASE,X
        cmp     #'"'
        beq     sq_c_store_done   ; closing '"' ends the string
        ldy     #0
        sta     (SCRPTL),Y
        inc     SCRPTL
        bne     sq_c_store_adv
        inc     SCRPTH
sq_c_store_adv:
        inx
        jmp     sq_c_store
sq_c_store_done:
        lda     SCRPTL
        sta     DPL
        lda     SCRPTH
        sta     DPH              ; DP = end of string bytes
        rts
sq_interp:
        stx     SCR6              ; save string start index
        stz     CNT               ; string length
sq_i_loop:
        cpx     TIBBASE
        beq     sq_i_check        ; X == length: last char is still valid
        bcs     sq_i_end
sq_i_check:
        lda     TIBBASE,X
        cmp     #'"'
        beq     sq_i_close
        inc     CNT
        inx
        jmp     sq_i_loop
sq_i_close:
        inx                         ; consume the closing '"'
        stx     INOFF
        ; Copy the string into the dedicated $C000 buffer: a TIB
        ; address would be overwritten by the next input line
        ; (e.g. a following TYPE line rewrites TIB[1..4], so the
        ; first byte seen at the old addr becomes 'E' from
        ; "TYPE"). $C000-$C0FA is free RAM (INCLUDE uses it only
        ; transiently); the next S" overwrites it, as expected
        ; for a scratch string buffer.
        lda     CNT
        sta     SCR1              ; remaining count
        ldy     #0               ; dest offset
        lda     SCR6
        tax                      ; X = TIB start index
sq_i_copy:
        lda     SCR1
        beq     sq_i_copy_done
        lda     TIBBASE,X
        sta     $C000,Y
        inx
        iny
        dec     SCR1
        jmp     sq_i_copy
sq_i_copy_done:
        lda     #$00
        sta     SVL
        lda     #$C0
        sta     SVH               ; addr = $C000 buffer
        jsr     PUSH             ; push addr (deeper)
        lda     CNT
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH             ; push len (on top)
        rts
sq_i_end:
        stx     INOFF
        rts

;***************************************************************
; W_SQPRINT ( -- addr len )  runtime for compiled S" : IP (already
; past the xt, via NEXT) points at a length byte followed by that
; many string bytes in the thread. Push the address of the first
; char (deeper) and the length (on top), advance IP past the
; string and continue with NEXT. PUSH preserves IPL/IPH/CNT.
;***************************************************************
W_SQPRINT:
        lda     (IPL)             ; length byte at IP
        sta     CNT              ; save len
        inc     IPL
        bne     sq_p_adv1
        inc     IPH              ; IP = first char = addr
sq_p_adv1:
        lda     IPL
        sta     SVL
        lda     IPH
        sta     SVH
        jsr     PUSH             ; push addr (deeper)
        lda     CNT
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH             ; push len (on top)
        ldx     CNT              ; X = len: advance IP past the string
sq_p_loop:
        dex
        bmi     sq_p_done
        inc     IPL
        bne     sq_p_loop
        inc     IPH
        jmp     sq_p_loop
sq_p_done:
        jmp     NEXT

;***************************************************************
; W_COLON ( : ): the name was already parsed into NAMBUF by the
; caller. Create a dictionary header at DP:
;   [link=LAST:2][len|$80:1][name][cfa:2]
; then write the 3-byte "jsr DOCOL" ($20,<DOCOL,>DOCOL) at the CFA
; and set STATE=1; threaded xt cells follow from CFA+3.
; Guarded: does nothing if already compiling (STATE<>0).
; Executed at interpret level via the trampoline, so it ends jmp NEXT.
;***************************************************************
W_COLON:
        lda     STATE
        bne     wc_abort            ; nested definition: ignore
        jsr     WORD                ; parse the new word's name
        lda     NAMBUF
        beq     wc_abort            ; no name given: abort
        jmp     wc_cont
wc_abort:                           ; kept close: the body below is >127 bytes
        jmp     NEXT
wc_cont:
        lda     DPL
        sta     SCRPTL
        lda     DPH
        sta     SCRPTH              ; SCRPT = header start
        ldy     #0
        lda     LASTL
        sta     (SCRPTL),Y
        iny
        lda     LASTH
        sta     (SCRPTL),Y
        iny
        lda     NAMBUF
        ora     #$80                ; colon flag
        sta     (SCRPTL),Y
        iny
        ldx     #0                  ; 0-based index into the name
wc_name:
        cpx     NAMBUF
        bcs     wc_name_done        ; X >= count: all name chars copied
        lda     NAMBUF+1,X          ; X=0 -> NAMBUF[1] (first char)
        sta     (SCRPTL),Y
        iny
        inx
        jmp     wc_name
wc_name_done:
        ; Y = 3 + count = offset of the cfa field.
        ; CFA (code start) = SCRPT + (Y + 2).
        tya
        clc
        adc     #2
        tax                         ; X = Y + 2 = CFA offset
        txa
        clc
        adc     SCRPTL
        sta     SCR1                ; CFA low
        lda     SCRPTH
        bcc     wc_hi
        inc     A
wc_hi:
        sta     SCR2                ; CFA high
        ; store CFA into the cfa field at (SCRPT),Y
        lda     SCR1
        sta     (SCRPTL),Y
        iny
        lda     SCR2
        sta     (SCRPTL),Y
        iny                         ; Y = CFA offset
        ; write "jsr DOCOL" at the CFA: [$20,<DOCOL,>DOCOL]
        lda     #$20
        sta     (SCRPTL),Y
        iny
        lda     #<DOCOL
        sta     (SCRPTL),Y
        iny
        lda     #>DOCOL
        sta     (SCRPTL),Y
        iny                         ; Y = CFA + 3
        ; DP := CFA + 3 (first threaded xt cell)
        tya
        clc
        adc     SCRPTL
        sta     DPL
        lda     SCRPTH
        bcc     wc_dp1
        inc     A
wc_dp1:
        sta     DPH
        ; LAST := header start
        lda     SCRPTL
        sta     LASTL
        lda     SCRPTH
        sta     LASTH
        lda     #1
        sta     STATE
        sta     COMPFLG                   ; a definition is open: ' compiles
        jmp     NEXT                      ; xt literals inside it, not pushes

;***************************************************************
; PROMPT: print the input prompt. The cooperative READ_LINE (RDLDEF)
; echoes each character itself as it is typed, so the prompt is NOT
; captured in the TIB and no PROMPTLEN skip is needed (INOFF starts
; at 1). PROMPTLEN is retained as documentation of the old kernel
; ReadLine behaviour.
;***************************************************************
PROMPTLEN = 2
PROMPT:
        lda     #'>'
        jsr     WriteCharacter
        lda     #' '
        jsr     WriteCharacter
        rts

;***************************************************************
; ST_SET / COPYNAM / ST_EDSET: string-copy helpers called only by
; the boot self-test (ST_SET fills the TIB, COPYNAM fills NAMBUF,
; ST_EDSET fills EDLINEBUF), so they are assembled out of the
; production image (CI builds only).
;***************************************************************
.if TESTBOOT
;***************************************************************
; ST_SET: copy a NUL-terminated string at (SCRPTL/SCRPTH) into the
; TIB as a length-prefixed line; set INOFF to skip the prompt.
;***************************************************************
ST_SET:
        ldy     #0
sts_len:
        lda     (SCRPTL),Y
        beq     sts_lenok
        iny
        jmp     sts_len
sts_lenok:
        sty     TIBBASE              ; TIB[0] = length
        sty     TIBLEN
        ldy     #0
sts_copy:
        cpy     TIBBASE
        beq     sts_cdone
        lda     (SCRPTL),Y
        sta     TIBBASE+1,Y
        iny
        jmp     sts_copy
sts_cdone:
        lda     #1                  ; no prompt in test input
        sta     INOFF
        rts

;***************************************************************
; COPYNAM: copy the NUL-terminated string at (SCRPTL/SCRPTH) into
; NAMBUF, upper-cased (as WORD would produce), for direct FIND /
; NUMBER testing.
;***************************************************************
COPYNAM:
        ldy     #0
        ldx     #0
cn_loop:
        lda     (SCRPTL),Y
        beq     cn_done
        jsr     UPPER
        sta     NAMBUF+1,X          ; store at NAMBUF[1+X] ...
        inx                         ; ... then advance (first char -> [1])
        iny
        jmp     cn_loop
cn_done:
        stx     NAMBUF
        rts

; ST_EDSET: copy the NUL-terminated string at (SCRPTL/SCRPTH) into
; EDLINEBUF as a length-prefixed line [len][chars]. Test helper for
; the editor self-test (stands in for the editor's own write-back).
ST_EDSET:
        ldy     #0
sed_len:
        lda     (SCRPTL),Y
        beq     sed_lenok
        iny
        jmp     sed_len
sed_lenok:
        sty     EDLINEBUF               ; EDLINEBUF[0] = length
        ldy     #0
sed_copy:
        lda     (SCRPTL),Y
        beq     sed_done
        sta     EDLINEBUF+1,Y
        iny
        jmp     sed_copy
sed_done:
        rts
.endif

;***************************************************************
; File I/O (API group 3).
;
; SAVE ( -- )   stores the runtime dictionary -- the words defined
;               with : since boot -- to a file.
; LOAD ( -- )   loads it back and restores DP / LAST.
;
; The filename is the NEXT word on the input line (upper-cased by
; WORD), e.g.   SAVE myname   or   LOAD myname
;
; File format:  [DP:2][LAST:2]  then the dictionary bytes
;               DICT_END .. DP.  Addresses are absolute, so a
;               saved image is only valid when reloaded at the
;               same DICT_END (always true for this system).
;***************************************************************

; FIO_TRIGGER: A = function number; API_PARAMS must already be set.
; Stores the function, writes the group to the control port (the
; emulator dispatches synchronously on that write) and waits.
FIO_TRIGGER:
        sta     API_FUNCTION
        lda     #GRP_FILEIO
        sta     API_COMMAND               ; trigger dispatch
        jsr     WaitMessage
        rts

; F_OPEN: open FCHAN on the length-prefixed name at NAMBUF,
; mode from FMODE. Result in FERR.
F_OPEN:
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #<NAMBUF
        sta     API_PARAMS+1
        lda     #>NAMBUF
        sta     API_PARAMS+2
        lda     FMODE
        sta     API_PARAMS+3
        lda     #FN_FILE_OPEN
        jsr     FIO_TRIGGER
        lda     API_ERROR
        sta     FERR
        rts

; F_CLOSE: close FCHAN. Result in FERR.
F_CLOSE:
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #FN_FILE_CLOSE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        sta     FERR
        rts

; W_SAVE ( -- ): parse a filename, store the runtime dictionary.
W_SAVE:
        jsr     WORD                      ; filename -> NAMBUF
        lda     NAMBUF
        bne     save_go                   ; have a name?
        jmp     NEXT                      ; no name: nothing to do
save_go:
        lda     #3                        ; mode 3: create / truncate
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     save_bail                 ; open failed
        ; build the header [DP:2][LAST:2]
        lda     DPL
        sta     HDRBUF+0
        lda     DPH
        sta     HDRBUF+1
        lda     LASTL
        sta     HDRBUF+2
        lda     LASTH
        sta     HDRBUF+3
        ; write the 4-byte header
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #<HDRBUF
        sta     API_PARAMS+1
        lda     #>HDRBUF
        sta     API_PARAMS+2
        lda     #4
        sta     API_PARAMS+3
        lda     #0
        sta     API_PARAMS+4
        lda     #FN_FILE_WRITE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     save_close
        ; count = DP - DICT_END  (SCR1/SCR2)
        sec
        lda     DPL
        sbc     #<DICT_END
        sta     SCR1
        lda     DPH
        sbc     #>DICT_END
        sta     SCR2
        lda     SCR1
        ora     SCR2
        beq     save_close                ; empty runtime dictionary
        ; write the dictionary bytes DICT_END..DP
        lda     SCR1
        sta     API_PARAMS+3
        lda     SCR2
        sta     API_PARAMS+4
        lda     #<DICT_END
        sta     API_PARAMS+1
        lda     #>DICT_END
        sta     API_PARAMS+2
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #FN_FILE_WRITE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     save_close
save_close:
        jsr     F_CLOSE
save_bail:
        jmp     NEXT

; W_LOAD ( -- ): parse a filename, load the runtime dictionary.
W_LOAD:
        jsr     WORD                      ; filename -> NAMBUF
        lda     NAMBUF
        bne     load_go                   ; have a name?
        jmp     NEXT                      ; no name: nothing to do
load_go:
        lda     #0                        ; mode 0: read-only
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        beq     load_readhdr              ; opened: read the header
        jmp     NEXT                      ; open failed: nothing to do
load_readhdr:
        ; read the 4-byte header
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #<HDRBUF
        sta     API_PARAMS+1
        lda     #>HDRBUF
        sta     API_PARAMS+2
        lda     #4
        sta     API_PARAMS+3
        lda     #0
        sta     API_PARAMS+4
        lda     #FN_FILE_READ
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     load_close
        ; count = header.DP - DICT_END  (SCR1/SCR2)
        sec
        lda     HDRBUF+0
        sbc     #<DICT_END
        sta     SCR1
        lda     HDRBUF+1
        sbc     #>DICT_END
        sta     SCR2
        bcs     load_range_ok             ; R3: header DP >= DICT_END
        bra     load_close                ; DP below dictionary: junk file
load_range_ok:
        ; R3: DP must not pass EDTXTBASE ($8000) -- the runtime
        ; dictionary may not grow into the editor text store.
        lda     HDRBUF+1
        cmp     #>EDTXTBASE
        bcc     load_last_ok              ; DP < $8000: fine
        bne     load_close                ; DP > $8000: overlaps store
        lda     HDRBUF+0
        bne     load_close                ; DP > $8000 (hi == $80)
load_last_ok:
        ; R3: LAST must point strictly below DP (the last header
        ; always ends before the dictionary end).
        lda     HDRBUF+3
        cmp     HDRBUF+1
        bcc     load_count                ; LAST hi < DP hi: fine
        bne     load_close                ; LAST hi > DP hi: junk
        lda     HDRBUF+2
        cmp     HDRBUF+0
        bcs     load_close                ; LAST >= DP: junk
load_count:
        lda     SCR1
        ora     SCR2
        beq     load_restore              ; empty runtime dictionary
        ; read the dictionary bytes into DICT_END
        lda     SCR1
        sta     API_PARAMS+3
        lda     SCR2
        sta     API_PARAMS+4
        lda     #<DICT_END
        sta     API_PARAMS+1
        lda     #>DICT_END
        sta     API_PARAMS+2
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #FN_FILE_READ
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     load_close
load_restore:
        ; restore DP and LAST from the header
        lda     HDRBUF+0
        sta     DPL
        lda     HDRBUF+1
        sta     DPH
        lda     HDRBUF+2
        sta     LASTL
        lda     HDRBUF+3
        sta     LASTH
        jsr     F_CLOSE
        jmp     NEXT
load_close:
        jsr     F_CLOSE
load_bail:
        jmp     NEXT

;***************************************************************
; W_INCLUDE ( -- ): parse a filename, read the whole text file into
; the INCLUDE buffer (INCRED) and interpret every line, like ED_RUN
; does for the editor store. Lines are split on CR or LF; a line
; longer than the TIB (255 chars) is reported (?E) and skipped
; without running, so a truncated line can never leave STATE
; dangling; the file must fit INCCAP bytes or nothing is
; interpreted. INCLUDE cannot nest -- the line walker and the TIB
; do not stack -- so a nested INCLUDE is refused. Any failure
; (open, size, read, nest) reports "?F" on the console; a failed
; file leaves the dictionary as it was. A file that ends inside a
; colon definition rolls that definition back out (DP/LAST restored,
; STATE cleared) and reports "?E", so compile mode can never leak
; into the REPL. EXEC_LINE shares the TIB,
; so words left after INCLUDE on the same line are dropped (the
; buffer holds the file's last line when INCLUDE returns). The
; caller's thread pointer is saved around the inner runs and
; restored for the final NEXT, so INCLUDE works both from a
; console line and inside a colon definition.
;***************************************************************
W_INCLUDE:
        lda     INCFLAG
        bne     inc_t3                   ; nested INCLUDE: refuse without
                                          ; touching the save slots -- the
                                          ; outer include owns INCSVL/
                                          ; INCDPL... and is mid-scan
        lda     IPL                       ; save the caller's thread
        sta     INCSVL                    ; pointer: the inner EXEC_LINE
        lda     IPH                       ; runs reset IPL/IPH to the
        sta     INCSVH                    ; trampoline (see INCSVL)
        lda     DPL                       ; save DP/LAST: a file
        sta     INCDPL                    ; truncated mid-definition
        lda     DPH                       ; rolls back to these at
        sta     INCDSH                    ; incl_done (see incl_trunc)
        lda     LASTL
        sta     INCLPL
        lda     LASTH
        sta     INCLSH
        jsr     WORD                      ; filename -> NAMBUF
        lda     NAMBUF
        bne     incl_go
        jmp     NEXT                      ; no name: nothing to do
inc_t3: jsr     WORD                      ; nested: eat the filename so
        jmp     incl_refuse              ; the refusal leaves nothing
inc_t1: jmp     incl_fail                ; trampolines: the far error
inc_t2: jmp     incl_nofile              ; targets are out of bne range
incl_go:
        lda     #1
        sta     INCFLAG
        lda     #0                        ; mode 0: read-only
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     inc_t2                   ; open failed: ?F
        ; fn 10: file size (u32) -> API_PARAMS+1..+4
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #FN_FILE_SIZE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     inc_t1
        ; the size must fit INCCAP ($3C00): reject u32 > $3C00
        lda     API_PARAMS+3
        ora     API_PARAMS+4
        bne     inc_t1                   ; size >= $10000
        lda     API_PARAMS+2
        cmp     #>INCCAP
        bcc     incl_read                 ; hi < $3C: fits
        bne     inc_t1                   ; hi > $3C: too big
        lda     API_PARAMS+1
        bne     inc_t1                   ; hi == $3C, lo != 0: too big
incl_read:
        ; read the whole file into INCRED (size <= $3C00 fits the
        ; int16 request); the kernel writes the byte count back to
        ; API_PARAMS+3/4 (short reads included)
        lda     API_PARAMS+1
        sta     API_PARAMS+3
        lda     API_PARAMS+2
        sta     API_PARAMS+4
        lda     #<INCRED
        sta     API_PARAMS+1
        lda     #>INCRED
        sta     API_PARAMS+2
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #FN_FILE_READ
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     inc_t1
        ; region = INCRED .. INCRED + count; start the line walker
        clc
        lda     #<INCRED
        adc     API_PARAMS+3
        sta     INENDL
        lda     #>INCRED
        adc     API_PARAMS+4
        sta     INENDH
        lda     #<INCRED
        sta     INCPTL
        lda     #>INCRED
        sta     INCPTH
        lda     #0
        sta     STATE                     ; never start in compile mode
incl_line:
        stz     TIBLEN                    ; new line: length 0
        ldy     #0
incl_sloop:
        ; walker vs region end (16-bit compare)
        lda     INCPTH
        cmp     INENDH
        bcc     incl_sget
        bne     incl_flush                ; walker past end: done
        lda     INCPTL
        cmp     INENDL
        bcs     incl_flush                ; walker at end: done
incl_sget:
        lda     (INCPTL),Y               ; char (Y = 0)
        cmp     #$0D
        beq     incl_term                 ; CR ends the line
        cmp     #$0A
        beq     incl_term                 ; LF ends the line
        ; append to the TIB (cap: 255 chars). The length check
        ; clobbers A, so reload the char (Y is still 0) for the
        ; store -- storing A directly would store the length.
        lda     TIBLEN
        cmp     #255
        bcs     incl_long                 ; over-long line: skip it
        tax
        lda     (INCPTL),Y
        sta     TIBBASE+1,X
        inx
        stx     TIBLEN
        ; advance the walker
        inc     INCPTL
        bne     incl_sloop
        inc     INCPTH
        jmp     incl_sloop
incl_term:
        ; CR/LF found: step past it and run the line
        inc     INCPTL
        bne     incl_exec
        inc     INCPTH
incl_exec:
        lda     TIBLEN
        beq     incl_line                 ; empty line: nothing to run
        sta     TIBBASE                   ; TIB[0] = length
        lda     #1
        sta     INOFF                     ; no prompt: parse from char 1
        jsr     EXEC_LINE
        jmp     incl_line
incl_long:
        ; line > 255 chars: report ?E and skip the rest of it --
        ; the partial line never runs, so STATE stays consistent
        ldy     #0
        lda     #'?'
        jsr     WriteCharacter
        lda     #'E'
        jsr     DEBUG_EMIT
incl_lskip:
        lda     INCPTH
        cmp     INENDH
        bcc     incl_lget
        bne     incl_line                 ; walker past end: done
        lda     INCPTL
        cmp     INENDL
        bcs     incl_line                 ; walker at end: done
incl_lget:
        lda     (INCPTL),Y
        cmp     #$0D
        beq     incl_line                 ; CR: over-long line finished
        cmp     #$0A
        beq     incl_line                 ; LF: over-long line finished
        inc     INCPTL
        bne     incl_lskip
        inc     INCPTH
        jmp     incl_lskip
incl_flush:
        ; end of region: run the last line if it has no terminator
        lda     TIBLEN
        beq     incl_done
        sta     TIBBASE
        lda     #1
        sta     INOFF
        jsr     EXEC_LINE
incl_done:
        jsr     F_CLOSE
        stz     INCFLAG
        lda     STATE
        bne     incl_trunc                ; file ended mid-definition
        lda     INCSVL                    ; restore the caller's thread
        sta     IPL                       ; pointer: the last inner
        lda     INCSVH                    ; EXEC_LINE left IPL past the
        sta     IPH                       ; trampoline, so the final
        jmp     NEXT                      ; NEXT must resume the caller
incl_fail:
        jsr     F_CLOSE                   ; channel was open: close it
incl_nofile:
        ; open failed: the kernel creates no handle on a failed
        ; open (FISOpenFileHandle assigns the handle only after a
        ; successful fopen), so there is nothing to close here --
        ; same convention as W_SAVE's save_bail. incl_refuse
        ; likewise must not close: the outer include's channel is
        ; still live while it runs.
        lda     #'?'
        jsr     WriteCharacter            ; console: ?F marker
        lda     #'F'
        jsr     WriteCharacter
        stz     INCFLAG
        jmp     NEXT
incl_refuse:
        lda     #'?'
        jsr     WriteCharacter            ; nested INCLUDE: ?F marker
        lda     #'F'
        jsr     WriteCharacter
        jmp     NEXT                      ; keep INCFLAG: the outer
                                          ; include is still running
incl_trunc:
        ; EOF with STATE <> 0: the file ended inside a colon
        ; definition. Roll the half-built word out of the
        ; dictionary (DP/LAST back to the entry values), clear
        ; STATE so compile mode cannot leak into the REPL, and
        ; report ?E -- the same "partial input never survives"
        ; rule as the over-long-line skip above.
        lda     INCDPL
        sta     DPL
        lda     INCDSH
        sta     DPH
        lda     INCLPL
        sta     LASTL
        lda     INCLSH
        sta     LASTH
        stz     STATE
        stz     COMPFLG                   ; the rolled-back definition is
                                          ; no longer open
        ldy     #0
        lda     #'?'
        jsr     WriteCharacter            ; console: ?E marker
        lda     #'E'
        jsr     DEBUG_EMIT
        lda     INCSVL                    ; restore the caller's thread
        sta     IPL                       ; pointer, as in incl_done
        lda     INCSVH
        sta     IPH
        jmp     NEXT

;***************************************************************
; FILES ( -- ): interactive two-pane file browser over the
; storage directory (kernel group 3, directory enumeration
; 3,17/3,18/3,19). Left pane: the file listing; right pane: a
; preview of the selected file's text (read into INCRED, same
; $3C00 cap as INCLUDE). Keys:
;   UP / DOWN (or K / J)  move the selection (preview reloads)
;   PGUP / PGDN            scroll the preview
;   HOME / END             first / last entry
;   ENTER / I              INCLUDE the selected file
;   L                      LOAD the selected file
;   Q                      quit back to the REPL
; Directories are listed (marked '/') but have no preview and
; cannot be included/loaded -- the browser works on the current
; storage directory only and never changes it. INCLUDE/LOAD are
; reused by building a synthetic "INCLUDE name" / "LOAD name"
; line in the TIB and running it through EXEC_LINE, so all of
; INCLUDE's nest-guard / rollback / error behaviour applies.
; The key poll is a native loop (like the editor's GETKEY), so
; background tasks do not run while browsing.
;***************************************************************

W_FILES:
        jsr     FB_MAIN
        jmp     NEXT

; FB_MAIN: rts-style entry. Query the screen size, scan the
; directory, draw, then poll keys until Q.
FB_MAIN:
        lda     #FN_CON_SIZE
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_ERROR
        bne     fb_defsize
        lda     API_PARAMS+0
        cmp     #20
        bcc     fb_defsize
        cmp     #81
        bcs     fb_defsize
        sta     FBWIDTH
        lda     API_PARAMS+1
        cmp     #5
        bcc     fb_defsize
        sta     FBHEIGHT
        bra     fb_sizeset
fb_defsize:
        lda     #53
        sta     FBWIDTH
        lda     #30
        sta     FBHEIGHT
fb_sizeset:
        lda     FBWIDTH
        lsr     a
        sta     FBLW                       ; divider column
        lda     FBWIDTH
        sec
        sbc     FBLW
        dec     a
        sta     FBPVW                      ; preview width
        lda     FBHEIGHT
        sec
        sbc     #2
        sta     FB_VIS                     ; content rows
        jsr     FB_SCAN
        stz     FBSEL
        stz     FBTOP
        stz     FBPV
        stz     FBLOADED
        jsr     FB_DRAW
fb_keyloop:
        jsr     FB_POLL
        cmp     #0                         ; FB_POLL's delay loop ends
        beq     fb_keyloop                 ; in DEX (X=0 -> Z=1), so the
                                           ; flags it returns are useless:
                                           ; re-test A explicitly. No key yet
        cmp     #$17                       ; UP
        beq     fb_t_up
        cmp     #$13                       ; DOWN
        beq     fb_t_dn
        cmp     #'j'
        beq     fb_t_dn
        cmp     #'J'
        beq     fb_t_dn
        cmp     #'k'
        beq     fb_t_up
        cmp     #'K'
        beq     fb_t_up
        cmp     #$12                       ; PGUP
        beq     fb_t_pup
        cmp     #$06                       ; PGDN
        beq     fb_t_pdn
        cmp     #$14                       ; HOME
        beq     fb_t_home
        cmp     #$07                       ; END
        beq     fb_t_end
        cmp     #$0D                       ; ENTER: INCLUDE
        beq     fb_t_inc
        cmp     #'i'
        beq     fb_t_inc
        cmp     #'I'
        beq     fb_t_inc
        cmp     #'l'
        beq     fb_t_load
        cmp     #'L'
        beq     fb_t_load
        cmp     #'q'
        beq     fb_t_quit
        cmp     #'Q'
        beq     fb_t_quit
        jmp     fb_keyloop
; trampolines: the handlers sit past branch range from the dispatch
fb_t_up:   jmp     fb_up
fb_t_dn:   jmp     fb_dn
fb_t_pup:  jmp     fb_pup
fb_t_pdn:  jmp     fb_pdn
fb_t_home: jmp     fb_home
fb_t_end:  jmp     fb_end
fb_t_inc:  jmp     fb_inc
fb_t_load: jmp     fb_load
fb_t_quit: jmp     fb_quit
fb_t_loop: jmp     fb_keyloop
fb_up:
        lda     FBSEL
        beq     fb_t_loop                  ; already at top
        dec     FBSEL
        stz     FBPV
        stz     FBLOADED
        lda     FBSEL
        cmp     FBTOP
        bcs     fb_up_draw                 ; sel >= top: window ok
        sta     FBTOP
fb_up_draw:
        jsr     FB_DRAW
        jmp     fb_keyloop
fb_dn:
        clc
        lda     FBSEL
        adc     #1
        cmp     FBCOUNT
        bcs     fb_t_loop                  ; already at last entry
        inc     FBSEL
        stz     FBPV
        stz     FBLOADED
        lda     FBSEL
        cmp     FB_VIS
        bcc     fb_dn_draw                 ; sel still in first window:
                                           ; top must NOT be set from a
                                           ; sel-VIS underflow (that
                                           ; blanked the whole list)
        sec
        lda     FBSEL
        sbc     FB_VIS
        inc     a                          ; top needed if sel is past window
        sta     FB_TMP
        lda     FBTOP
        cmp     FB_TMP
        bcs     fb_dn_draw                 ; top >= needed: window ok
        lda     FB_TMP
        sta     FBTOP
fb_dn_draw:
        jsr     FB_DRAW
        jmp     fb_keyloop
fb_pup:
        lda     FBPV
        beq     fb_t_loop
        dec     FBPV
        jsr     FB_DRAW
        jmp     fb_keyloop
fb_pdn:
        inc     FBPV
        jsr     FB_DRAW
        jmp     fb_keyloop
fb_home:
        stz     FBSEL
        stz     FBTOP
        stz     FBPV
        stz     FBLOADED
        jsr     FB_DRAW
        jmp     fb_keyloop
fb_end:
        lda     FBCOUNT
        beq     fb_end_t
        bra     fb_end_main
fb_end_t: jmp     fb_keyloop
fb_end_main:
        dec     a
        sta     FBSEL
        stz     FBPV
        stz     FBLOADED
        lda     FBSEL
        cmp     FB_VIS
        bcc     fb_end_draw                ; last entry still in first
                                           ; window: no underflow top
        sec
        lda     FBSEL
        sbc     FB_VIS
        inc     a                          ; top needed
        sta     FB_TMP
        lda     FBTOP
        cmp     FB_TMP
        bcs     fb_end_draw                ; top >= needed: window ok
        lda     FB_TMP
        sta     FBTOP
fb_end_draw:
        jsr     FB_DRAW
        jmp     fb_keyloop
fb_inc:
        lda     #0
        jsr     FB_ACTION
        jmp     fb_keyloop
fb_load:
        lda     #1
        jsr     FB_ACTION
        jmp     fb_keyloop
fb_quit:
        lda     #7
        sta     API_PARAMS+0
        stz     API_PARAMS+1
        lda     #FN_CON_FB
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     #FN_CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; FB_POLL: A = next key code, 0 when the queue is empty.
FB_POLL:
        stz     API_PARAMS
        lda     #FN_CON_KEY
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        ldx     #200                       ; brief pause between polls
fb_poll_wait:
        dex
        bne     fb_poll_wait
        lda     API_PARAMS                 ; reload after the delay loop:
        rts                                ; DEX left Z=1 (X=0), so flags
                                           ; must be re-established from A

; FB_ACTION: A = 0 (INCLUDE) or 1 (LOAD). Builds a synthetic
; "INCLUDE name" / "LOAD name" line in the TIB and runs it
; through EXEC_LINE, then redraws. Refused for empty listings,
; directories and while compiling.
FB_ACTION:
        sta     FB_ACT
        lda     FBCOUNT
        beq     fb_act_t1
        lda     STATE
        bne     fb_act_t1
        bra     fb_act_main
fb_act_t1: jmp     fb_act_done
fb_act_main:
        lda     FBSEL
        jsr     FB_ENTRY_PTR               ; SCRPTL/H = record
        ldy     #35
        lda     (SCRPTL),Y
        and     #1
        bne     fb_act_t1                  ; directory
        lda     FB_ACT
        bne     fb_act_load
        lda     #<FB_INC_STR
        sta     SCR1
        lda     #>FB_INC_STR
        sta     SCR2
        bra     fb_act_verb
fb_act_load:
        lda     #<FB_LOAD_STR
        sta     SCR1
        lda     #>FB_LOAD_STR
        sta     SCR2
fb_act_verb:
        ldx     #1                         ; TIB position
        ldy     #0
fb_act_verb_loop:
        lda     (SCR1),Y
        beq     fb_act_name
        sta     TIBBASE,X
        inx
        inc     SCR1
        bne     fb_act_verb_loop
        inc     SCR2
        jmp     fb_act_verb_loop
fb_act_name:
        lda     FBSEL
        jsr     FB_ENTRY_PTR               ; SCRPTL/H = record
        ldy     #0
        lda     (SCRPTL),Y                 ; name length
        sta     FB_TMP
        iny
fb_act_name_loop:
        lda     FB_TMP
        beq     fb_act_run
        lda     (SCRPTL),Y
        sta     TIBBASE,X
        inx
        iny
        dec     FB_TMP
        jmp     fb_act_name_loop
fb_act_run:
        dex
        stx     TIBBASE                    ; TIB[0] = length
        lda     #1
        sta     INOFF
        lda     IPL                        ; save the caller's thread
        sta     FBSVL                      ; pointer: EXEC_LINE resets
        lda     IPH                        ; IPL/IPH to the trampoline
        sta     FBSVH
        jsr     EXEC_LINE
        lda     FBSVL
        sta     IPL
        lda     FBSVH
        sta     IPH
        stz     FBLOADED                   ; INCLUDE used $C000
        stz     FBPV
        jsr     FB_DRAW
fb_act_done:
        rts

; FB_SCAN: enumerate "." into the entry table at FBENT.
; Skips "." / ".."; names capped at 31 chars; max 64 entries.
FB_SCAN:
        stz     FBCOUNT
        lda     #<FBDOT
        sta     API_PARAMS+0
        lda     #>FBDOT
        sta     API_PARAMS+1
        lda     #FN_DIR_OPEN
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     fb_scan_t1                 ; no directory: empty list
        bra     fb_scan_loop
fb_scan_t1: jmp     fb_scan_done
fb_scan_loop:
        lda     FBCOUNT
        cmp     #64
        bcs     fb_scan_t2
        bra     fb_scan_rd
fb_scan_t2: jmp     fb_scan_close
fb_scan_rd:
        lda     #32                        ; buffer capacity: DSPSetStdString
        sta     FBNAMEBUF                  ; caps the returned length at
                                           ; the pre-set length byte
        lda     #<FBNAMEBUF
        sta     API_PARAMS+0
        lda     #>FBNAMEBUF
        sta     API_PARAMS+1
        lda     #FN_DIR_READ
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     fb_scan_close              ; end of directory
        lda     FBNAMEBUF
        beq     fb_scan_loop               ; empty name: skip
        cmp     #1
        beq     fb_scan_dot1
        cmp     #2
        beq     fb_scan_dot2
        bra     fb_scan_store
fb_scan_dot1:
        lda     FBNAMEBUF+1
        cmp     #'.'
        beq     fb_scan_loop
        bra     fb_scan_store
fb_scan_dot2:
        lda     FBNAMEBUF+1
        cmp     #'.'
        bne     fb_scan_store
        lda     FBNAMEBUF+2
        cmp     #'.'
        beq     fb_scan_loop
fb_scan_store:
        lda     FBCOUNT
        jsr     FB_ENTRY_PTR               ; SCRPTL/H = record
        lda     FBNAMEBUF
        cmp     #31
        bcc     fb_scan_lenok
        lda     #31
fb_scan_lenok:
        ldy     #0
        sta     (SCRPTL),Y                 ; length (capped)
        sta     FB_TMP
        ldy     #1
fb_scan_copy:
        lda     FB_TMP
        beq     fb_scan_meta
        lda     FBNAMEBUF,Y
        sta     (SCRPTL),Y
        iny
        dec     FB_TMP
        jmp     fb_scan_copy
fb_scan_meta:
        ldy     #33
        lda     API_PARAMS+2               ; size low
        sta     (SCRPTL),Y
        iny
        lda     API_PARAMS+3               ; size high
        sta     (SCRPTL),Y
        iny
        lda     API_PARAMS+6               ; attrib (bit0 = directory)
        sta     (SCRPTL),Y
        inc     FBCOUNT
        jmp     fb_scan_loop
fb_scan_close:
        lda     #FN_DIR_CLOSE
        jsr     FIO_TRIGGER
fb_scan_done:
        rts

; FB_ENTRY_PTR: A = entry index -> SCRPTL/H = FBENT + A*36.
FB_ENTRY_PTR:
        sta     FB_TMP
        lda     #<FBENT
        sta     SCRPTL
        lda     #>FBENT
        sta     SCRPTH
fb_ep_loop:
        lda     FB_TMP
        beq     fb_ep_done
        clc
        lda     SCRPTL
        adc     #36
        sta     SCRPTL
        lda     SCRPTH
        adc     #0
        sta     SCRPTH
        dec     FB_TMP
        jmp     fb_ep_loop
fb_ep_done:
        rts

; FB_LOADPV: read the selected file into INCRED ($C000),
; FB_ENDL/H = end pointer. Directories / failures leave an
; empty preview. Sets FBLOADED = 1.
FB_LOADPV:
        lda     FBCOUNT
        beq     fb_pv_t1
        lda     FBSEL
        jsr     FB_ENTRY_PTR
        ldy     #35
        lda     (SCRPTL),Y
        and     #1
        bne     fb_pv_t1                   ; directory: no preview
        bra     fb_pv_name0
fb_pv_t1: jmp     fb_pv_empty
fb_pv_name0:
        ldy     #0
        lda     (SCRPTL),Y                 ; name length
        sta     NAMBUF
        sta     FB_TMP
        iny
fb_pv_name:
        lda     FB_TMP
        beq     fb_pv_open
        lda     (SCRPTL),Y
        sta     NAMBUF,Y
        iny
        dec     FB_TMP
        jmp     fb_pv_name
fb_pv_open:
        lda     #0
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     fb_pv_empty                ; open failed: no close
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #FN_FILE_SIZE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     fb_pv_close_empty
        lda     API_PARAMS+3
        ora     API_PARAMS+4
        bne     fb_pv_close_empty          ; size >= $10000
        lda     API_PARAMS+2
        cmp     #>INCCAP
        bcc     fb_pv_read
        bne     fb_pv_close_empty
        lda     API_PARAMS+1
        bne     fb_pv_close_empty          ; size > $3C00
fb_pv_read:
        lda     API_PARAMS+1
        sta     API_PARAMS+3
        lda     API_PARAMS+2
        sta     API_PARAMS+4
        lda     #<INCRED
        sta     API_PARAMS+1
        lda     #>INCRED
        sta     API_PARAMS+2
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     #FN_FILE_READ
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     fb_pv_close_empty
        clc
        lda     #<INCRED
        adc     API_PARAMS+3
        sta     FB_ENDL
        lda     #>INCRED
        adc     API_PARAMS+4
        sta     FB_ENDH
        jsr     F_CLOSE
        lda     #1
        sta     FBLOADED
        stz     FBPV
        rts
fb_pv_close_empty:
        jsr     F_CLOSE
fb_pv_empty:
        lda     #<INCRED
        sta     FB_ENDL
        lda     #>INCRED
        sta     FB_ENDH
        lda     #1
        sta     FBLOADED
        stz     FBPV
        rts

; FB_ATEND: SCRPTL/H vs FB_ENDL/H -> C = 1 if pointer >= end.
FB_ATEND:
        lda     SCRPTH
        cmp     FB_ENDH
        bcc     fb_atend_no
        bne     fb_atend_yes
        lda     SCRPTL
        cmp     FB_ENDL
        bcc     fb_atend_no
fb_atend_yes:
        sec
        rts
fb_atend_no:
        clc
        rts

; FB_POS: A = x, X = y -> cursor position (2,7).
FB_POS:
        sta     API_PARAMS+0
        txa
        sta     API_PARAMS+1
        lda     #FN_CON_POS
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; FB_FB: A = fg, X = bg -> fore/back colour (2,15).
FB_FB:
        sta     API_PARAMS+0
        txa
        sta     API_PARAMS+1
        lda     #FN_CON_FB
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; FB_PAD: A = count -> that many spaces.
FB_PAD:
        sta     FB_TMP
fb_pad_loop:
        lda     FB_TMP
        beq     fb_pad_done
        lda     #' '
        jsr     WriteCharacter
        dec     FB_TMP
        jmp     fb_pad_loop
fb_pad_done:
        rts

; FB_STRW: NUL-terminated string at (SCRPTL), A = max chars.
FB_STRW:
        sta     FB_TMP
        ldy     #0
fb_strw_loop:
        lda     FB_TMP
        beq     fb_strw_done
        lda     (SCRPTL),Y
        beq     fb_strw_done
        jsr     WriteCharacter
        iny
        dec     FB_TMP
        jmp     fb_strw_loop
fb_strw_done:
        rts

; FB_DRAW: clear, header, list pane, preview pane, footer.
FB_DRAW:
        lda     #FN_CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     #7
        sta     API_PARAMS+0
        stz     API_PARAMS+1
        lda     #FN_CON_FB
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     #3
        ldx     #0
        jsr     FB_FB                      ; header: cyan on black
        lda     #0
        ldx     #0
        jsr     FB_POS
        lda     #<FB_HDR
        sta     SCRPTL
        lda     #>FB_HDR
        sta     SCRPTH
        lda     #255
        jsr     FB_STRW
        lda     FBLW
        clc
        adc     #1
        sta     FB_TMP
        lda     FB_TMP
        ldx     #0
        jsr     FB_POS
        lda     #<FB_PREV_HDR
        sta     SCRPTL
        lda     #>FB_PREV_HDR
        sta     SCRPTH
        lda     #255
        jsr     FB_STRW
        jsr     FB_DRAW_LIST
        lda     FBLOADED
        bne     fb_draw_go
        jsr     FB_LOADPV
fb_draw_go:
        jsr     FB_DRAW_PREV
        lda     #7
        ldx     #0
        jsr     FB_FB                      ; footer: white on black
        lda     FBHEIGHT
        sec
        sbc     #1
        tax
        lda     #0
        jsr     FB_POS
        lda     #<FB_HELP
        sta     SCRPTL
        lda     #>FB_HELP
        sta     SCRPTH
        lda     FBWIDTH
        jsr     FB_STRW
        rts

; FB_DRAW_LIST: rows 1..HEIGHT-2, selected row inverted.
FB_DRAW_LIST:
        lda     FBCOUNT
        bne     fb_list_rows
        lda     #0
        ldx     #1
        jsr     FB_POS
        lda     #<FB_NOFILES
        sta     SCRPTL
        lda     #>FB_NOFILES
        sta     SCRPTH
        lda     #255
        jsr     FB_STRW
        rts
fb_list_rows:
        lda     FBTOP
        sta     FB_I
        lda     #1
        sta     FB_R
fb_list_row:
        lda     FB_I
        cmp     FBCOUNT
        bcs     fb_list_t1                 ; past the last entry
        lda     FBHEIGHT
        sec
        sbc     #2
        cmp     FB_R
        bcc     fb_list_t1                 ; past the content rows
        bra     fb_list_body0
fb_list_t1: jmp     fb_list_done
fb_list_body0:
        lda     FB_I
        cmp     FBSEL
        bne     fb_list_norm
        lda     #0
        ldx     #7
        jsr     FB_FB                      ; selected: black on white
        bra     fb_list_body
fb_list_norm:
        lda     #7
        ldx     #0
        jsr     FB_FB
fb_list_body:
        lda     #0
        ldx     FB_R
        jsr     FB_POS
        lda     FB_I
        cmp     FBSEL
        bne     fb_list_sp
        lda     #'>'
        bra     fb_list_mk
fb_list_sp:
        lda     #' '
fb_list_mk:
        jsr     WriteCharacter
        lda     FB_I
        jsr     FB_ENTRY_PTR
        ldy     #0
        lda     (SCRPTL),Y                 ; name length
        sta     FB_CNT
        lda     FBLW
        sec
        sbc     #2
        sta     FB_TMP                     ; room for the name
        ldy     #1
fb_list_name:
        lda     FB_CNT
        beq     fb_list_slash
        lda     FB_TMP
        beq     fb_list_slash
        lda     (SCRPTL),Y
        jsr     WriteCharacter
        iny
        dec     FB_CNT
        dec     FB_TMP
        jmp     fb_list_name
fb_list_slash:
        ldy     #35
        lda     (SCRPTL),Y
        and     #1
        beq     fb_list_pad
        lda     FB_TMP
        beq     fb_list_pad                ; no room for the slash
        lda     #'/'
        jsr     WriteCharacter
        dec     FB_TMP
fb_list_pad:
        lda     FB_TMP
        jsr     FB_PAD                     ; erase the rest of the row
        lda     FBLW
        ldx     FB_R
        jsr     FB_POS
        lda     #'|'
        jsr     WriteCharacter
        inc     FB_I
        inc     FB_R
        jmp     fb_list_row
fb_list_done:
        rts

; FB_DRAW_PREV: title row 1 (selected name), content rows
; 2..HEIGHT-2 starting at preview line FBPV.
FB_DRAW_PREV:
        lda     FBCOUNT
        beq     fb_prev_t1
        bra     fb_prev_main
fb_prev_t1: jmp     fb_prev_empty
fb_prev_main:
        lda     FBSEL
        jsr     FB_ENTRY_PTR
        lda     #3
        ldx     #0
        jsr     FB_FB                      ; title: cyan on black
        lda     FBLW
        clc
        adc     #1
        sta     FB_TMP
        lda     FB_TMP
        ldx     #1
        jsr     FB_POS
        ldy     #0
        lda     (SCRPTL),Y                 ; name length
        sta     FB_CNT
        lda     FBPVW
        sta     FB_TMP                     ; room for the title
        ldy     #1
fb_prev_title:
        lda     FB_CNT
        beq     fb_prev_title_end
        lda     FB_TMP
        beq     fb_prev_title_end
        lda     (SCRPTL),Y
        jsr     WriteCharacter
        iny
        dec     FB_CNT
        dec     FB_TMP
        jmp     fb_prev_title
fb_prev_title_end:
        ldy     #35
        lda     (SCRPTL),Y
        and     #1
        beq     fb_prev_title_pad
        lda     FB_TMP
        beq     fb_prev_title_pad
        lda     #'/'
        jsr     WriteCharacter
        dec     FB_TMP
fb_prev_title_pad:
        lda     FB_TMP
        jsr     FB_PAD
        ldy     #35
        lda     (SCRPTL),Y
        and     #1
        bne     fb_prev_t2                 ; directory: blank content
        bra     fb_prev_skip0
fb_prev_t2: jmp     fb_prev_blankall
fb_prev_skip0:
        ; skip FBPV lines from the start of the preview buffer
        lda     #<INCRED
        sta     SCRPTL
        lda     #>INCRED
        sta     SCRPTH
        lda     FBPV
        sta     FB_CNT                     ; lines to skip
fb_prev_skip:
        lda     FB_CNT
        beq     fb_prev_rows
        jsr     FB_ATEND
        bcs     fb_prev_rows               ; at end: rows stay blank
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #$0D
        beq     fb_prev_skip_cr
        cmp     #$0A
        beq     fb_prev_skip_lf
        inc     SCRPTL
        bne     fb_prev_skip
        inc     SCRPTH
        jmp     fb_prev_skip
fb_prev_skip_cr:
        inc     SCRPTL
        bne     fb_prev_skip_cr2
        inc     SCRPTH
fb_prev_skip_cr2:
        jsr     FB_ATEND
        bcs     fb_prev_skip_done
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #$0A
        bne     fb_prev_skip_done
        inc     SCRPTL
        bne     fb_prev_skip_done
        inc     SCRPTH
fb_prev_skip_done:
        dec     FB_CNT
        jmp     fb_prev_skip
fb_prev_skip_lf:
        inc     SCRPTL
        bne     fb_prev_skip_lf2
        inc     SCRPTH
fb_prev_skip_lf2:
        dec     FB_CNT
        jmp     fb_prev_skip
fb_prev_rows:
        lda     #2
        sta     FB_R
fb_prev_row:
        lda     FBHEIGHT
        sec
        sbc     #2
        cmp     FB_R
        bcc     fb_prev_t3                 ; past the content rows
        bra     fb_prev_row0
fb_prev_t3: jmp     fb_prev_done
fb_prev_row0:
        lda     #7
        ldx     #0
        jsr     FB_FB                      ; content: white on black
        lda     FBLW
        clc
        adc     #1
        sta     FB_TMP
        lda     FB_TMP
        ldx     FB_R
        jsr     FB_POS
        jsr     FB_ATEND
        bcs     fb_prev_t4
        bra     fb_prev_char0
fb_prev_t4: jmp     fb_prev_blankrow
fb_prev_char0:
        lda     FBPVW
        sta     FB_TMP                     ; remaining width
fb_prev_char:
        lda     FB_TMP
        beq     fb_prev_skiprest
        jsr     FB_ATEND
        bcs     fb_prev_pad
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #$0D
        beq     fb_prev_eol
        cmp     #$0A
        beq     fb_prev_eol
        jsr     WriteCharacter
        dec     FB_TMP
        inc     SCRPTL
        bne     fb_prev_char
        inc     SCRPTH
        jmp     fb_prev_char
fb_prev_skiprest:
        jsr     FB_ATEND
        bcs     fb_prev_pad
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #$0D
        beq     fb_prev_eol
        cmp     #$0A
        beq     fb_prev_eol
        inc     SCRPTL
        bne     fb_prev_skiprest
        inc     SCRPTH
        jmp     fb_prev_skiprest
fb_prev_eol:
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #$0D
        bne     fb_prev_eol_lf
        inc     SCRPTL
        bne     fb_prev_eol_cr2
        inc     SCRPTH
fb_prev_eol_cr2:
        jsr     FB_ATEND
        bcs     fb_prev_nextrow
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #$0A
        bne     fb_prev_nextrow
        inc     SCRPTL
        bne     fb_prev_nextrow
        inc     SCRPTH
        jmp     fb_prev_nextrow
fb_prev_eol_lf:
        inc     SCRPTL
        bne     fb_prev_nextrow
        inc     SCRPTH
fb_prev_nextrow:
        lda     FB_TMP
        jsr     FB_PAD
        inc     FB_R
        jmp     fb_prev_row
fb_prev_pad:
        lda     FB_TMP
        jsr     FB_PAD
        inc     FB_R
        jmp     fb_prev_row
fb_prev_blankrow:
        lda     FBPVW
        jsr     FB_PAD
        inc     FB_R
        jmp     fb_prev_row
fb_prev_blankall:
        lda     #2
        sta     FB_R
fb_prev_blank_loop:
        lda     FBHEIGHT
        sec
        sbc     #2
        cmp     FB_R
        bcc     fb_prev_done
        lda     #7
        ldx     #0
        jsr     FB_FB
        lda     FBLW
        clc
        adc     #1
        sta     FB_TMP
        lda     FB_TMP
        ldx     FB_R
        jsr     FB_POS
        lda     FBPVW
        jsr     FB_PAD
        inc     FB_R
        jmp     fb_prev_blank_loop
fb_prev_empty:
        lda     FBLW
        clc
        adc     #1
        sta     FB_TMP
        lda     FB_TMP
        ldx     #1
        jsr     FB_POS
        lda     #<FB_NOFILES
        sta     SCRPTL
        lda     #>FB_NOFILES
        sta     SCRPTH
        lda     #255
        jsr     FB_STRW
fb_prev_done:
        rts

; Browser strings (production image; NUL-terminated).
FB_HDR:
        .text "FILES"
        .byte 0
FB_PREV_HDR:
        .text "PREVIEW"
        .byte 0
FB_NOFILES:
        .text "(no files)"
        .byte 0
FB_HELP:
        .text "UP/DN move PGUP/PGDN scroll ENTER inc L load Q quit"
        .byte 0
FB_INC_STR:
        .text "INCLUDE "
        .byte 0
FB_LOAD_STR:
        .text "LOAD "
        .byte 0
FBDOT:
        .byte 1
        .byte '.'

;***************************************************************
; Screen editor (API group 13) -- the word EDIT.
;
; EDIT opens the kernel's multi-line editor over a source buffer
; kept at EDTXTBASE (lines stored back-to-back as [len][chars...]).
; The editor is a callback state machine: it asks the host for the
; line count, each line's text and keystrokes, and reports edited /
; inserted / deleted lines back. ESC exits the editor; the lines it
; collected are then interpreted (run) in order.
;***************************************************************

; W_EDIT ( -- ): run the editor over a fresh buffer, then run it.
W_EDIT:
        lda     IPL                       ; save the caller's thread
        sta     EDSVL                     ; pointer: ED_RUN's EXEC_LINE
        lda     IPH                       ; runs reset IPL/IPH to the
        sta     EDSVH                     ; trampoline (see INCSVL)
        lda     #1                        ; one empty line to start
        sta     EDLCNT
        lda     #0                        ; EDLCNT is 16-bit: high byte = 0
        sta     EDLCNT+1                  ; (was storing 1 -> count $0101 = 257)
        lda     #<EDTXTBASE+1             ; store end = past line 1
        sta     EDTXTEND
        lda     #>EDTXTBASE+1
        sta     EDTXTEND+1
        lda     #0
        sta     EDTXTBASE                 ; line 1: length 0
        lda     #<EDSTATBUF               ; status-bar text for the editor
        sta     API_PARAMS+0
        lda     #>EDSTATBUF
        sta     API_PARAMS+1
        lda     #FN_ED_INIT
        jsr     ED_TRIGGER                ; 13,1 -> EX_INITIALISE
ed_loop:
        lda     API_PARAMS+0              ; callback code in param 0
        beq     ed_exit                   ; 0 = EX_EXIT
        asl     a                         ; *2 -> jump-table index
        tax
        lda     EDCBV,X
        sta     JSRPL
        lda     EDCBV+1,X
        sta     JSRPH
        jsr     EXEC_INDIRECT             ; service the callback
        lda     #FN_ED_CONT               ; re-enter the editor (13,2); it
        jsr     ED_TRIGGER                ; computes the next callback
        jmp     ed_loop
ed_exit:
        jsr     ED_RUN                    ; interpret the collected lines
        lda     EDSVL                     ; restore the caller's thread
        sta     IPL                       ; pointer (ED_RUN's EXEC_LINE
        lda     EDSVH                     ; runs reset it; see INCSVL)
        sta     IPH
        jmp     NEXT

; ED_TRIGGER: A = function number; API_PARAMS already set. Sends it
; to the editor group and waits for the (synchronous) handler.
ED_TRIGGER:
        sta     API_FUNCTION
        lda     #GRP_EDITOR
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; --- editor callbacks (jump-table entries 0..6) ---

ED_NOP:                                   ; entry 0: unused (re-loop)
        rts

ED_INITIALISE:                            ; entry 1: report line count
        lda     EDLCNT
        sta     API_PARAMS+0
        lda     EDLCNT+1
        sta     API_PARAMS+1
        rts

ED_GETLINE:                               ; entry 2: supply line N
        lda     API_PARAMS+1
        sta     EDLINENO
        lda     API_PARAMS+2
        sta     EDLINENO+1
        jsr     ED_FINDLINE              ; EDTXTPT -> line N (or past end)
        lda     EDFOUND
        bne     egl_blank                ; no such line: hand back empty
        ldy     #0
        lda     (EDTXTPT),Y              ; length
        sta     EDLINEBUF
        sta     EDLEN
        beq     egl_ptr                 ; length 0: nothing to copy
        ldy     #1                      ; source index (chars at [1..])
        ldx     #0                      ; dest index (EDLINEBUF[1+X])
egl_cloop:
        cpx     EDLEN
        beq     egl_ptr
        lda     (EDTXTPT),Y
        sta     EDLINEBUF+1,X
        iny
        inx
        jmp     egl_cloop
egl_blank:
        lda     #0
        sta     EDLINEBUF
egl_ptr:
        lda     #<EDLINEBUF             ; give the editor the buffer addr
        sta     API_PARAMS+0
        lda     #>EDLINEBUF
        sta     API_PARAMS+1
        rts

ED_GETKEY:                                ; entry 3: supply a keystroke
        lda     #FN_CON_KEY              ; group 2, function 1: read key
        sta     API_FUNCTION             ; (non-blocking; 0 when none)
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage              ; key already lands in param 0
        lda     API_PARAMS+0
        cmp     #CC_ENTER                ; SHIFT+ENTER = run the buffer:
        bne     egk_done                 ; hand every other key (and 0 =
                                         ; no key yet) through untouched
        lda     #FN_SYS_KEYMOD           ; 1,2: modifiers. FUNCTION and
        sta     API_FUNCTION             ; PARAMS go in BEFORE the
        lda     #0                       ; COMMAND write (the emulator
        sta     API_PARAMS+0             ; dispatches on it); key code 0
        lda     #GRP_SYSTEM              ; = don't care, we only want
        sta     API_COMMAND              ; the modifiers byte
        jsr     WaitMessage
        lda     API_PARAMS+1             ; the kernel sampled the mods at
        and     #KEY_SHIFT               ; key-down; both calls run in
        beq     egk_done                 ; the same frame, long before
        lda     #CC_ESC                  ; key-up clears them -- a quick
        sta     API_PARAMS+0             ; tap is safe. CC_ESC makes the
egk_done:                                ; editor commit the line, clear
        rts                              ; the screen, return EX_EXIT ->
                                         ; ed_exit runs the whole buffer

ED_PUTLINE:                               ; entry 4: line N was edited
        lda     API_PARAMS+1
        sta     EDLINENO
        lda     API_PARAMS+2
        sta     EDLINENO+1
        lda     EDLINEBUF
        sta     EDLEN                    ; new length
        lda     EDLINENO
        cmp     EDLCNT
        bcc     epl_replace              ; N <  count: replace in place
        beq     epl_replace              ; N == count: replace in place
        ; N > count: append the new line at the end (fall-through)
epl_append:
        lda     EDTXTEND
        sta     EDTXTPT
        lda     EDTXTEND+1
        sta     EDTXTPT+1
        jsr     ED_WLINE
        ; EDTXTEND += EDLEN + 1  (the line is [len][chars])
        clc
        lda     EDLEN
        adc     #1
        sta     SCR1
        lda     #0
        adc     #0
        sta     SCR2
        clc
        lda     EDTXTEND
        adc     SCR1
        sta     EDTXTEND
        lda     EDTXTEND+1
        adc     SCR2
        sta     EDTXTEND+1
        inc     EDLCNT
        bne     epl_ap2
        inc     EDLCNT+1
epl_ap2:
        rts
epl_replace:
        jsr     ED_FINDLINE              ; EDTXTPT -> line N
        ldy     #0
        lda     (EDTXTPT),Y
        sta     EDIDX                    ; oldlen
        sec
        lda     EDLEN
        sbc     EDIDX                    ; delta = newlen - oldlen
        beq     epl_overwrite            ; same length: rewrite in place
        sta     EDFOUND                  ; keep the signed delta
        ; tail source = EDTXTPT + oldlen + 1
        lda     EDTXTPT
        clc
        adc     EDIDX
        adc     #1
        sta     EDSRC
        lda     EDTXTPT+1
        adc     #0
        sta     EDSRC+1
        ; tail count = EDTXTEND - EDSRC
        sec
        lda     EDTXTEND
        sbc     EDSRC
        sta     EDCNT
        lda     EDTXTEND+1
        sbc     EDSRC+1
        sta     EDCNT+1
        ; skip the move only when the FULL 16-bit count is zero
        lda     EDCNT
        ora     EDCNT+1
        beq     epl_write
        ; tail destination = EDSRC + delta (delta sign-extended)
        lda     EDFOUND
        sta     SCR1                     ; delta low
        lda     EDFOUND
        bpl     epl_dpos
        lda     #$FF
        bra     epl_dsign
epl_dpos:
        lda     #0
epl_dsign:
        sta     SCR2                     ; delta high (sign)
        clc
        lda     EDSRC
        adc     SCR1
        sta     EDDST
        lda     EDSRC+1
        adc     SCR2
        sta     EDDST+1
        lda     EDFOUND
        bpl     epl_moveup               ; delta >= 0: tail moves up
        jsr     ED_MOVEUP                ; delta < 0: move down (forwards)
        bra     epl_write
epl_moveup:
        jsr     ED_MOVDN                 ; delta > 0: move up (backwards)
epl_write:
        jsr     ED_WLINE                 ; [EDLEN][chars] -> (EDTXTPT)
        ; EDTXTEND += (EDLEN - EDIDX): subtract old, add new
        sec
        lda     EDTXTEND
        sbc     EDIDX
        sta     SCR1
        lda     EDTXTEND+1
        bcs     epl_h1
        dec     A
epl_h1:
        sta     SCR2
        clc
        lda     SCR1
        adc     EDLEN
        sta     EDTXTEND
        lda     SCR2
        adc     #0
        sta     EDTXTEND+1
        rts
epl_overwrite:
        jsr     ED_WLINE                 ; same length: just rewrite
        rts

ED_INSERTLINE:                            ; entry 5: blank line at N
        lda     API_PARAMS+1
        sta     EDLINENO
        lda     API_PARAMS+2
        sta     EDLINENO+1
        lda     EDLINENO
        cmp     EDLCNT
        bcc     eil_find                 ; N <  count: insert at N
        beq     eil_find                 ; N == count: insert at N
        bra     eil_append               ; N >  count: append a blank
eil_find:
        jsr     ED_FINDLINE              ; EDTXTPT -> line N
        bra     eil_shift
eil_append:
        lda     EDTXTEND                 ; append: no tail to move
        sta     EDTXTPT
        lda     EDTXTEND+1
        sta     EDTXTPT+1
        lda     #0
        tay
        sta     (EDTXTPT),Y              ; blank line: length 0
        inc     EDLCNT
        bne     eil_a1
        inc     EDLCNT+1
eil_a1:
        lda     EDTXTEND
        clc
        adc     #1
        sta     EDTXTEND
        bcc     eil_a2
        inc     EDTXTEND+1
eil_a2:
        rts
eil_shift:
        ; move [EDTXTPT, EDTXTEND) up one byte to make room for the
        ; blank line's length byte at EDTXTPT
        lda     EDTXTPT
        sta     EDSRC                    ; source = old line N .. tail
        lda     EDTXTPT+1
        sta     EDSRC+1
        clc
        lda     EDTXTPT
        adc     #1
        sta     EDDST                    ; dest = one byte higher
        lda     EDTXTPT+1
        adc     #0
        sta     EDDST+1
        sec
        lda     EDTXTEND
        sbc     EDTXTPT
        sta     EDCNT                    ; count = tail bytes
        lda     EDTXTEND+1
        sbc     EDTXTPT+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     eil_zero                 ; empty tail: nothing to move
        jsr     ED_MOVDN                 ; dest > src: move up
eil_zero:
        lda     #0
        tay
        sta     (EDTXTPT),Y              ; new line: length 0
        inc     EDLCNT
        bne     eil_i1
        inc     EDLCNT+1
eil_i1:
        lda     EDTXTEND
        clc
        adc     #1
        sta     EDTXTEND
        bcc     eil_i2
        inc     EDTXTEND+1
eil_i2:
        rts

ED_DELETELINE:                            ; entry 6: delete line N
        lda     API_PARAMS+1
        sta     EDLINENO
        lda     API_PARAMS+2
        sta     EDLINENO+1
        jsr     ED_FINDLINE              ; EDTXTPT -> line N (or past end)
        lda     EDFOUND
        bne     edl_rts                  ; nothing to delete
        ; bytes to remove = 1 + length of line N
        ldy     #0
        lda     (EDTXTPT),Y
        clc
        adc     #1
        sta     EDIDX                    ; bytes to remove
        ; tail source = EDTXTPT + EDIDX
        lda     EDTXTPT
        clc
        adc     EDIDX
        sta     EDSRC
        lda     EDTXTPT+1
        adc     #0
        sta     EDSRC+1
        ; tail count = EDTXTEND - EDSRC
        sec
        lda     EDTXTEND
        sbc     EDSRC
        sta     EDCNT
        lda     EDTXTEND+1
        sbc     EDSRC+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     edl_zero                 ; empty tail: nothing to shift
        lda     EDTXTPT                  ; destination = EDTXTPT (move down)
        sta     EDDST
        lda     EDTXTPT+1
        sta     EDDST+1
        jsr     ED_MOVEUP
edl_zero:
        ; EDTXTEND -= EDIDX
        sec
        lda     EDTXTEND
        sbc     EDIDX
        sta     EDTXTEND
        lda     EDTXTEND+1
        bcs     edl_h1
        dec     A
edl_h1:
        sta     EDTXTEND+1
        ; EDLCNT-- (the editor may keep a phantom blank last line; that
        ; is harmless -- GETLINE past the end simply returns empty)
        dec     EDLCNT
        bne     edl_done
        dec     EDLCNT+1
edl_done:
        rts
edl_rts:
        rts

;***************************************************************
; Editor helpers
;***************************************************************

; ED_FINDLINE: EDTXTPT := address of line EDLINENO (1-based). If
; EDLINENO > EDLCNT the pointer is left past the last line and
; EDFOUND=1; otherwise EDFOUND=0. Clobbers A, X, Y.
ED_FINDLINE:
        lda     #<EDTXTBASE
        sta     EDTXTPT
        lda     #>EDTXTBASE
        sta     EDTXTPT+1
        ldx     #1                       ; current line number
efl_loop:
        cpx     EDLINENO
        beq     efl_found
        cpx     EDLCNT
        beq     efl_past                 ; X == count, not the line
        ldy     #0
        lda     (EDTXTPT),Y              ; length of line X
        clc
        adc     #1
        sta     EDCNT                    ; skip = 1 + len (low)
        lda     #0
        adc     #0
        sta     EDCNT+1                  ; skip (high) = carry
        clc
        lda     EDTXTPT
        adc     EDCNT
        sta     EDTXTPT
        lda     EDTXTPT+1
        adc     EDCNT+1
        sta     EDTXTPT+1
        inx
        jmp     efl_loop
efl_found:
        lda     #0
        sta     EDFOUND
        rts
efl_past:
        lda     #1
        sta     EDFOUND
        rts

; ED_MOVDN: move EDCNT (16-bit) bytes from (EDSRC) to (EDDST) where
; the destination is ABOVE the source; copies backwards so the moving
; block is not corrupted. Clobbers A, X, Y.
ED_MOVDN:
        lda     EDCNT
        ora     EDCNT+1
        beq     emdn_done                ; nothing to move
        lda     EDSRC                    ; point both one past the last
        clc                             ; byte: full 16-bit add of EDCNT
        adc     EDCNT
        sta     EDSRC
        lda     EDSRC+1
        adc     EDCNT+1                  ; + carry from the low-byte add
        sta     EDSRC+1
        lda     EDDST
        clc
        adc     EDCNT
        sta     EDDST
        lda     EDDST+1
        adc     EDCNT+1
        sta     EDDST+1
emdn_loop:
        lda     EDSRC                    ; step both down to the current byte
        sec
        sbc     #1
        sta     EDSRC
        bcs     emdn_s2
        dec     EDSRC+1
emdn_s2:
        lda     EDDST
        sec
        sbc     #1
        sta     EDDST
        bcs     emdn_d2
        dec     EDDST+1
emdn_d2:
        ldy     #0
        lda     (EDSRC),Y
        sta     (EDDST),Y
        sec                              ; EDCNT-- (16-bit countdown)
        lda     EDCNT
        sbc     #1
        sta     EDCNT
        lda     EDCNT+1
        bcs     emdn_nb
        dec     A
        sta     EDCNT+1
emdn_nb:
        lda     EDCNT
        ora     EDCNT+1
        bne     emdn_loop
emdn_done:
        rts

; ED_MOVEUP: move EDCNT (16-bit) bytes from (EDSRC) to (EDDST) where
; the destination is BELOW the source; copies forwards. Clobbers A, X, Y.
ED_MOVEUP:
        lda     EDCNT
        ora     EDCNT+1
        beq     emup_done
emup_loop:
        ldy     #0
        lda     (EDSRC),Y
        sta     (EDDST),Y
        inc     EDSRC                    ; step both up
        bne     emup_s1
        inc     EDSRC+1
emup_s1:
        inc     EDDST
        bne     emup_d1
        inc     EDDST+1
emup_d1:
        sec                              ; EDCNT-- (16-bit countdown)
        lda     EDCNT
        sbc     #1
        sta     EDCNT
        lda     EDCNT+1
        bcs     emup_nb
        dec     A
        sta     EDCNT+1
emup_nb:
        lda     EDCNT
        ora     EDCNT+1
        bne     emup_loop
emup_done:
        rts

; ED_WLINE: write EDLINEBUF as [EDLEN][chars...] to (EDTXTPT).
; Clobbers A, X, Y.
ED_WLINE:
        ldy     #0
        lda     EDLEN
        sta     (EDTXTPT),Y
        ldy     #1
        ldx     #0
ewl_loop:
        cpx     EDLEN
        beq     ewl_done
        lda     EDLINEBUF+1,X
        sta     (EDTXTPT),Y
        iny
        inx
        jmp     ewl_loop
ewl_done:
        rts

;***************************************************************
; ED_RUN: interpret every line in the text store, in order. Each
; line is copied into the TIB (no prompt, so INOFF=1) and run by
; EXEC_LINE. A bad word inside a line is reported by EXEC_LINE and
; does not stop the rest of the program.
;***************************************************************
ED_RUN:
        lda     #0
        sta     STATE                    ; never start in compile mode
        lda     #1
        sta     EDIDX                    ; line counter (1-based)
edr_loop:
        lda     EDIDX                    ; ED_FINDLINE reads EDLINENO, not EDIDX
        sta     EDLINENO
        lda     #0
        sta     EDLINENO+1
        lda     EDIDX
        cmp     EDLCNT
        beq     edr_run                  ; last line (EDIDX == count): run it
        bcs     edr_done                 ; past the end (EDIDX > count): finished
edr_run:
        jsr     ED_FINDLINE              ; EDTXTPT -> line EDIDX
        ldy     #0
        lda     (EDTXTPT),Y
        sta     TIBBASE                  ; TIB[0] = length
        sta     TIBLEN
        beq     edr_next                 ; empty line: nothing to run
        ldy     #1                       ; source index (chars at [1..])
        ldx     #0                       ; dest index (TIB[1+X])
edr_cloop:
        cpx     TIBLEN
        beq     edr_cdone
        lda     (EDTXTPT),Y
        sta     TIBBASE+1,X
        iny
        inx
        jmp     edr_cloop
edr_cdone:
        lda     #1                       ; no prompt: parse from char 1
        sta     INOFF
        lda     #<TIBBASE
        sta     TIBLO
        lda     #>TIBBASE
        sta     TIBHI
        jsr     EXEC_LINE               ; interpret this line
edr_next:
        inc     EDIDX
        jmp     edr_loop
edr_done:
        rts

; Editor callback jump table, indexed by callback code * 2.
EDCBV:
        .word ED_NOP                     ; 0: unused (re-loop -> exit)
        .word ED_INITIALISE              ; 1: report line count
        .word ED_GETLINE                 ; 2: supply line N
        .word ED_GETKEY                  ; 3: supply a keystroke
        .word ED_PUTLINE                 ; 4: line N was edited
        .word ED_INSERTLINE              ; 5: insert blank at N
        .word ED_DELETELINE              ; 6: delete line N

; EDCHK: follow a cmp/lda that set the Z flag; when the check passed
; (Z=1) skip the fail-flag store, otherwise record ST_EDFAIL=1 and
; carry on. \@ makes the skip label unique per expansion, so the
; branch is always a short forward one (no ±127 reach problems).
EDCHK .macro
        beq     edok\@
        lda     #1
        sta     ST_EDFAIL
edok\@:
.endm

ST_EDFAIL = $0630                        ; T12 failure accumulator

;***************************************************************
; Phase 6: graphics primitives (kernel API group 5).
;
; Calling convention (matches GET_MS / FIO_TRIGGER / ED_GETKEY):
; set API_PARAMS+n first, then API_FUNCTION, then API_COMMAND
; LAST (the emulator dispatches synchronously on that write), then
; jsr WaitMessage. The kernel's graphics entry points preserve
; A/X/Y/zero page (WriteCharacter-style PHA/PLA wrappers), so the
; helpers below may keep state in SCR1-SCR6 across the trigger.
;***************************************************************

; GFX_TRIGGER: A = function number; API_PARAMS must already be set.
; Stores the function, writes the group to the control port and waits.
GFX_TRIGGER:
        sta     API_FUNCTION
        lda     #GRP_GRAPHICS
        sta     API_COMMAND               ; command last: triggers dispatch
        jsr     WaitMessage
        rts

; POPXY2: pop two cells (top = y) into API_PARAMS: x -> +0/+1,
; y -> +2/+3. Consumes both. Clobbers SV (and TOS per POP).
POPXY2:
        jsr     POP                     ; SV = y, TOS = x
        lda     SVL
        sta     API_PARAMS+2
        lda     SVH
        sta     API_PARAMS+3
        lda     TOSL                    ; x is now TOS
        sta     API_PARAMS+0
        lda     TOSH
        sta     API_PARAMS+1
        jsr     POP                     ; remove x (SV = x, TOS = below)
        rts

; POPXY4: pop four cells (top = y2) into API_PARAMS in the order
; x1 y1 x2 y2 (x1 -> +0/+1, y1 -> +2/+3, x2 -> +4/+5, y2 -> +6/+7).
; Consumes all four. Used by LINE / RECT / ELLIPSE.
POPXY4:
        jsr     POP                     ; SV = y2, TOS = x2
        lda     SVL
        sta     API_PARAMS+6
        lda     SVH
        sta     API_PARAMS+7
        jsr     POP                     ; SV = x2, TOS = y1
        lda     SVL
        sta     API_PARAMS+4
        lda     SVH
        sta     API_PARAMS+5
        jsr     POP                     ; SV = y1, TOS = x1
        lda     SVL
        sta     API_PARAMS+2
        lda     SVH
        sta     API_PARAMS+3
        lda     TOSL                    ; x1 is now TOS
        sta     API_PARAMS+0
        lda     TOSH
        sta     API_PARAMS+1
        jsr     POP                     ; remove x1
        rts

; CLS ( -- ): clear the screen (graphics layer + console memory).
; Group 2 function 12 -- group 5 has no clear (its fn 34 only resets
; the palette), and CONClearScreen erases both layers.
W_CLS:
        lda     #FN_CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        jmp     NEXT

; COLOR ( fg -- ): set the current drawing colour (5,64, param0).
W_COLOR:
        jsr     POP                     ; SV = fg
        lda     SVL
        sta     API_PARAMS+0
        lda     #FN_GFX_COLOR
        jsr     GFX_TRIGGER
        jmp     NEXT

; PLOT ( x y -- ): draw one pixel at (x, y) (5,5).
W_PLOT:
        jsr     POPXY2
        lda     #FN_GFX_PIXEL
        jsr     GFX_TRIGGER
        jmp     NEXT

; LINE ( x1 y1 x2 y2 -- ): draw a line (5,2).
W_LINE:
        jsr     POPXY4
        lda     #FN_GFX_LINE
        jsr     GFX_TRIGGER
        jmp     NEXT

; RECT ( x1 y1 x2 y2 -- ): draw a rectangle (5,3).
W_RECT:
        jsr     POPXY4
        lda     #FN_GFX_RECT
        jsr     GFX_TRIGGER
        jmp     NEXT

; ELLIPSE ( x1 y1 x2 y2 -- ): draw an ellipse (5,4).
W_ELLIPSE:
        jsr     POPXY4
        lda     #FN_GFX_ELLIPSE
        jsr     GFX_TRIGGER
        jmp     NEXT

;***************************************************************
; Phase 10: table-driven logo renderer.
;
; DRAW_LOGO walks the static LOGO_DATA bytecode table (kept just
; below MAIN_TCB) and drives the kernel graphics API, one table
; entry per dispatch:
;   $01 fg            set draw colour        (5,64)
;   $02 x1 y1 x2 y2   LINE                   (5,2)
;   $03 x1 y1 x2 y2   RECT                   (5,3)
;   $04 x1 y1 x2 y2   ELLIPSE                (5,4)
;   $05 flag          solid-fill flag        (5,65)
;   $00               end of table
; Every coordinate is a single byte (the logo band fits 0..255);
; the interpreter zero-extends into the 16-bit API_PARAMS slots.
; Call order per dispatch: params, FUNCTION, COMMAND last, then
; WaitMessage -- the same contract as GFX_TRIGGER. X walks the
; table (it must stay under 256 entries), Y holds the opcode.
; Clobbers A/X/Y; the kernel dispatch itself is native C on both
; the emulator and the Pico (the 6502 is soft-core), so it cannot
; disturb the emulated CPU's registers or zero page.
;***************************************************************
DRAW_LOGO:
        ldx     #0
dl_next:
        lda     LOGO_DATA,X       ; opcode
        beq     dl_done
        tay                       ; Y = opcode
        inx
        cpy     #$02
        bcc     dl_solo           ; $01: set colour
        cpy     #$05
        bcs     dl_solo           ; $05: solid-fill flag
        ; --- $02/$03/$04: x1 y1 x2 y2 ---
        lda     LOGO_DATA,X
        inx
        sta     API_PARAMS+0      ; x1
        lda     LOGO_DATA,X
        inx
        sta     API_PARAMS+2      ; y1
        lda     LOGO_DATA,X
        inx
        sta     API_PARAMS+4      ; x2
        lda     LOGO_DATA,X
        inx
        sta     API_PARAMS+6      ; y2
        stz     API_PARAMS+1      ; high bytes: every coord is <= 255
        stz     API_PARAMS+3
        stz     API_PARAMS+5
        stz     API_PARAMS+7
        tya                       ; FUNCTION = opcode
        bra     dl_trig
dl_solo:
        lda     LOGO_DATA,X
        inx
        sta     API_PARAMS+0
        ; The solo opcodes are table-local, NOT kernel function
        ; numbers: op $01 (set colour) must go out as kernel fn 64
        ; ($40, GFXSetDrawColour) and op $05 (solid flag) as fn 65
        ; ($41, GFXSetSolidFlag). Sending the raw opcode instead
        ; would hit fn 1 (GFXSetDefaults -- which re-reads five
        ; param bytes and leaves pixelXor stale, so every later
        ; draw comes out black) and fn 5 (PIXEL -- stray dots
        ; instead of a fill flag), and the logo would be invisible.
        cpy     #5
        bne     dl_scol
        lda     #FN_GFX_SOLID     ; 5,65 solid-fill flag
        bra     dl_trig
dl_scol:
        lda     #FN_GFX_COLOR     ; 5,64 set draw colour
dl_trig:
        sta     API_FUNCTION
        lda     #GRP_GRAPHICS
        sta     API_COMMAND       ; command last: triggers dispatch
        jsr     WaitMessage
        jmp     dl_next
dl_done:
        lda     #7                ; restore the default draw colour
        sta     API_PARAMS+0      ; (white) before returning
        lda     #FN_GFX_COLOR
        jsr     GFX_TRIGGER
        rts

;***************************************************************
; Phase 7: sprite primitives (kernel API group 6).
;
; SPR_TRIGGER is identical in shape to GFX_TRIGGER (params first,
; FUNCTION, COMMAND last, WaitMessage). SPR-SET only ever drives a
; real image when a graphics object set is loaded (see the group-6
; note above); the self-test therefore uses the $80 no-update
; sentinel for the image byte, which is valid on a bare emulator.
;***************************************************************

; SPR_TRIGGER: A = function number; API_PARAMS must already be set.
SPR_TRIGGER:
        sta     API_FUNCTION
        lda     #GRP_SPRITES
        sta     API_COMMAND               ; command last: triggers dispatch
        jsr     WaitMessage
        rts

; SPR-RESET ( -- ): reset the whole sprite system (6,1).
W_SPR_RESET:
        lda     #FN_SPR_RESET
        jsr     SPR_TRIGGER
        jmp     NEXT

; SPR-SET ( id x y img flip -- ): set/update sprite id at (x, y)
; with image id img and flip bits flip (6,2). anchor is left
; untouched ($80 = no update). x/y/img/flip follow the kernel's
; $80/$8080 "no update" sentinels. Pops 5 cells: flip, img, y(16),
; x(16), id. After each POP the next argument is in TOS, so the
; 16-bit x/y and the byte id/img/flip are read from TOSL/TOSH.
W_SPR_SET:
        jsr     POP                     ; SV = flip, TOS = img
        lda     SVL
        sta     API_PARAMS+6            ; flip
        jsr     POP                     ; SV = img, TOS = y
        lda     SVL
        sta     API_PARAMS+5            ; image
        lda     TOSL                    ; y low  (TOS)
        sta     API_PARAMS+3
        lda     TOSH                    ; y high (TOS)
        sta     API_PARAMS+4
        jsr     POP                     ; SV = y, TOS = x
        lda     TOSL                    ; x low  (TOS)
        sta     API_PARAMS+1
        lda     TOSH                    ; x high (TOS)
        sta     API_PARAMS+2
        jsr     POP                     ; SV = x, TOS = id
        lda     TOSL                    ; id (TOS)
        sta     API_PARAMS+0
        jsr     POP                     ; remove id
        lda     #$80
        sta     API_PARAMS+7            ; anchor: no update
        lda     #FN_SPR_SET
        jsr     SPR_TRIGGER
        jmp     NEXT

; SPR-HIDE ( id -- ): hide sprite id (6,3).
W_SPR_HIDE:
        jsr     POP                     ; SV = id
        lda     SVL
        sta     API_PARAMS+0
        lda     #FN_SPR_HIDE
        jsr     SPR_TRIGGER
        jmp     NEXT

; SPR-HIT ( id1 id2 dist -- flag ): collision test (6,4). The kernel
; writes the non-zero-if-hit flag back into param0; push it. dist is
; 8-bit (compared squared against the centre distance).
W_SPR_HIT:
        jsr     POP                     ; SV = dist, TOS = id2
        lda     SVL
        sta     API_PARAMS+2            ; distance
        jsr     POP                     ; SV = id2, TOS = id1
        lda     SVL
        sta     API_PARAMS+1            ; id2
        lda     TOSL                    ; id1 (TOS)
        sta     API_PARAMS+0
        jsr     POP                     ; remove id1
        lda     #FN_SPR_HIT
        jsr     SPR_TRIGGER
        lda     API_PARAMS+0            ; flag (kernel wrote it back)
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        jmp     NEXT

;***************************************************************
; Phase 8: sound primitives (kernel API group 8).
;
; SND_TRIGGER is the usual shape (params -> FUNCTION -> COMMAND
; last -> WaitMessage). The sound queue entries are fire-and-forget:
; SNDPlay/SFXPlay just enqueue, so nothing blocks headless (the dummy
; audio driver discards output). BEEP (8,3) is a no-op off-PICO.
;***************************************************************

; SND_TRIGGER: A = function number; API_PARAMS must already be set.
SND_TRIGGER:
        sta     API_FUNCTION
        lda     #GRP_SOUND
        sta     API_COMMAND               ; command last: triggers dispatch
        jsr     WaitMessage
        rts

; SND-RESET ( -- ): reset the whole sound system (8,1).
W_SND_RESET:
        lda     #FN_SND_RESET
        jsr     SND_TRIGGER
        jmp     NEXT

; SND-CH-RESET ( ch -- ): reset sound channel ch (8,2).
W_SND_CH_RESET:
        jsr     POP                     ; SV = ch
        lda     SVL
        sta     API_PARAMS+0
        lda     #FN_SND_CHRESET
        jsr     SND_TRIGGER
        jmp     NEXT

; BEEP ( -- ): play the startup beep (8,3).
W_BEEP:
        lda     #FN_SND_BEEP
        jsr     SND_TRIGGER
        jmp     NEXT

; SFX ( ch sfx -- ): play sound effect sfx on channel ch (8,5),
; clearing the channel queue. sfx must be < 24 (SFX_COUNT).
W_SFX:
        jsr     POP                     ; SV = sfx, TOS = ch
        lda     SVL
        sta     API_PARAMS+1            ; sfx
        lda     TOSL                    ; ch (TOS)
        sta     API_PARAMS+0
        jsr     POP                     ; remove ch
        lda     #FN_SND_SFX
        jsr     SND_TRIGGER
        jmp     NEXT

; NOTE ( ch freq dur slide -- ): queue a note on channel ch (8,4).
; freq/dur/slide are 16-bit; source (param7) is 0. The kernel forces
; type 0 / volume 100 for this function.
W_NOTE:
        jsr     POP                     ; SV = slide, TOS = dur
        lda     SVL
        sta     API_PARAMS+5            ; slide low
        lda     SVH
        sta     API_PARAMS+6            ; slide high
        jsr     POP                     ; SV = dur, TOS = freq
        lda     SVL
        sta     API_PARAMS+3            ; dur low
        lda     SVH
        sta     API_PARAMS+4            ; dur high
        jsr     POP                     ; SV = freq, TOS = ch
        lda     SVL
        sta     API_PARAMS+1            ; freq low
        lda     SVH
        sta     API_PARAMS+2            ; freq high
        lda     TOSL                    ; ch (TOS)
        sta     API_PARAMS+0
        jsr     POP                     ; remove ch
        stz     API_PARAMS+7            ; source = 0
        lda     #FN_SND_QUEUE
        jsr     SND_TRIGGER
        jmp     NEXT

;***************************************************************
; Phase 9: cooperative REPL + multitasking ergonomics.
;
; W_KEYQ is the non-blocking half of the input pair; the blocking
; KEY and the line reader are static colon definitions (KEYDEF /
; RDLDEF, below) because a NATIVE internal wait loop cannot survive
; a scheduler suspension: W_MS saves IPL and load_context resumes
; with "jmp NEXT" at the next xt in the thread stream, never via
; rts back into native code. The native helpers here never yield.
;***************************************************************

; KEY? ( -- c ): non-blocking key read. Group 2 fn 1 (KBDGetKey),
; the same call ED_GETKEY uses: param0 = ASCII code, 0 when the
; keyboard queue is empty. Pushes the code.
W_KEYQ:
        stz     API_PARAMS
        lda     #FN_CON_KEY
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_PARAMS
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        jmp     NEXT

; RL_CHAR ( c -- flag ): handle one console line character.
;   $0D (Enter):  emit CR, TIBLEN := TIB[0], INOFF := 1, flag = 1.
;   $08/$7F (bs): if TIB[0] > 0, decrement it and echo
;                 backspace-space-backspace; flag = 0.
;   $20..$7E:    if TIB[0] < 250, append at TIB[1+TIB[0]], bump
;                 TIB[0], echo the char; flag = 0.
;   anything else: ignored, flag = 0.
; TIB[0] is the live length (TIB chars live at TIBBASE+1..).
W_RLCHAR:
        jsr     POP                     ; SV = c
        lda     SVL
        cmp     #$0D
        beq     rlchar_enter
        cmp     #$08
        beq     rlchar_bs
        cmp     #$7F
        beq     rlchar_bs
        cmp     #$20
        bcc     rlchar_none             ; < $20: ignore
        cmp     #$7F
        bcs     rlchar_none             ; >= $7F: ignore ($7F handled above)
        ; --- printable: append if room ---
        ldy     TIBBASE                 ; Y = length
        cpy     #250
        bcs     rlchar_none             ; line full: ignore
        iny
        sty     TIBBASE                 ; new length
        tya
        tax
        lda     SVL
        sta     TIBBASE,X               ; char at TIBBASE+1+(len-1)
        lda     SVL
        jsr     WriteCharacter          ; echo
        bra     rlchar_none
rlchar_bs:
        ldy     TIBBASE
        beq     rlchar_none             ; empty line: ignore
        dey
        sty     TIBBASE
        lda     #$08
        jsr     WriteCharacter
        lda     #' '
        jsr     WriteCharacter
        lda     #$08
        jsr     WriteCharacter
        bra     rlchar_none
rlchar_enter:
        lda     #$0D
        jsr     WriteCharacter          ; CR terminates the echo
        lda     TIBBASE
        sta     TIBLEN
        lda     #1
        sta     INOFF                   ; parse from TIB[1]; the prompt
                                        ; was printed by PROMPT, never
                                        ; captured in the buffer
        lda     #1                      ; flag = 1: line complete.
        sta     SVL                     ; PUSH takes its value from
        stz     SVH                     ; SV, not A -- the char popped
        jsr     PUSH                    ; into SV above is dead here
        jmp     NEXT
rlchar_none:
        lda     #0
        sta     SVL                     ; flag = 0. Pushing SV instead
        stz     SVH                     ; would push the typed char,
        jsr     PUSH                    ; and RDLDEF would end on the
        jmp     NEXT                    ; first keystroke

; PRIO! ( prio task_addr -- ): store the 16-bit priority into
; TCB_PRIO of the task at task_addr (lower value runs first).
; ANS order: value (prio) deeper, address on top. Both cells are
; consumed (two POPs).
W_PRIO_SET:
        jsr     POP                     ; SV = task_addr, TOS = prio
        lda     SVL
        clc
        adc     #TCB_PRIO
        sta     SCR1
        lda     SVH
        adc     #0
        sta     SCR2
        ldy     #0
        lda     TOSL                    ; prio low
        sta     (SCR1),Y
        iny
        lda     TOSH                    ; prio high
        sta     (SCR1),Y
        jsr     POP                     ; pop prio -- both consumed
        jmp     NEXT

; SEM! ( sem_addr task_addr -- ): store the 16-bit semaphore
; address into TCB_SEM of the task at task_addr. A task whose
; TCB_SEM != 0 is only scheduled when *sem_addr != 0.
; ANS order: value (sem_addr) deeper, address on top.
W_SEM_SET:
        jsr     POP                     ; SV = task_addr, TOS = sem_addr
        lda     SVL
        clc
        adc     #TCB_SEM
        sta     SCR1
        lda     SVH
        adc     #0
        sta     SCR2
        ldy     #0
        lda     TOSL                    ; sem_addr low
        sta     (SCR1),Y
        iny
        lda     TOSH                    ; sem_addr high
        sta     (SCR1),Y
        jsr     POP                     ; pop sem_addr -- both consumed
        jmp     NEXT

; Phase-5 test-only stashes (page 3, free above TESTFAIL=$030D).
; Survive EXEC_LINE (which clobbers SCR1-SCR4 and NAMBUF).
T33A    = $030E                         ; T33: SEM data-cell address
T33B    = $0310                         ; T33: created task_addr

; XCALL: run the threaded primitive/word whose xt is the macro
; argument, through the DTC trampoline, and rts back here. Threaded
; words end in "jmp NEXT", so they cannot be reached with jsr.
XCALL .macro xt
        lda     #<\xt
        sta     SVL
        lda     #>\xt
        sta     SVH
        jsr     EXEC_XT
.endm

; STLINE: load the NUL-terminated string \str into the TIB and
; interpret it (same sequence the line-based tests use by hand).
STLINE .macro str
        lda     #<\str
        sta     SCRPTL
        lda     #>\str
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE
.endm

; STWR: set up st_wrfile and write a fixture file -- \name is the
; NUL-terminated file name (lower case; COPYNAM upper-cases it),
; \text the body and \len its 16-bit length. st_wrfile leaves
; 0 = ok / 1 = fail in A and the matching Z flag, so the caller's
; bne/FAILJMP can test it directly.
STWR .macro name, text, len
        lda     #<\name
        sta     SCRPTL
        lda     #>\name
        sta     SCRPTH
        lda     #<\text
        sta     WFDATL
        lda     #>\text
        sta     WFDATH
        lda     #<\len
        sta     WFDLENL
        lda     #>\len
        sta     WFDLENH
        jsr     st_wrfile
.endm

; FAILJMP: use directly after a cmp whose Z flag decides the check:
; Z=1 (ok) falls through, Z=0 jumps (unlimited range) to \lbl --
; for checks whose fail stub is further away than a bne can reach.
FAILJMP .macro lbl
        beq     fj_ok\@
        jmp     \lbl
fj_ok\@:
.endm

; SETPRIO: TOS = task_addr; set TCB_PRIO = val (val < 256).
; CREATE_TASK defaults every task to priority 10, so tests that
; need a specific priority poke it here before ADD_TASK.
SETPRIO .macro val
        clc
        lda     TOSL
        adc     #TCB_PRIO
        sta     SCR1
        lda     TOSH
        adc     #0
        sta     SCR2
        ldy     #0
        lda     #\val
        sta     (SCR1),Y
        iny
        lda     #0
        sta     (SCR1),Y
.endm

;***************************************************************
; Boot self-test -- CI builds only (-D TESTBOOT=1). Everything
; between the .if below and its .endif (SELF_TEST, its helpers and
; the test data) is assembled OUT of the production image
; (-D TESTBOOT=0), which boots straight to STARTUP_VIDEO + REPL.
;***************************************************************
.if TESTBOOT
;***************************************************************
; SELF_TEST: verify the stack engine, FIND, NUMBER, a pre-built
; colon body, the compiler (: ;), and control flow. Results are
; reported on the debug port as "FORTH SELF-TEST: PASS" or FAIL.
;***************************************************************
TESTFAIL = $030D
SELF_TEST:
        lda     #0
        sta     TESTFAIL

        ; --- T1: 5 3 + = 8 ---
        lda     #1
        sta     CURTEST
        jsr     st_push5
        jsr     st_push3
        XCALL W_PLUS
        lda     TOSL
        cmp     #8
        beq     st_t1ok
        jsr     st_fail
        bra     st_t1done
st_t1ok:
        XCALL W_DROP
st_t1done:

        ; --- T2: 20 6 - = 14 ---
        lda     #2
        sta     CURTEST
        jsr     st_push20
        jsr     st_push6
        XCALL W_MINUS
        lda     TOSL
        cmp     #14
        beq     st_t2ok
        jsr     st_fail
        bra     st_t2done
st_t2ok:
        XCALL W_DROP
st_t2done:

        ; --- T3: 7 DUP DROP = 7 ---
        lda     #3
        sta     CURTEST
        jsr     st_push7
        XCALL W_DUP
        XCALL W_DROP
        lda     TOSL
        cmp     #7
        beq     st_t3ok
        jsr     st_fail
        bra     st_t3done
st_t3ok:
        XCALL W_DROP
st_t3done:

        ; --- T4: FIND "DUP" -> found (primitive) ---
        lda     #4
        sta     CURTEST
        lda     #<TS_dup
        sta     SCRPTL
        lda     #>TS_dup
        sta     SCRPTH
        jsr     COPYNAM              ; NAMBUF <- "DUP"
        jsr     FIND
        lda     FNDOK
        beq     st_t4nf
        lda     FCTY
        and     #$80
        bne     st_t4nf              ; DUP is a primitive, not colon
        bra     st_t4done
st_t4nf:
        jsr     st_fail
st_t4done:

        ; --- T5: NUMBER "42" -> 42 ---
        lda     #5
        sta     CURTEST
        lda     #<TS_42
        sta     SCRPTL
        lda     #>TS_42
        sta     SCRPTH
        jsr     COPYNAM
        jsr     NUMBER
        lda     NUMOK
        beq     st_t5nf
        lda     SVL
        cmp     #42
        bne     st_t5nf
        bra     st_t5done
st_t5nf:
        jsr     st_fail
st_t5done:

        ; --- T6: pre-built DTC colon body 5 3 + -> 8 ---
        lda     #6
        sta     CURTEST
        lda     #<T6DEF
        sta     SVL
        lda     #>T6DEF
        sta     SVH
        jsr     EXEC_XT             ; run the static definition
        lda     TOSL
        cmp     #8
        beq     st_t6ok
        jsr     st_fail
        bra     st_t6done
st_t6ok:
        XCALL W_DROP
st_t6done:

        ; --- T7: compiler -- define TADD, run it, expect 5 ---
        lda     #7
        sta     CURTEST
        lda     #<TS_defTADD
        sta     SCRPTL
        lda     #>TS_defTADD
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE            ; : TADD 2 3 + ;
        ; run TADD
        lda     #<TS_runTADD
        sta     SCRPTL
        lda     #>TS_runTADD
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE            ; TADD -> pushes 5
        lda     TOSL
        cmp     #5
        beq     st_t7ok
        jsr     st_fail
        bra     st_t7done
st_t7ok:
        XCALL W_DROP
st_t7done:
        ; --- T8: IF/THEN -- define TIF, run it, expect 77 ---
        lda     #8
        sta     CURTEST
        lda     #<TS_defTIF
        sta     SCRPTL
        lda     #>TS_defTIF
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE            ; : TIF 1 IF 77 THEN ;   (single line)
        lda     #<TS_runTIF
        sta     SCRPTL
        lda     #>TS_runTIF
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE            ; TIF -> 77
        lda     TOSL
        cmp     #77
        beq     st_t8ok
        jsr     st_fail
        bra     st_t8done
st_t8ok:
        XCALL W_DROP
st_t8done:

        ; --- T9: DO/LOOP -- pre-built DTC body, expect TSTVAR=3 ---
        lda     #9
        sta     CURTEST
        lda     #<T9DEF
        sta     SVL
        lda     #>T9DEF
        sta     SVH
        jsr     EXEC_XT             ; TOS = TSTVAR after loop
        lda     TOSL
        cmp     #3
        beq     st_t9ok
        jsr     st_fail
        bra     st_t9done
st_t9ok:
        XCALL W_DROP
st_t9done:

        ; --- T10: SAVE/LOAD file round-trip ---
        ; Define TSL, check it runs, SAVE it, forget the runtime
        ; dictionary, check TSL is gone, LOAD it back, check TSL
        ; runs again. Requires the emulator storage path to be set.
        lda     #10
        sta     CURTEST
        lda     #<TS_defTSL
        sta     SCRPTL
        lda     #>TS_defTSL
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; : TSL 99 ;
        lda     #<TS_runTSL
        sta     SCRPTL
        lda     #>TS_runTSL
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; TSL -> 99
        lda     TOSL
        cmp     #99
        bne     st_t10nf
        XCALL W_DROP
        ; SAVE the runtime dictionary
        lda     #<TS_save
        sta     SCRPTL
        lda     #>TS_save
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; SAVE forthtmp
        ; forget the runtime dictionary (boot-time DP / LAST)
        lda     #<DICT_END
        sta     DPL
        lda     #>DICT_END
        sta     DPH
        lda     #<LAST_WORD
        sta     LASTL
        lda     #>LAST_WORD
        sta     LASTH
        ; TSL must no longer be found
        lda     #<TS_runTSL
        sta     SCRPTL
        lda     #>TS_runTSL
        sta     SCRPTH
        jsr     COPYNAM
        jsr     FIND
        lda     FNDOK
        bne     st_t10nf                  ; still found: forget failed
        ; LOAD the dictionary back
        lda     #<TS_load
        sta     SCRPTL
        lda     #>TS_load
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; LOAD forthtmp
        ; TSL must run again, giving 99
        lda     #<TS_runTSL
        sta     SCRPTL
        lda     #>TS_runTSL
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; TSL -> 99
        lda     TOSL
        cmp     #99
        bne     st_t10nf
        bra     st_t10done
st_t10nf:
        jsr     st_fail
st_t10done:

        ; --- T11: group-13 editor protocol handshake ---
        ; 13,1 must return EX_INITIALISE; supplying a line count and
        ; re-entering (13,2) must ask for line 1 (EX_GETLINE).
        lda     #11
        sta     CURTEST
        lda     #<EDSTATBUF
        sta     API_PARAMS+0
        lda     #>EDSTATBUF
        sta     API_PARAMS+1
        lda     #FN_ED_INIT
        jsr     ED_TRIGGER                 ; 13,1
        lda     API_PARAMS+0
        cmp     #EX_INITIALISE
        bne     st_t11nf
        lda     #1                         ; line count = 1 (low byte)
        sta     API_PARAMS+0
        lda     #0
        sta     API_PARAMS+1
        lda     #FN_ED_CONT
        jsr     ED_TRIGGER                 ; 13,2
        lda     API_PARAMS+0
        cmp     #EX_GETLINE
        bne     st_t11nf
        lda     API_PARAMS+1               ; requested line = 1
        cmp     #1
        bne     st_t11nf
        bra     st_t11done
st_t11nf:
        jsr     st_fail
st_t11done:

        ; --- T12: editor text-store logic (no screen needed) ---
        ; Build "AB" / "CDE", then exercise FINDLINE, PUTLINE
        ; (grow -> tail moves up, shrink -> tail moves down),
        ; DELETELINE, INSERTLINE and append. A single ST_EDFAIL
        ; flag is set on any mismatch and reported at the end.
        lda     #12
        sta     CURTEST
        lda     #0
        sta     ST_EDFAIL
        lda     #2
        sta     EDLCNT
        lda     #0                   ; 16-bit count: high byte = 0 (was 2 -> $0202)
        sta     EDLCNT+1
        lda     #<EDTXTBASE+7
        sta     EDTXTEND
        lda     #>EDTXTBASE+7
        sta     EDTXTEND+1
        lda     #2
        sta     EDTXTBASE+0
        lda     #'A'
        sta     EDTXTBASE+1
        lda     #'B'
        sta     EDTXTBASE+2
        lda     #3
        sta     EDTXTBASE+3
        lda     #'C'
        sta     EDTXTBASE+4
        lda     #'D'
        sta     EDTXTBASE+5
        lda     #'E'
        sta     EDTXTBASE+6
        ; FIND line 1 -> length 2
        lda     #1
        sta     EDLINENO
        sta     EDLINENO+1
        jsr     ED_FINDLINE
        lda     EDFOUND
        EDCHK
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #2
        EDCHK
        ; FIND line 2 -> length 3
        lda     #2
        sta     EDLINENO
        jsr     ED_FINDLINE
        lda     EDFOUND
        EDCHK
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #3
        EDCHK
        ; FIND line 3 -> past the end (EDFOUND must be 1)
        lda     #3
        sta     EDLINENO
        jsr     ED_FINDLINE
        lda     EDFOUND
        bne     t12_f3ok
        lda     #1
        sta     ST_EDFAIL
t12_f3ok:
        ; PUTLINE grow line 1 to "XYZW" (tail must move up)
        lda     #<TS_edXYZW
        sta     SCRPTL
        lda     #>TS_edXYZW
        sta     SCRPTH
        jsr     ST_EDSET
        lda     #1
        sta     API_PARAMS+1
        lda     #0
        sta     API_PARAMS+2
        jsr     ED_PUTLINE
        lda     EDTXTEND
        cmp     #<EDTXTBASE+9             ; grew by 2
        EDCHK
        lda     #2
        sta     EDLINENO
        jsr     ED_FINDLINE
        ldy     #1
        lda     (EDTXTPT),Y
        cmp     #'C'                      ; line 2 intact, shifted up
        EDCHK
        ; PUTLINE shrink line 1 to "P" (tail must move down)
        lda     #<TS_edP
        sta     SCRPTL
        lda     #>TS_edP
        sta     SCRPTH
        jsr     ST_EDSET
        lda     #1
        sta     API_PARAMS+1
        jsr     ED_PUTLINE
        lda     EDTXTEND
        cmp     #<EDTXTBASE+6             ; shrank by 3
        EDCHK
        lda     #2
        sta     EDLINENO
        jsr     ED_FINDLINE
        ldy     #1
        lda     (EDTXTPT),Y
        cmp     #'C'                      ; line 2 intact, shifted down
        EDCHK
        ; DELETELINE 1 -> "CDE" becomes line 1, count 1
        lda     #1
        sta     API_PARAMS+1
        jsr     ED_DELETELINE
        lda     EDLCNT
        cmp     #1
        EDCHK
        lda     EDTXTEND
        cmp     #<EDTXTBASE+4
        EDCHK
        lda     #1
        sta     EDLINENO
        jsr     ED_FINDLINE
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #3
        EDCHK
        ; INSERTLINE 1 -> blank line 1, "CDE" shifts to line 2
        lda     #1
        sta     API_PARAMS+1
        jsr     ED_INSERTLINE
        lda     EDLCNT
        cmp     #2
        EDCHK
        lda     EDTXTEND
        cmp     #<EDTXTBASE+5
        EDCHK
        lda     EDTXTBASE+0
        cmp     #0                        ; new line 1 is blank
        EDCHK
        lda     EDTXTBASE+1
        cmp     #3                        ; "CDE" len moved to +1
        EDCHK
        ; PUTLINE append line 3 = "QQ"
        lda     #<TS_edQQ
        sta     SCRPTL
        lda     #>TS_edQQ
        sta     SCRPTH
        jsr     ST_EDSET
        lda     #3
        sta     API_PARAMS+1
        jsr     ED_PUTLINE
        lda     EDLCNT
        cmp     #3
        EDCHK
        lda     EDTXTEND
        cmp     #<EDTXTBASE+8
        EDCHK
        lda     EDTXTBASE+5
        cmp     #2                        ; line 3 len at +5
        EDCHK
        ; --- report T12 ---
        lda     ST_EDFAIL
        beq     st_t12done
        jsr     st_fail
st_t12done:

        ; --- T13: FIND "EDIT" -> found, primitive (well-formed
        ; dictionary entry, linked as the last word) ---
        lda     #13
        sta     CURTEST
        lda     #<TS_edit
        sta     SCRPTL
        lda     #>TS_edit
        sta     SCRPTH
        jsr     COPYNAM                  ; NAMBUF <- "EDIT"
        jsr     FIND
        lda     FNDOK
        beq     st_t13nf
        lda     FCTY
        and     #$80
        bne     st_t13nf                 ; EDIT is a primitive, not colon
        bra     st_t13done
st_t13nf:
        jsr     st_fail
st_t13done:

        ; --- T14: interpret "1 2 +" through the real interpreter ---
        ; (ST_SET + EXEC_LINE, not the st_push helpers: this catches
        ; bugs in the interpret path, e.g. literals overwriting TOS)
        lda     #14
        sta     CURTEST
        lda     #<TS_t14
        sta     SCRPTL
        lda     #>TS_t14
        sta     SCRPTH
        jsr     ST_SET                   ; TIB <- "1 2 +", INOFF=1
        jsr     EXEC_LINE
        lda     TOSL
        cmp     #3
        bne     st_t14nf
        XCALL W_DROP                   ; back to the empty stack
        bra     st_t14done
st_t14nf:
        jsr     st_fail
st_t14done:

        ; --- T15: FIND "WORDS" -> found, primitive (well-formed,
        ; correctly linked into the dictionary chain) ---
        lda     #15
        sta     CURTEST
        lda     #<TS_words
        sta     SCRPTL
        lda     #>TS_words
        sta     SCRPTH
        jsr     COPYNAM                  ; NAMBUF <- "WORDS"
        jsr     FIND
        lda     FNDOK
        beq     st_t15nf
        lda     FCTY
        and     #$80
        bne     st_t15nf                 ; WORDS is a primitive, not colon
        bra     st_t15done
st_t15nf:
        jsr     st_fail
st_t15done:

        ; --- T16: WORDS runs to completion and leaves the data
        ; stack undisturbed (a sentinel pushed before it must still
        ; be on top after it returns). Headless, its console output
        ; goes to the virtual screen; reaching the PASS banner proves
        ; the header-chain walk terminates. ---
        lda     #16
        sta     CURTEST
        lda     #99
        jsr     st_pushv                 ; TOS = 99 (sentinel)
        XCALL W_WORDS                  ; print the whole dictionary
        jsr     POP                      ; SV = sentinel
        lda     SVL
        cmp     #99
        bne     st_t16nf
        bra     st_t16done
st_t16nf:
        jsr     st_fail
st_t16done:

        ; --- T17: WORDS_BUILD produces the exact expected list ---
        ; Compared in memory against TS_words_exp. On failure the
        ; built string is dumped to the debug port between [ ] markers
        ; (ts17_dump) so the actual WORDS output can be eyeballed in
        ; the log; a passing boot stays quiet.
        lda     #17
        sta     CURTEST
        ; reset the runtime dictionary to the static state: earlier
        ; tests defined TADD/TIF/TSL (and T10's LOAD restored them),
        ; so WORDS would otherwise see those too. Boot-state DP/LAST
        ; gives a known, deterministic word set.
        lda     #<DICT_END
        sta     DPL
        lda     #>DICT_END
        sta     DPH
        lda     #<LAST_WORD
        sta     LASTL
        lda     #>LAST_WORD
        sta     LASTH
        jsr     WORDS_BUILD             ; WBSDAT = list, WBCNT = length
        ; expected length? 16-bit scan of TS_words_exp to its NUL
        lda     #<TS_words_exp
        sta     SCR1
        lda     #>TS_words_exp
        sta     SCR2
        stz     SCR3
        stz     SCR4                    ; SCR3/4 = expected length
ts17_len:
        ldy     #0
        lda     (SCR1),Y
        beq     ts17_lenend
        inc     SCR3
        bne     ts17_l1
        inc     SCR4
ts17_l1:
        inc     SCR1
        bne     ts17_len
        inc     SCR2
        jmp     ts17_len
ts17_lenend:
        lda     SCR3
        cmp     WBCNTL
        bne     st_t17nf
        lda     SCR4
        cmp     WBCNTH
        bne     st_t17nf
        ; byte-for-byte match? Two 16-bit pointers advanced in
        ; lockstep; stop when the built pointer reaches the end
        ; (SCR5/6) -- never walk past the lists.
        lda     #<WBSDAT
        sta     SCR1
        lda     #>WBSDAT
        sta     SCR2
        clc
        lda     SCR1
        adc     WBCNTL
        sta     SCR5
        lda     SCR2
        adc     WBCNTH
        sta     SCR6                    ; SCR5/6 = end of built list
        lda     #<TS_words_exp
        sta     SCR3
        lda     #>TS_words_exp
        sta     SCR4
ts17_cmp:
        lda     SCR1
        cmp     SCR5
        bne     ts17_c0
        lda     SCR2
        cmp     SCR6
        beq     ts17_ok
ts17_c0:
        ldy     #0
        lda     (SCR1),Y
        cmp     (SCR3),Y
        bne     st_t17nf
        inc     SCR1
        bne     ts17_c1
        inc     SCR2
ts17_c1:
        inc     SCR3
        bne     ts17_cmp
        inc     SCR4
        jmp     ts17_cmp
ts17_ok:
        bra     st_t17done
st_t17nf:
        jsr     ts17_dump               ; failure only: eyeball the actual list
        jsr     st_fail
st_t17done:

        ; --- T18: WORD caps an over-long name at 63 chars (R1
        ; regression). TS_longword is 70 chars; after WORD the
        ; NAMBUF count must be exactly 63 (the dictionary's 6-bit
        ; name limit), not 70, and the name must not have overrun
        ; zero page. ---
        lda     #18
        sta     CURTEST
        lda     #<TS_longword
        sta     SCRPTL
        lda     #>TS_longword
        sta     SCRPTH
        jsr     ST_SET                   ; TIB <- 70-char word
        jsr     WORD
        lda     NAMBUF
        cmp     #63                      ; capped at 63, not 70
        bne     st_t18nf
        lda     NAMBUF+1
        cmp     #'0'                     ; first char preserved
        bne     st_t18nf
        lda     NAMBUF+63
        cmp     #'2'                     ; 63rd char = string[62] = '2'
        bne     st_t18nf
        bra     st_t18done
st_t18nf:
        jsr     st_fail
st_t18done:

        ; --- T19: LOAD rejects a junk file header (R3 regression).
        ; Write files whose 4-byte header is inconsistent -- junk
        ; #1: LAST above DP; junk #2: DP one past EDTXTBASE -- and
        ; LOAD them, checking DP/LAST were left untouched at the
        ; known baseline. Both files carry complete bodies so the
        ; pre-R3 code would really restore the bad values (the
        ; file writing lives in st_t19_wr/st_t19_wr_big helpers
        ; to keep branches in range). ---
        lda     #19
        sta     CURTEST
        ; known DP/LAST baseline (boot-time values)
        lda     #<DICT_END
        sta     DPL
        lda     #>DICT_END
        sta     DPH
        lda     #<LAST_WORD
        sta     LASTL
        lda     #>LAST_WORD
        sta     LASTH
        ; junk header #1: LAST = $FFFF (above DP)
        lda     #<TS_badhdr1
        sta     SVL
        lda     #>TS_badhdr1
        sta     SVH
        jsr     st_t19_wr
        bne     st_t19nf
        lda     #<TS_loadbad
        sta     SCRPTL
        lda     #>TS_loadbad
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; LOAD forthbad (junk #1)
        jsr     st_t19_check
        bne     st_t19nf
        ; junk header #2: DP = $8001 (into the editor store)
        lda     #<TS_badhdr2
        sta     SVL
        lda     #>TS_badhdr2
        sta     SVH
        jsr     st_t19_wr_big
        bne     st_t19nf
        lda     #<TS_loadbad
        sta     SCRPTL
        lda     #>TS_loadbad
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; LOAD forthbad (junk #2)
        jsr     st_t19_check
        bne     st_t19nf
        bra     st_t19done
st_t19nf:
        jsr     st_fail
st_t19done:

        ; --- T20: 6 7 * = 42. W_MUL used to shift the MULTIPLIER left
        ; and test bit 0, so it added the multiplicand at most once
        ; (6*7 gave 6). Now copies into SCR1..SCR4 and calls MUL16. ---
        lda     #20
        sta     CURTEST
        jsr     st_push6
        jsr     st_push7
        XCALL W_MUL
        lda     TOSL
        cmp     #42
        beq     st_t20ok
        jsr     st_fail
        bra     st_t20done
st_t20ok:
        XCALL W_DROP
st_t20done:

        ; --- T21: OVER duplicates the SECOND item (NOS at (DSPL)).
        ; The old code read (DSPL)+2 (the third item). With stack
        ; [99 11 22] (22=TOS), OVER must put 11 on top, not 99. ---
        lda     #21
        sta     CURTEST
        lda     #99
        jsr     st_pushv
        lda     #11
        jsr     st_pushv
        lda     #22
        jsr     st_pushv
        XCALL W_OVER
        lda     TOSL
        cmp     #11
        bne     st_t21nf
        ldy     #0
        lda     (DSPL),Y              ; NOS must still be 22
        cmp     #22
        bne     st_t21nf
        bra     st_t21done
st_t21nf:
        jsr     st_fail
st_t21done:
        XCALL W_DROP                ; clean up the 4 items
        XCALL W_DROP
        XCALL W_DROP
        XCALL W_DROP

        ; --- T22: ! consumes BOTH cells. The old code stored then
        ; popped only one cell, leaking the address. Verify the store
        ; happened AND DSP returned to its baseline. ANS order:
        ; value (99) deeper, address (&TSTVAR) on top. ---
        lda     #22
        sta     CURTEST
        lda     DSPL
        sta     SCR1                  ; baseline DSP
        lda     DSPH
        sta     SCR2
        lda     #99
        jsr     st_pushv              ; push 99 (value, deeper)
        lda     #<TSTVAR
        sta     SVL
        lda     #>TSTVAR
        sta     SVH
        jsr     PUSH                  ; push &TSTVAR (address, on top)
        XCALL W_STORE               ; TSTVAR := 99 (must consume both)
        lda     TSTVAR
        cmp     #99
        bne     st_t22nf
        lda     DSPL
        cmp     SCR1
        bne     st_t22nf
        lda     DSPH
        cmp     SCR2
        bne     st_t22nf
        bra     st_t22done
st_t22nf:
        jsr     st_fail
st_t22done:

        ; --- T23: . on a negative value negates then prints the digits.
        ; The '-' glyph goes to the console (invisible headless); we
        ; verify the negate+digits path via DBGBUF, which must hold "5"
        ; for |-5|. ---
        lda     #23
        sta     CURTEST
        XCALL W_DEC                 ; BASE := 10
        lda     #0
        sta     IDX                   ; clear the digit buffer
        lda     #$FB                  ; push -5 ($FFFB)
        sta     SVL
        lda     #$FF
        sta     SVH
        jsr     PUSH
        XCALL W_DOT                 ; pops -5, prints "-5"
        lda     IDX
        cmp     #1
        bne     st_t23nf
        lda     DBGBUF
        cmp     #'5'
        bne     st_t23nf
        bra     st_t23done
st_t23nf:
        jsr     st_fail
st_t23done:

        ; --- T24: U. in HEX. The old code used ora #'A', corrupting odd
        ; digits ($AB printed "AA"). Digits are stored LSB-first in
        ; DBGBUF: $AB -> DBGBUF = "BA" (B=lsb, A=msb), printed reversed
        ; as "AB". ---
        lda     #24
        sta     CURTEST
        XCALL W_HEX                 ; BASE := 16
        lda     #0
        sta     IDX
        lda     #$AB
        jsr     st_pushv              ; push $AB (171)
        XCALL W_UDOT                ; pops, prints "AB"
        lda     IDX
        cmp     #2
        bne     st_t24nf
        lda     DBGBUF
        cmp     #'B'                  ; lsb digit
        bne     st_t24nf
        lda     DBGBUF+1
        cmp     #'A'                  ; msb digit
        bne     st_t24nf
        bra     st_t24done
st_t24nf:
        jsr     st_fail
st_t24done:
        ; --- UDMOD direct checks (still CURTEST 24): remainder's
        ; high byte must be shifted (divisors >= 129) and 16-bit
        ; divisors must work. 32768 / 255 = 128 rem 128 ---
        lda     #$00
        sta     SVL
        lda     #$80
        sta     SVH
        lda     #255
        sta     SCR5
        lda     #0
        sta     SCR6
        jsr     UDMOD
        lda     SCR1
        cmp     #128
        FAILJMP st_t24udm
        lda     SCR2
        FAILJMP st_t24udm
        lda     SCR3
        cmp     #128
        FAILJMP st_t24udm
        lda     SCR4
        FAILJMP st_t24udm
        ; 32768 / 129 = 254 rem 2 ---
        lda     #$00
        sta     SVL
        lda     #$80
        sta     SVH
        lda     #129
        sta     SCR5
        lda     #0
        sta     SCR6
        jsr     UDMOD
        lda     SCR1
        cmp     #2
        FAILJMP st_t24udm
        lda     SCR2
        FAILJMP st_t24udm
        lda     SCR3
        cmp     #254
        FAILJMP st_t24udm
        lda     SCR4
        FAILJMP st_t24udm
        ; 32768 / 256 = 128 rem 0 (16-bit divisor) ---
        lda     #$00
        sta     SVL
        lda     #$80
        sta     SVH
        lda     #0
        sta     SCR5
        lda     #1
        sta     SCR6
        jsr     UDMOD
        lda     SCR1
        FAILJMP st_t24udm
        lda     SCR2
        FAILJMP st_t24udm
        lda     SCR3
        cmp     #128
        FAILJMP st_t24udm
        lda     SCR4
        FAILJMP st_t24udm
        ; 65535 / 65535 = 1 rem 0 ---
        lda     #$FF
        sta     SVL
        lda     #$FF
        sta     SVH
        lda     #$FF
        sta     SCR5
        lda     #$FF
        sta     SCR6
        jsr     UDMOD
        lda     SCR1
        FAILJMP st_t24udm
        lda     SCR2
        FAILJMP st_t24udm
        lda     SCR3
        cmp     #1
        FAILJMP st_t24udm
        lda     SCR4
        FAILJMP st_t24udm
        ; 65534 / 65535 = 0 rem 65534 ---
        lda     #$FE
        sta     SVL
        lda     #$FF
        sta     SVH
        lda     #$FF
        sta     SCR5
        lda     #$FF
        sta     SCR6
        jsr     UDMOD
        lda     SCR1
        cmp     #$FE
        FAILJMP st_t24udm
        lda     SCR2
        cmp     #$FF
        FAILJMP st_t24udm
        lda     SCR3
        FAILJMP st_t24udm
        lda     SCR4
        FAILJMP st_t24udm
        bra     st_t24ok
st_t24udm:
        jsr     st_fail
st_t24ok:
        XCALL W_DEC                       ; restore BASE=10 (T28 parses "42")

        ; --- T25: nested colon definitions (DTC) --
        ; : DOUBLE 2 * ; : QUAD DOUBLE DOUBLE ; 5 QUAD -> 20.
        ; Exercises DOCOL's IP save/restore across two levels of
        ; colon nesting (the old tagged-triple runner could not do
        ; this: a nested colon call clobbered the outer CPTR). ---
        lda     #25
        sta     CURTEST
        lda     #<TS_defDBL
        sta     SCRPTL
        lda     #>TS_defDBL
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; : DOUBLE 2 * ;
        lda     #<TS_defQUAD
        sta     SCRPTL
        lda     #>TS_defQUAD
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; : QUAD DOUBLE DOUBLE ;
        lda     #<TS_runQUAD
        sta     SCRPTL
        lda     #>TS_runQUAD
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; 5 QUAD -> 20
        lda     TOSL
        cmp     #20
        bne     st_t25nf
        XCALL W_DROP
        bra     st_t25done
st_t25nf:
        jsr     st_fail
st_t25done:
        ; --- T26: ' (tick) -- define TADD, tick it, execute -> 5 ---
        ; (TADD was defined in T7 but forgotten by the T17/T19
        ; dictionary resets, so redefine it here.)
        lda     #26
        sta     CURTEST
        lda     #<TS_defTADD
        sta     SCRPTL
        lda     #>TS_defTADD
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; : TADD 2 3 + ;
        lda     #<TS_tick
        sta     SCRPTL
        lda     #>TS_tick
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; ' TADD -> TOS = xt
        lda     TOSL
        sta     SVL
        lda     TOSH
        sta     SVH
        jsr     EXEC_XT                   ; run TADD -> pushes 5
        lda     TOSL
        cmp     #5
        beq     st_t26ok
        jsr     st_fail
        bra     st_t26done
st_t26ok:
        XCALL W_DROP
st_t26done:
        ; --- T27: HERE / ALLOT -- DP advances by 3 ---
        ; DP0 goes to DP0L/H, NOT SCR1/2: EXEC_LINE parses "3"
        ; through NUMBER -> UDMOD, which clobbers SCR1-SCR4.
        lda     #27
        sta     CURTEST
        lda     DPL
        sta     DP0L
        lda     DPH
        sta     DP0H                      ; DP0
        lda     #<TS_hereallot
        sta     SCRPTL
        lda     #>TS_hereallot
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; HERE 3 ALLOT -> DP += 3
        ; DP - 3 == DP0. The two SBCs must stay ADJACENT: a CMP
        ; between them clobbers the borrow (the 6502's CMP updates C
        ; to "A >= V"), so a following "sbc #0" would propagate the
        ; CMP's carry instead of the real borrow -- the check then
        ; fails whenever DP0's low byte is >= $FD (first SBC borrows).
        ; Compute both bytes of DP-3 into SCR1/2 first (they are free
        ; here: UDMOD's clobbering happens inside EXEC_LINE), then
        ; compare. This is the regression test for that carry bug.
        sec
        lda     DPL
        sbc     #3
        sta     SCR1                      ; low byte of DP-3
        lda     DPH
        sbc     #0                        ; borrow from above still live
        sta     SCR2                      ; high byte of DP-3
        cmp     DP0H
        bne     st_t27fail
        lda     SCR1
        cmp     DP0L
        bne     st_t27fail
        bra     st_t27done
st_t27fail:
        jsr     st_fail
st_t27done:
        ; --- T28: VARIABLE -- defines T28V; 42 T28V ! stores;
        ; T28V @ fetches ---
        lda     #28
        sta     CURTEST
        lda     #<TS_defvar
        sta     SCRPTL
        lda     #>TS_defvar
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; VARIABLE T28V
        ; FIND must locate T28V
        lda     #<TS_t28v
        sta     SCRPTL
        lda     #>TS_t28v
        sta     SCRPTH
        jsr     COPYNAM                   ; NAMBUF <- "T28V"
        jsr     FIND
        lda     FNDOK
        beq     st_t28fail
        ; 42 T28V !  then  T28V @ -> 42
        lda     #<TS_varstore
        sta     SCRPTL
        lda     #>TS_varstore
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE
        lda     #<TS_varfetch
        sta     SCRPTL
        lda     #>TS_varfetch
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; T28V @ -> TOS = 42
        lda     TOSL
        cmp     #42
        bne     st_t28fail
        lda     TOSH                      ; full 16-bit value is 42
        bne     st_t28fail
        XCALL   W_DROP                    ; don't leak the 42
        bra     st_t28done
st_t28fail:
        jsr     st_fail
st_t28done:
        ; --- T29: >R / R> -- 7 survives the round trip AND the
        ; sentinel below it survives (R> must PUSH; a direct TOSL/H
        ; overwrite would clobber the 99) ---
        lda     #29
        sta     CURTEST
        lda     #99
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                      ; stack: 99
        lda     #7
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                      ; stack: 99, 7
        lda     #<TS_tor
        sta     SCRPTL
        lda     #>TS_tor
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; >R -> RS top = 7
        lda     #<TS_fromr
        sta     SCRPTL
        lda     #>TS_fromr
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; R> -> TOS = 7, 99 below
        lda     TOSL
        cmp     #7
        bne     st_t29fail
        ldy     #0
        lda     (DSPL),Y                  ; the sentinel must survive
        cmp     #99
        bne     st_t29fail
        XCALL W_DROP                      ; drop 7
        XCALL W_DROP                      ; drop 99
        bra     st_t29done
st_t29fail:
        jsr     st_fail
st_t29done:
        ; --- T30: I -- 0 5 0 DO I + LOOP -> 10 ---
        lda     #30
        sta     CURTEST
        lda     #<TS_defT30
        sta     SCRPTL
        lda     #>TS_defT30
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; : T30 0 5 0 DO I + LOOP ;
        lda     #<TS_runT30
        sta     SCRPTL
        lda     #>TS_runT30
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; T30 -> 10
        lda     TOSL
        cmp     #10
        beq     st_t30ok
        jsr     st_fail
        bra     st_t30done
st_t30ok:
        XCALL W_DROP
st_t30done:
        ; --- T31: MS? -- monotonic (t2 >= t1) ---
        lda     #31
        sta     CURTEST
        jsr     GET_MS
        lda     SVL
        sta     SCR1
        lda     SVH
        sta     SCR2                      ; t1
        lda     #<TS_msq
        sta     SCRPTL
        lda     #>TS_msq
        sta     SCRPTH
        jsr     ST_SET
        jsr     EXEC_LINE                 ; MS? -> TOS = t2
        lda     TOSH
        cmp     SCR2
        bcc     st_t31fail                ; t2 hi < t1 hi
        bne     st_t31ok                  ; t2 hi > t1 hi
        lda     TOSL
        cmp     SCR1
        bcc     st_t31fail
st_t31ok:
        XCALL W_DROP
        bra     st_t31done
st_t31fail:
        jsr     st_fail
st_t31done:
        ; --- T32: priority & round-robin ---
        ; Tasks B (prio 5) and A (prio 1) are created and added B
        ; first, then A: correct priority sorting yields [A,B,MAIN],
        ; so when main PAUSEs, A runs before B (plain append-at-tail
        ; would yield [B,A,MAIN] and fail the VC32 check). Each task
        ; body ends in W_TASK_HALT (removed, runs exactly once).
        ; VC32 snapshots ORD32 when B runs: == 1 proves A ran first.
        lda     #32
        sta     CURTEST
        STLINE  TS_t32vars
        STLINE  TS_t32ta
        STLINE  TS_t32tb
        lda     #77                   ; sentinel: CREATE_TASK must
        sta     SVL                   ; preserve the item below xt
        lda     #0
        sta     SVH
        jsr     PUSH
        STLINE  TS_t32ctb               ; ' TB32 CREATE_TASK -> task_B
        ldy     #0
        lda     (DSPL),Y                  ; sentinel must survive
        cmp     #77
        beq     st_t32s1
        jmp     st_t32fail
st_t32s1:
        SETPRIO 5
        STLINE  TS_addtask              ; ADD_TASK (B) -- pops task_B
        XCALL W_DROP                      ; drop the sentinel
        STLINE  TS_t32cta               ; ' TA32 CREATE_TASK -> task_A
        SETPRIO 1
        STLINE  TS_addtask              ; ADD_TASK (A)
        STLINE  TS_t32pause             ; main yields; A then B run & halt
        STLINE  TS_t32va
        lda     TOSL
        cmp     #1
        bne     st_t32fail
        XCALL W_DROP
        STLINE  TS_t32vb
        lda     TOSL
        cmp     #1
        bne     st_t32fail
        XCALL W_DROP
        STLINE  TS_t32vc
        lda     TOSL
        cmp     #1
        bne     st_t32fail
        XCALL W_DROP
        bra     st_t32done
st_t32fail:
        jsr     st_fail
st_t32done:
        ; --- T33: semaphore gating ---
        ; TA33 is created with TCB_SEM = &SEM_data (SEM starts at 0).
        ; While *sem == 0 the scheduler skips it: main's PAUSE returns
        ; with VA33 still 0. After "1 SEM !" the task is ready: the
        ; next PAUSE lets it run (VA33 = 1) and halt.
        lda     #33
        sta     CURTEST
        STLINE  TS_t33setup
        STLINE  TS_t33ta
        STLINE  TS_t33sem               ; SEM -> TOS = &SEM_data
        lda     TOSL
        sta     T33A
        lda     TOSH
        sta     T33A+1
        XCALL W_DROP
        lda     #77                   ; sentinel: CREATE_TASK must
        sta     SVL                   ; preserve the item below xt
        lda     #0
        sta     SVH
        jsr     PUSH
        STLINE  TS_t33ct               ; ' TA33 CREATE_TASK -> task_addr
        lda     TOSL
        sta     T33B
        lda     TOSH
        sta     T33B+1
        ; attach: mem[task+TCB_SEM] = &SEM_data
        clc
        lda     T33B
        adc     #TCB_SEM
        sta     SCR1
        lda     T33B+1
        adc     #0
        sta     SCR2
        ldy     #0
        lda     T33A
        sta     (SCR1),Y
        iny
        lda     T33A+1
        sta     (SCR1),Y
        ldy     #0
        lda     (DSPL),Y                  ; sentinel must survive
        cmp     #77
        beq     st_t33s1
        jmp     st_t33fail
st_t33s1:
        STLINE  TS_addtask              ; ADD_TASK links TA33 (pops task_addr)
        XCALL W_DROP                      ; drop the sentinel
        STLINE  TS_t33pause            ; main yields; TA33 blocked (*sem==0)
        STLINE  TS_t33va
        lda     TOSL
        beq     st_t33c1
        jmp     st_t33fail             ; VA33 must still be 0
st_t33c1:
        XCALL W_DROP
        STLINE  TS_t33sig              ; "1 SEM !" -> *sem = 1
        STLINE  TS_t33pause            ; PAUSE -> TA33 runs & halts
        STLINE  TS_t33va
        lda     TOSL
        cmp     #1
        bne     st_t33fail
        XCALL W_DROP
        bra     st_t33done
st_t33fail:
        jsr     st_fail
st_t33done:
        ; --- T34: MS delay ---
        ; MAIN sleeps via "50 MS": the scheduler busy-waits on the
        ; 100Hz timer until wake_at, so t2 - t1 >= 50. The timer is
        ; real-time (SDL_GetTicks) even headless. t1 is stashed in
        ; DP0 ($10/$11), which survives EXEC_LINE/NUMBER (they
        ; clobber SCR1-SCR4).
        lda     #34
        sta     CURTEST
        jsr     GET_MS                ; SV = ms (t1)
        lda     SVL
        sta     DP0L
        lda     SVH
        sta     DP0H
        STLINE  TS_t34ms              ; 50 MS
        jsr     GET_MS                ; SV = ms (t2)
        sec
        lda     SVL
        sbc     DP0L
        sta     SCR1                  ; diff lo
        lda     SVH
        sbc     DP0H
        sta     SCR2                  ; diff hi
        lda     SCR2
        bne     st_t34ok              ; diff >= 256ms: definitely >= 50
        lda     SCR1
        cmp     #50
        bcc     st_t34fail
st_t34ok:
        bra     st_t34done
st_t34fail:
        jsr     st_fail
st_t34done:
        ; --- T35: the boot task's priority is 10 in BOTH bytes.
        ; FORTH_INIT used to store #10 into the high byte too,
        ; making MAIN's priority $0A0A instead of 10. ---
        lda     #35
        sta     CURTEST
        lda     MAIN_TCB+TCB_PRIO
        cmp     #10
        bne     st_t35fail
        lda     MAIN_TCB+TCB_PRIO+1
        bne     st_t35fail
        bra     st_t35done
st_t35fail:
        jsr     st_fail
st_t35done:
        ; --- T36: ht_unlink (the W_TASK_HALT list surgery, driven
        ; directly without the scheduler). a) a CUR that merely
        ; shares the head's LOW byte must be rejected -- the head
        ; check is 16-bit; a low-byte-only compare clobbers
        ; FIRST_TASK with the foreign ->next. b) the mid-list
        ; splice still removes a task that is not the head. ---
        lda     #36
        sta     CURTEST
        ; a) fake TCB on a free page, NEXT = 0; CUR = fake with MAIN's
        ; low byte (so ht_unlink's 16-bit head check is exercised: a
        ; low-byte-only compare would mistake the fake for the head).
        ; The page is DPH+$10, not a fixed $3F: MAIN_TCB is reserved
        ; below DICT_END, so it always sits below DP, and the runtime
        ; dictionary only grows up from DICT_END. A page $1000 above
        ; the dictionary's current top is therefore free RAM (the
        ; editor store starts at $8000, far above) and can never
        ; alias MAIN_TCB -- whatever address the image grows to. (The
        ; old fixed $3F broke once the self-test image grew past it.)
        lda     #<MAIN_TCB
        sta     SCR1                    ; lo byte: shared with the fake
        lda     DPH
        clc
        adc     #$10
        sta     SCR2                    ; fake page: above the dictionary
        clc
        lda     SCR1
        adc     #TCB_NEXT
        sta     SCR3
        lda     SCR2
        adc     #0
        sta     SCR4                    ; SCR3/4 = &fake->next
        ldy     #0
        lda     #0
        sta     (SCR3),Y
        iny
        sta     (SCR3),Y                ; fake->next = 0
        lda     SCR1
        sta     CUR_TASK
        lda     SCR2
        sta     CUR_TASK+1
        jsr     ht_unlink               ; must be a no-op
        lda     FIRST_TASK
        cmp     #<MAIN_TCB
        FAILJMP  st_t36fail
        lda     FIRST_TASK+1
        cmp     #>MAIN_TCB
        FAILJMP  st_t36fail
        ; b) build [Y, X, MAIN]: two tasks, both added (prio 10 <=
        ; head's 10 -> head-insert each time); X ends up mid-list
        lda     #<W_DROP
        sta     SVL
        lda     #>W_DROP
        sta     SVH
        jsr     PUSH                    ; xt (never executed here)
        XCALL W_CREATE_TASK             ; TOS = task_X
        lda     TOSL
        sta     DP0L                    ; stash task_X (DP0 free: T34 done)
        lda     TOSH
        sta     DP0H
        XCALL W_ADD_TASK                ; list [X, MAIN]
        lda     #<W_DROP
        sta     SVL
        lda     #>W_DROP
        sta     SVH
        jsr     PUSH
        XCALL W_CREATE_TASK             ; TOS = task_Y
        lda     TOSL
        sta     T33A                    ; stash task_Y (T33 free)
        lda     TOSH
        sta     T33A+1
        XCALL W_ADD_TASK                ; list [Y, X, MAIN]
        ; unlink X (mid-list): the walk must splice it out
        lda     DP0L
        sta     CUR_TASK
        lda     DP0H
        sta     CUR_TASK+1
        jsr     ht_unlink
        lda     FIRST_TASK
        cmp     T33A                    ; head must be Y now
        FAILJMP  st_t36fail
        lda     FIRST_TASK+1
        cmp     T33A+1
        FAILJMP  st_t36fail
        ; Y->next must be MAIN (X spliced out cleanly)
        clc
        lda     T33A
        adc     #TCB_NEXT
        sta     SCR1
        lda     T33A+1
        adc     #0
        sta     SCR2
        ldy     #0
        lda     (SCR1),Y
        cmp     #<MAIN_TCB
        FAILJMP  st_t36fail
        iny
        lda     (SCR1),Y
        cmp     #>MAIN_TCB
        FAILJMP  st_t36fail
        ; cleanup: unlink Y through the head path, restore CUR = MAIN
        lda     T33A
        sta     CUR_TASK
        lda     T33A+1
        sta     CUR_TASK+1
        jsr     ht_unlink               ; head path: FIRST = Y->next
        lda     FIRST_TASK
        cmp     #<MAIN_TCB
        FAILJMP  st_t36fail
        lda     FIRST_TASK+1
        cmp     #>MAIN_TCB
        FAILJMP  st_t36fail
        lda     #<MAIN_TCB
        sta     CUR_TASK
        lda     #>MAIN_TCB
        sta     CUR_TASK+1
        bra     st_t36done
st_t36fail:
        jsr     st_fail
st_t36done:
        ; --- T37: TYPE consumes both cells and terminates for every
        ; u. The old loop's "cpy SVH" exit never fired for 1 <= u <=
        ; 255 (SVH == 0) and ran away; it also left the addr on the
        ; stack. 55 pushed below must come back as TOS. ---
        lda     #37
        sta     CURTEST
        STLINE  TS_t37def               ; VARIABLE T37V
        STLINE  TS_t37type              ; 55 T37V 2 TYPE
        lda     TOSL
        cmp     #55
        bne     st_t37fail
        XCALL W_DROP
        bra     st_t37done
st_t37fail:
        jsr     st_fail
st_t37done:
        ; --- T38: ED_MOVDN's end-pointer advance is a FULL 16-bit
        ; add. It used to add only EDCNT's low byte (inc EDSRC+1 on
        ; carry, never adding EDCNT+1), so for counts >= 256 the end
        ; pointers landed 256 bytes short and the backwards copy moved
        ; the wrong block. Move 261 ($0105) bytes src -> dst (dst =
        ; src + $200) in DP-relative scratch and verify the moved
        ; block + restored pointers. Scratch = the first page entirely
        ; above DP: DP is the runtime allocation top (words and task
        ; TCBs grow upward from it) and T38 allocates nothing, so that
        ; page and the three above it are free heap. A FIXED address
        ; here is a landmine: when T49 grew the image, boot DP rose
        ; $137 and the dictionary reached into the old $4800 scratch,
        ; so the zeroing clobbered live dictionary entries and every
        ; later FIND failed (?E flood, T39-T48 all failed). DP-relative
        ; scratch stays clear at any image size (it only needs to stay
        ; below the $8000 editor store, a huge margin). ---
        lda     #38
        sta     CURTEST
        ; SCR3 = SCR1/2 = (DPH+1)<<8 = first page strictly above DP.
        ; SCR3 survives ED_MOVDN (it clobbers only A/X/Y), so the
        ; base stays available for the verify/restore checks.
        lda     DPH
        clc
        adc     #1
        sta     SCR3
        sta     SCR2
        stz     SCR1
        ; zero base..base+$3FF (4 pages) via the SCR1/2 pointer
        ldx     #4
t38_zp: ldy     #0
        lda     #0
t38_zl: sta     (SCR1),Y
        iny
        bne     t38_zl
        inc     SCR2
        dex
        bne     t38_zp
        ; src block base..base+$104 (261 bytes): pattern $50+i
        lda     SCR3
        sta     SCR2
        ldy     #0
t38_p1: tya
        clc
        adc     #$50
        sta     (SCR1),Y
        iny
        bne     t38_p1
        inc     SCR2                    ; base+$100
        ldy     #0
t38_p2: tya
        clc
        adc     #$50
        sta     (SCR1),Y
        iny
        cpy     #5
        bne     t38_p2
        ; EDSRC = base, EDDST = base+$200 (above src), EDCNT = $0105
        stz     EDSRC
        lda     SCR3
        sta     EDSRC+1
        stz     EDDST
        lda     SCR3
        clc
        adc     #2
        sta     EDDST+1
        lda     #$05
        sta     EDCNT
        lda     #$01
        sta     EDCNT+1
        jsr     ED_MOVDN
        ; verify dst block base+$200..base+$304 == pattern $50+i
        lda     SCR3
        clc
        adc     #2
        sta     SCR2
        ldy     #0
t38_v1: tya
        clc
        adc     #$50
        cmp     (SCR1),Y
        bne     st_t38fail
        iny
        bne     t38_v1
        inc     SCR2                    ; base+$300
        ldy     #0
t38_v2: tya
        clc
        adc     #$50
        cmp     (SCR1),Y
        bne     st_t38fail
        iny
        cpy     #5
        bne     t38_v2
        ; pointers must be restored to their start values
        lda     EDSRC
        bne     st_t38fail
        lda     EDSRC+1
        cmp     SCR3                    ; = base
        bne     st_t38fail
        lda     EDDST
        bne     st_t38fail
        lda     EDDST+1
        sec
        sbc     SCR3                    ; = base + $200
        cmp     #$02
        bne     st_t38fail
        bra     st_t38done
st_t38fail:
        jsr     st_fail
st_t38done:
        ; --- T39: the WORDS list exceeds 256 bytes. WORDS_BUILD's
        ; walker and W_WORDS must handle a list longer than the old
        ; 8-bit WRDBUF index, which wrapped/truncated at 256. By now
        ; T21-T37 have defined runtime words (DOUBLE QUAD TADD T28V
        ; T30 VA32 VB32 ORD32 VC32 TA32 TB32 VA33 SEM TA33 T37V), so
        ; the built list is > 256 bytes. Checks:
        ; (a) the 16-bit length has a nonzero high byte (> 255);
        ; (b) the walk reached the OLDEST word: the list ends with
        ;     " +" -- a wrapping/truncating walker cannot;
        ; (c) W_WORDS (streaming, bufferless) leaves the data stack
        ;     untouched: sentinel 77 below it survives. ---
        lda     #39
        sta     CURTEST
        jsr     WORDS_BUILD             ; WBSDAT = list, WBCNT = length
        lda     WBCNTH
        beq     st_t39fail              ; (a) list must exceed 255 bytes
        ; (b) the last two built bytes must be " +" (space + oldest)
        sec
        lda     WBCNTL
        sbc     #2
        sta     SCR1
        lda     WBCNTH
        sbc     #0                      ; SCR1/2 = WBCNT - 2. The two
        sta     SCR2                    ; SBCs stay adjacent (the STA
        clc                             ; between them is flag-safe), so
        lda     #<WBSDAT               ; the borrow survives into the
        adc     SCR1                    ; high byte -- and both halves
        sta     SCR1                    ; get stored before use.
        lda     #>WBSDAT
        adc     SCR2
        sta     SCR2                    ; SCR1/2 = &list[WBCNT-2]
        ldy     #0
        lda     (SCR1),Y
        cmp     #' '
        bne     st_t39fail
        iny
        lda     (SCR1),Y
        cmp     #'+'
        bne     st_t39fail
        ; (c) W_WORDS must not touch the data stack
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                    ; TOS = 77 (sentinel)
        XCALL W_WORDS                   ; stream the list; ends via
                                        ; W_CR -> NEXT -> W_RETURN rts
        lda     TOSL
        cmp     #77
        bne     st_t39fail
        lda     TOSH
        bne     st_t39fail
        bra     st_t39done
st_t39fail:
        jsr     st_fail
st_t39done:
        ; --- T40: graphics primitives (API group 5, plus the 2,12
        ; clear). Sentinel 77 sits below every argument; each graphics
        ; word must consume only its own arguments (leaving 77 on TOS)
        ; and leave API_ERROR == 0 (the dispatcher clears it, and the
        ; group-5 draw entries never set it). All coordinates are inside
        ; the graphics screen, so nothing clips into an error. CLS is
        ; group 2 fn 12 (CONClearScreen erases graphics + console); the
        ; debug-port banner is group 1 fn 10, so it survives the clear. ---
        lda     #40
        sta     CURTEST
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                    ; TOS = 77 (sentinel)
        STLINE  TS_t40color             ; 1 COLOR
        lda     API_ERROR
        bne     st_t40fail
        STLINE  TS_t40plot              ; 10 20 PLOT
        lda     API_ERROR
        bne     st_t40fail
        STLINE  TS_t40line              ; 0 0 50 50 LINE
        lda     API_ERROR
        bne     st_t40fail
        STLINE  TS_t40rect              ; 5 5 20 20 RECT
        lda     API_ERROR
        bne     st_t40fail
        STLINE  TS_t40ell               ; 30 30 60 60 ELLIPSE
        lda     API_ERROR
        bne     st_t40fail
        STLINE  TS_t40cls               ; CLS (2,12)
        lda     API_ERROR
        bne     st_t40fail
        ; the sentinel must still be on TOS (no word popped it)
        lda     TOSL
        cmp     #77
        bne     st_t40fail
        lda     TOSH
        bne     st_t40fail
        XCALL W_DROP                    ; drop the sentinel, leave stack as found
        bra     st_t40done
st_t40fail:
        jsr     st_fail
st_t40done:
        ; --- T41: sprite primitives (API group 6). Sentinel 77 below
        ; everything; SPR-RESET / SPR-SET / SPR-HIT / SPR-HIDE must all
        ; leave API_ERROR == 0 and 77 on TOS. On a bare emulator
        ; gfxObjectMemory is EMPTY, so SPR-SET with a real image id
        ; returns error 2 -- the test therefore passes the $80 (decimal
        ; 128) "no update" image sentinel, which is valid and still
        ; moves the sprite (the zero-size draw is a safe no-op). To keep
        ; the test from being vacuous it reads the sprite position back
        ; (6,5) and checks it really landed at (100, 80): that catches a
        ; swapped x/y or wrong param offset, which an error-only check
        ; would miss. SPR-HIT returns 0 (sprite 1 was never shown). ---
        lda     #41
        sta     CURTEST
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                    ; TOS = 77 (sentinel)
        STLINE  TS_t41reset             ; SPR-RESET
        lda     API_ERROR
        FAILJMP st_t41fail
        STLINE  TS_t41set               ; 0 100 80 128 0 SPR-SET
        lda     API_ERROR
        FAILJMP st_t41fail
        ; read sprite 0 back: 6,5 with param0 = 0 -> xc/yc in param1..4
        stz     API_PARAMS+0
        lda     #5
        sta     API_FUNCTION
        lda     #GRP_SPRITES
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_ERROR
        FAILJMP st_t41fail
        lda     API_PARAMS+1
        cmp     #100                    ; x low
        FAILJMP st_t41fail
        lda     API_PARAMS+2
        FAILJMP st_t41fail              ; x high = 0
        lda     API_PARAMS+3
        cmp     #80                     ; y low
        FAILJMP st_t41fail
        lda     API_PARAMS+4
        FAILJMP st_t41fail              ; y high = 0
        STLINE  TS_t41hit               ; 0 1 8 SPR-HIT (flag -> stack)
        lda     API_ERROR
        FAILJMP st_t41fail
        XCALL W_DROP                    ; drop the hit flag
        STLINE  TS_t41hide              ; 0 SPR-HIDE
        lda     API_ERROR
        FAILJMP st_t41fail
        ; the sentinel must still be on TOS
        lda     TOSL
        cmp     #77
        FAILJMP st_t41fail
        lda     TOSH
        FAILJMP st_t41fail
        XCALL W_DROP
        bra     st_t41done
st_t41fail:
        jsr     st_fail
st_t41done:
        ; --- T42: sound primitives (API group 8). Sentinel 77 below
        ; everything; SND-RESET / BEEP / SFX / NOTE / SND-CH-RESET must
        ; all leave API_ERROR == 0 and 77 on TOS. The channel count is
        ; the compile-time CHANNEL_COUNT (4), so channel 0 is valid even
        ; headless, and SFX 1 < SFX_COUNT (24). These are fire-and-forget
        ; queue operations -- nothing blocks, and BEEP (8,3) is a no-op
        ; off-PICO. NOTE covers the 8,4 queue path the doc's smoke test
        ; omits. ---
        lda     #42
        sta     CURTEST
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                    ; TOS = 77 (sentinel)
        STLINE  TS_t42sreset            ; SND-RESET
        lda     API_ERROR
        FAILJMP st_t42fail
        STLINE  TS_t42beep              ; BEEP
        lda     API_ERROR
        FAILJMP st_t42fail
        STLINE  TS_t42sfx               ; 0 1 SFX
        lda     API_ERROR
        FAILJMP st_t42fail
        STLINE  TS_t42note              ; 0 440 10 0 NOTE
        lda     API_ERROR
        FAILJMP st_t42fail
        STLINE  TS_t42chreset           ; 0 SND-CH-RESET
        lda     API_ERROR
        FAILJMP st_t42fail
        ; the sentinel must still be on TOS
        lda     TOSL
        cmp     #77
        FAILJMP st_t42fail
        lda     TOSH
        FAILJMP st_t42fail
        XCALL W_DROP
        bra     st_t42done
st_t42fail:
        jsr     st_fail
st_t42done:
        ; --- T43: cooperative idle yield (Phase 9). BG43 (priority 5)
        ; increments BG_CNT three times, yielding with 10 MS between
        ; increments, then halts. MAIN waits in the same KEY?/DROP/
        ; PAUSE shape the cooperative READ_LINE uses, until BG_CNT ==
        ; 3. The safety counter (T43B, cap 2048 iterations) makes a
        ; broken BG43 FAIL instead of hanging the 8s harness. Sentinel
        ; 77 sits below everything: MAIN suspends and resumes through
        ; MAIN_TCB inside the wait loop, so it must survive the context
        ; switches (BG43 runs on its own TCB stack). ---
        lda     #43
        sta     CURTEST
        STLINE  TS_t43var              ; VARIABLE BG_CNT; BG_CNT -> &BG_CNT
        lda     TOSL
        sta     T43A
        lda     TOSH
        sta     T43A+1
        XCALL W_DROP
        STLINE  TS_t43bg               ; : BG43 BEGIN ... 3 = UNTIL ;
        stz     T43B                   ; safety counter = 0
        stz     T43B+1
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                   ; TOS = 77 (sentinel)
        STLINE  TS_t43spawn            ; ' BG43 5 SPAWN -> task_addr
        XCALL W_DROP                   ; drop task_addr: sentinel on TOS
st_t43loop:
        XCALL W_KEYQ                   ; KEY? -> c (headless: always 0)
        XCALL W_DROP                   ; drop c
        XCALL W_PAUSE                  ; yield; resume via W_RETURN rts
        ldy     #0
        lda     (T43A),Y               ; BG_CNT
        cmp     #3
        beq     st_t43fin
        inc     T43B                   ; safety counter++
        bne     st_t43chk
        inc     T43B+1
st_t43chk:
        lda     T43B+1
        cmp     #8
        bcs     st_t43fail             ; > 2048 iterations: BG43 stuck
        bra     st_t43loop
st_t43fin:
        lda     TOSL                   ; sentinel must survive
        cmp     #77
        FAILJMP st_t43fail
        lda     TOSH
        FAILJMP st_t43fail
        XCALL W_DROP                   ; drop the sentinel
        bra     st_t43done
st_t43fail:
        jsr     st_fail
st_t43done:
        ; --- T44: W_RLCHAR unit test (Phase 9 input-handler fix).
        ; Feeds 'A' 'B' $08 (backspace) 'C' $0D (Enter) through the
        ; cooperative line character handler: the four non-Enter chars
        ; must each return flag 0, Enter must return exactly 1. 'B' is
        ; appended then erased, so the TIB ends up [2,'A','C'],
        ; TIBLEN == 2, INOFF == 1. The buggy build pushed the typed
        ; char out of SV (PUSH reads SV, not A), so the first char's
        ; "flag" was non-zero and RDLDEF ended on the first
        ; keystroke. Sentinel 77 sits below the whole exchange. ---
        lda     #44
        sta     CURTEST
        stz     TIBBASE                 ; empty line
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                    ; TOS = 77 (sentinel)
        lda     #'A'                    ; 'A': append, flag 0
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        XCALL   W_RLCHAR
        lda     TOSL
        FAILJMP st_t44fail              ; flag must be 0
        lda     TOSH
        FAILJMP st_t44fail
        XCALL   W_DROP                  ; drop flag: sentinel on TOS
        lda     #'B'                    ; 'B': append, flag 0
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        XCALL   W_RLCHAR
        lda     TOSL
        FAILJMP st_t44fail
        lda     TOSH
        FAILJMP st_t44fail
        XCALL   W_DROP
        lda     #8                      ; backspace: remove 'B', flag 0
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        XCALL   W_RLCHAR
        lda     TOSL
        FAILJMP st_t44fail
        lda     TOSH
        FAILJMP st_t44fail
        XCALL   W_DROP
        lda     #'C'                    ; 'C': append, flag 0
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        XCALL   W_RLCHAR
        lda     TOSL
        FAILJMP st_t44fail
        lda     TOSH
        FAILJMP st_t44fail
        XCALL   W_DROP
        lda     #13                     ; Enter: flag 1, line complete
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH
        XCALL   W_RLCHAR
        lda     TOSL
        cmp     #1
        FAILJMP st_t44fail              ; flag must be exactly 1
        lda     TOSH
        FAILJMP st_t44fail
        XCALL   W_DROP                  ; drop flag: sentinel on TOS
        lda     TIBBASE                 ; length = 2
        cmp     #2
        FAILJMP st_t44fail
        lda     TIBBASE+1               ; 'A' survived the backspace
        cmp     #'A'
        FAILJMP st_t44fail
        lda     TIBBASE+2               ; 'C'
        cmp     #'C'
        FAILJMP st_t44fail
        lda     TIBLEN
        cmp     #2
        FAILJMP st_t44fail
        lda     INOFF
        cmp     #1
        FAILJMP st_t44fail
        ; the sentinel must still be on TOS
        lda     TOSL
        cmp     #77
        FAILJMP st_t44fail
        lda     TOSH
        FAILJMP st_t44fail
        XCALL   W_DROP
        bra     st_t44done
st_t44fail:
        jsr     st_fail
st_t44done:

        ; --- T45: DRAW_LOGO smoke test (Phase 10). The renderer walks
        ; the whole logo table through ~35 group-5 dispatches; the
        ; kernel must come back with API_ERROR == 0 (DSPHandler clears
        ; DERROR on entry and the graphics handlers never set it) and
        ; must not touch the data stack -- sentinel 77 has to survive.
        ; Drawing is idempotent: st_pp_done clears the screen and
        ; redraws the logo after the self-test. NOTE: API_ERROR == 0
        ; cannot catch a wrong function mapping (the dl_solo bug:
        ; sending solo opcodes raw made colour go to fn 1
        ; GFXSetDefaults, leaving pixelXor stale so every draw came
        ; out black -- invisible). Framebuffer visibility is verified
        ; out-of-band by reading the emulator's graphicsMemory. ---
        lda     #45
        sta     CURTEST
        lda     #77
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                    ; TOS = 77 (sentinel)
        jsr     DRAW_LOGO
        lda     API_ERROR
        bne     st_t45fail
        lda     TOSL
        cmp     #77
        bne     st_t45fail
        lda     TOSH
        bne     st_t45fail
        XCALL   W_DROP                  ; drop the sentinel
        bra     st_t45done
st_t45fail:
        jsr     st_fail
st_t45done:

        ; --- T46: INCLUDE interprets a text file. Write a fixture
        ; defining two words -- line 1 CR-terminated, line 2
        ; LF-terminated, so both separators are exercised -- INCLUDE
        ; it, then run both words: INCTEST must push 42 and INCTEST2
        ; (which calls INCTEST) must push 50. The sentinel 77 under
        ; TOS is the negative control: with INCLUDE broken, FIND
        ; fails, ?E prints and the sentinel stays on TOS. ---
        lda     #46
        sta     CURTEST
        STWR    TS_incn, TS_inctext, TS_inctlen ; write the fixture file
        bne     st_t46nf
        lda     #77
        jsr     st_pushv                  ; sentinel: stays on TOS on fail
        STLINE  TS_incl                   ; INCLUDE FORTHINC
        STLINE  TS_run1                   ; INCTEST -> 42
        lda     TOSL
        cmp     #42
        bne     st_t46nf
        lda     TOSH
        bne     st_t46nf
        XCALL   W_DROP                    ; drop the 42
        STLINE  TS_run2                   ; INCTEST2 -> 50
        lda     TOSL
        cmp     #50
        bne     st_t46nf
        lda     TOSH
        bne     st_t46nf
        XCALL   W_DROP                    ; drop the 50
        lda     TOSL
        cmp     #77                       ; sentinel must have survived
        bne     st_t46nf
        XCALL   W_DROP                    ; drop the sentinel
        bra     st_t46done
st_t46nf:
        jsr     st_fail
st_t46done:

        ; --- T47: INCLUDE edge cases. Fixture 1 (FORTH47) exercises
        ; CRLF (the LF half leaves an empty line that must be
        ; skipped), a nested INCLUDE (refused with ?F while the outer
        ; scan continues) and an over-long line (260 chars: reported
        ; ?E, skipped without running, STATE stays clean). Fixture 2
        ; (FORTH47B) ends mid-definition: the half-built word must be
        ; rolled back (DP/LAST unchanged, STATE cleared) and its name
        ; must not resolve any more. ---
        lda     #47
        sta     CURTEST
        STWR    TS_47n, TS_47text, TS_47len
        FAILJMP st_t47nf
        lda     #77
        jsr     st_pushv                  ; sentinel: stays on TOS on fail
        STLINE  TS_47incl                 ; INCLUDE FORTH47: defines
        lda     TOSL                      ; INC47A/B and must leave the
        cmp     #77                       ; sentinel untouched
        FAILJMP st_t47nf
        STLINE  TS_47run1                 ; INC47A -> 7
        lda     TOSL
        cmp     #7
        FAILJMP st_t47nf
        lda     TOSH
        FAILJMP st_t47nf
        XCALL   W_DROP
        STLINE  TS_47run2                 ; INC47B -> 8: the nested and
        lda     TOSL                      ; over-long lines did not
        cmp     #8                        ; disturb the scan
        FAILJMP st_t47nf
        lda     TOSH
        FAILJMP st_t47nf
        XCALL   W_DROP
        lda     TOSL
        cmp     #77                       ; sentinel must have survived
        FAILJMP st_t47nf
        XCALL   W_DROP
        ; fixture 2: truncated definition
        STWR    TS_47bn, TS_47btext, TS_47blen
        FAILJMP st_t47nf
        XCALL   W_HERE                    ; DP before the include
        lda     TOSL
        sta     T47DP1                    ; (SCR1/SCR2 would be clobbered
        lda     TOSH                      ; by the file's compilation)
        sta     T47DP2
        XCALL   W_DROP
        STLINE  TS_47inclb                ; INCLUDE FORTH47B
        lda     STATE                     ; compile mode must not leak
        FAILJMP st_t47nf
        XCALL   W_HERE                    ; DP after: rolled back
        lda     TOSL
        cmp     T47DP1
        FAILJMP st_t47nf
        lda     TOSH
        cmp     T47DP2
        FAILJMP st_t47nf
        XCALL   W_DROP
        lda     #77
        jsr     st_pushv                  ; sentinel: INC47D was rolled
        STLINE  TS_47run4                 ; back out with the whole
        lda     TOSL                      ; file, so it must not
        cmp     #77                       ; resolve -- the sentinel
        FAILJMP st_t47nf                  ; stays on TOS
        lda     TOSH
        FAILJMP st_t47nf
        XCALL   W_DROP
        bra     st_t47done
st_t47nf:
        jsr     st_fail
st_t47done:

        ; --- T48: ED_RUN interprets the editor text store ---
        ; SHIFT+ENTER in EDIT makes the kernel editor return EX_EXIT,
        ; and ed_exit runs every stored line through ED_RUN (the editor
        ; FSM itself needs live keys, so drive ED_RUN directly here).
        ; Fixture: a two-line definition ": T48WORD" / "1 2 + ;" plus
        ; a blank line (must be skipped). ED_RUN must clear STATE on
        ; entry, and the compiled word must resolve and run.
        lda     #48
        sta     CURTEST
        lda     #1                      ; ED_RUN must clear compile mode
        sta     STATE                   ; even when entered in it
        lda     #3                      ; three lines in the store
        sta     EDLCNT
        lda     #0                      ; 16-bit count: high byte = 0
        sta     EDLCNT+1
        lda     #<EDTXTBASE+19          ; 1+9+1+7+1 bytes of store
        sta     EDTXTEND
        lda     #>EDTXTBASE+19
        sta     EDTXTEND+1
        lda     #9                      ; line 1: ": T48WORD"
        sta     EDTXTBASE+0
        ldx     #0
t48_l1:
        lda     TS_48L1,X
        sta     EDTXTBASE+1,X
        inx
        cpx     #9
        bne     t48_l1
        lda     #7                      ; line 2: "1 2 + ;"
        sta     EDTXTBASE+10
        ldx     #0
t48_l2:
        lda     TS_48L2,X
        sta     EDTXTBASE+11,X
        inx
        cpx     #7
        bne     t48_l2
        lda     #0                      ; line 3: blank (skipped)
        sta     EDTXTBASE+18
        jsr     ED_RUN                  ; interpret the whole store
        lda     STATE                   ; the ";" closed the definition:
        bne     st_t48nf                ; back in interpret mode
        STLINE  TS_48run                ; "T48WORD" resolves and runs:
        lda     TOSL                    ; 1 2 + leaves 3 on the stack
        cmp     #3
        FAILJMP st_t48nf
        lda     TOSH
        bne     st_t48nf
        XCALL   W_DROP
        bra     st_t48done
st_t48nf:
        jsr     st_fail
st_t48done:

        ; --- T49: ANS store semantics -- '!' ( x addr -- ) and
        ; 'C!' ( c addr -- ): value deeper, address on top; each must
        ; consume exactly two cells. Native XCALLs pin the stack
        ; balance (STLINE/compile clobbers SCR1/SCR2); STLINE runs the
        ; threaded path through WORD/FIND/EXEC. Also pins PRIO!/SEM!
        ; in the same ANS shape (value deeper, address on top). ---
        lda     #49
        sta     CURTEST
        lda     DSPL
        sta     SCR1                  ; baseline DSP
        lda     DSPH
        sta     SCR2
        lda     #$34
        sta     SVL                   ; x = $1234: both bytes non-zero,
        lda     #$12                  ; so the 16-bit little-endian
        sta     SVH                   ; order is provable
        jsr     PUSH
        lda     #<TSTVAR
        sta     SVL
        lda     #>TSTVAR
        sta     SVH
        jsr     PUSH                  ; addr = &TSTVAR (on top)
        XCALL   W_STORE               ; TSTVAR := $1234
        lda     TSTVAR
        cmp     #$34                  ; low byte
        FAILJMP st_t49nf
        lda     TSTVAR+1
        cmp     #$12                  ; high byte (LE order proven)
        FAILJMP st_t49nf
        lda     DSPL
        cmp     SCR1                  ; both cells consumed
        FAILJMP st_t49nf
        lda     DSPH
        cmp     SCR2
        FAILJMP st_t49nf
        ; C! ( c addr -- ): one byte stored, two cells consumed.
        ; TSTVAR+1 holds $12 from the '!' above, so a buggy 16-bit
        ; C! (which would write $56 over it) cannot pass.
        lda     DSPL
        sta     SCR1
        lda     DSPH
        sta     SCR2
        lda     #$AB
        sta     SVL                   ; c = $56AB (high byte irrelevant:
        lda     #$56                  ; C! must store TOSL only)
        sta     SVH
        jsr     PUSH
        lda     #<TSTVAR
        sta     SVL
        lda     #>TSTVAR
        sta     SVH
        jsr     PUSH                  ; addr (on top)
        XCALL   W_CSTORE              ; TSTVAR low byte := $AB
        lda     TSTVAR
        cmp     #$AB
        FAILJMP st_t49nf
        lda     TSTVAR+1              ; still $12 -- byte-wise store
        cmp     #$12
        FAILJMP st_t49nf
        lda     DSPL
        cmp     SCR1
        FAILJMP st_t49nf
        lda     DSPH
        cmp     SCR2
        FAILJMP st_t49nf
        ; PRIO! ( prio task_addr -- ): same ANS shape. W_PRIO_SET
        ; uses SCR1/SCR2 as pointer scratch, so the baseline goes to
        ; T49BPL/H; T49TCB is a boot-zeroed fake TCB in CI data.
        lda     DSPL
        sta     T49BPL
        lda     DSPH
        sta     T49BPH
        lda     #$03
        sta     SVL                   ; prio = $0203
        lda     #$02
        sta     SVH
        jsr     PUSH                  ; prio (value, deeper)
        lda     #<T49TCB
        sta     SVL
        lda     #>T49TCB
        sta     SVH
        jsr     PUSH                  ; task_addr (on top)
        XCALL   W_PRIO_SET            ; T49TCB+TCB_PRIO := $0203
        lda     T49TCB+TCB_PRIO
        cmp     #$03
        FAILJMP st_t49nf
        lda     T49TCB+TCB_PRIO+1
        cmp     #$02
        FAILJMP st_t49nf
        lda     DSPL
        cmp     T49BPL                ; both cells consumed
        FAILJMP st_t49nf
        lda     DSPH
        cmp     T49BPH
        FAILJMP st_t49nf
        ; SEM! ( sem_addr task_addr -- ): same ANS shape; TCB_SEM.
        lda     DSPL
        sta     T49BPL
        lda     DSPH
        sta     T49BPH
        lda     #$21
        sta     SVL                   ; sem_addr = $4321
        lda     #$43
        sta     SVH
        jsr     PUSH                  ; sem_addr (value, deeper)
        lda     #<T49TCB
        sta     SVL
        lda     #>T49TCB
        sta     SVH
        jsr     PUSH                  ; task_addr (on top)
        XCALL   W_SEM_SET             ; T49TCB+TCB_SEM := $4321
        lda     T49TCB+TCB_SEM
        cmp     #$21
        FAILJMP st_t49nf
        lda     T49TCB+TCB_SEM+1
        cmp     #$43
        FAILJMP st_t49nf
        lda     DSPL
        cmp     T49BPL
        FAILJMP st_t49nf
        lda     DSPH
        cmp     T49BPH
        FAILJMP st_t49nf
        ; threaded path: VARIABLE + '!'/@' and 'C!'/'C@'
        STLINE  TS_49var              ; VARIABLE T49V
        STLINE  TS_49store            ; 42 T49V !
        STLINE  TS_49fetch            ; T49V @ -> TOS = 42
        lda     TOSL
        cmp     #42
        FAILJMP st_t49nf
        lda     TOSH
        FAILJMP st_t49nf
        XCALL   W_DROP
        STLINE  TS_49cstore           ; 171 T49V C!
        STLINE  TS_49cfetch           ; T49V C@ -> TOS = 171
        lda     TOSL
        cmp     #171
        FAILJMP st_t49nf
        lda     TOSH
        FAILJMP st_t49nf
        XCALL   W_DROP
        bra     st_t49done
st_t49nf:
        jsr     st_fail
st_t49done:

        ; --- T50: < ( a b -- flag ) unsigned: the compare must test
        ; a < b, not b < a (an early version had the operands swapped
        ; and 3 5 U< returned 0). Threaded: STLINE runs each line
        ; through WORD/FIND/EXEC; the flag returns as TOS (1/0, high
        ; byte always 0). 3 5 / 5 3 / 5 5 cover the equal-high-byte
        ; branch; 1 256 ($0001 < $0100) covers the high-byte branch. ---
        lda     #50
        sta     CURTEST
        STLINE  TS_50lt              ; 3 5 U< -> 1
        lda     TOSL
        cmp     #1
        FAILJMP st_t50nf
        lda     TOSH
        FAILJMP st_t50nf
        XCALL   W_DROP
        STLINE  TS_50gt              ; 5 3 U< -> 0
        lda     TOSL
        cmp     #0
        FAILJMP st_t50nf
        lda     TOSH
        cmp     #0
        FAILJMP st_t50nf
        XCALL   W_DROP
        STLINE  TS_50eq              ; 5 5 U< -> 0
        lda     TOSL
        cmp     #0
        FAILJMP st_t50nf
        lda     TOSH
        cmp     #0
        FAILJMP st_t50nf
        XCALL   W_DROP
        STLINE  TS_50hi              ; 1 256 U< -> 1 ($0001 < $0100)
        lda     TOSL
        cmp     #1
        FAILJMP st_t50nf
        lda     TOSH
        FAILJMP st_t50nf
        XCALL   W_DROP
        bra     st_t50done
st_t50nf:
        jsr     st_fail
st_t50done:

        ; --- T51: [ ] compile-state switching. [ is IMMEDIATE: at
        ; compile time EXEC_INDIRECT runs it (STATE := 0) so the words
        ; that follow are interpreted; at top level the immediate-skip
        ; makes it a harmless no-op. ] is threaded (EXEC_XT from
        ; interpret level): STATE := 1, compilation resumes.
        ; Part A proves the switch by timing: [ 42 T51V ! ] must store
        ; at COMPILE time (a build without [ ] compiles 42 T51V !
        ; instead and T51V stays 0, so the fetch fails). Part B proves
        ; ' resolves inside [ ] AND is repeatable: the tick compiles
        ; as [W_LIT][xt], the 5 SPAWN DROP tail launches T51INC
        ; (T51CNT := 1), then T51FN2 runs a SECOND time (T51CNT := 2)
        ; -- a compile-time push would leave the stack empty for the
        ; second run and SPAWN would underflow onto a garbage xt.
        ; Each run is polled with the T43 safety-cap shape (T51B,
        ; cap 2048). Part C pins top-level [ as a no-op around a
        ; sentinel. ---
        lda     #51
        sta     CURTEST
        STLINE  TS_51var              ; VARIABLE T51V (cell := 0)
        STLINE  TS_51def              ; : T51FN [ 42 T51V ! ] ;
        STLINE  TS_51fetch            ; T51V @ -> TOS = 42: stored at
        lda     TOSL                  ; COMPILE time, not at runtime
        cmp     #42
        FAILJMP st_t51nf
        lda     TOSH
        FAILJMP st_t51nf
        XCALL   W_DROP
        STLINE  TS_51cnt              ; VARIABLE T51CNT T51CNT -> &T51CNT
        lda     TOSL
        sta     T51A
        lda     TOSH
        sta     T51A+1
        XCALL   W_DROP
        STLINE  TS_51inc              ; : T51INC T51CNT @ 1 + T51CNT ! ;
        stz     T51B                  ; safety counter = 0
        stz     T51B+1
        STLINE  TS_51def2             ; : T51FN2 [ ' T51INC ] 5 SPAWN DROP ;
        STLINE  TS_51run2             ; T51FN2 run #1: the [W_LIT][xt]
        st_t51loop:                   ; literal in its body pushes the xt,
                                      ; SPAWN eats [xt 5], DROP the task
        XCALL   W_KEYQ                ; KEY? -> c (headless: always 0)
        XCALL   W_DROP                ; drop c
        XCALL   W_PAUSE               ; yield; T51INC runs & halts
        ldy     #0
        lda     (T51A),Y              ; T51CNT
        cmp     #1
        beq     st_t51fin
        inc     T51B                  ; safety counter++
        bne     st_t51chk
        inc     T51B+1
st_t51chk:
        lda     T51B+1
        cmp     #8
        bcc     st_t51loop               ; under cap: keep polling
        jmp     st_t51fail               ; > 2048 iterations: T51INC stuck
st_t51fin:
        stz     T51B                  ; run #2: fresh safety counter
        stz     T51B+1
        STLINE  TS_51run2             ; run T51FN2 AGAIN -- the xt literal
        st_t51loop2:                 ; pushes a fresh one per execution,
                                      ; so this must work too (a compile-
                                      ; time push would underflow here)
        XCALL   W_KEYQ
        XCALL   W_DROP
        XCALL   W_PAUSE               ; yield; T51INC runs & halts
        ldy     #0
        lda     (T51A),Y              ; T51CNT
        cmp     #2
        beq     st_t51fin2
        inc     T51B
        bne     st_t51chk2
        inc     T51B+1
st_t51chk2:
        lda     T51B+1
        cmp     #8
        bcc     st_t51loop2              ; under cap: keep polling
        jmp     st_t51fail               ; > 2048 iterations: run #2 stuck
st_t51fin2:
        lda     #77                   ; sentinel below the exchange
        sta     SVL
        lda     #0
        sta     SVH
        jsr     PUSH                  ; TOS = 77
        STLINE  TS_51brk              ; [ -> immediate skip, no effect
        lda     TOSL                  ; sentinel must survive
        cmp     #77
        FAILJMP st_t51fail
        lda     TOSH
        FAILJMP st_t51fail
        XCALL   W_DROP
        bra     st_t51done
st_t51nf:
        jsr     st_fail
        bra     st_t51done
st_t51fail:
        jsr     st_fail
st_t51done:

        ; --- T52: ." -- interpret mode must advance past the closing
        ; '"' so the following word (99 / 7) still parses; compile
        ; mode must compile [addr][len][TYPE] so the following
        ; literal (42) still runs when the definition executes.
        lda     #52
        sta     CURTEST
        STLINE  TS_52interp      ; ." HELLO WORLD" 99
        lda     TOSL
        cmp     #99
        FAILJMP st_t52fail
        lda     TOSH
        FAILJMP st_t52fail
        XCALL   W_DROP
        STLINE  TS_52empty      ; ." " 7
        lda     TOSL
        cmp     #7
        FAILJMP st_t52fail
        XCALL   W_DROP
        STLINE  TS_52def       ; : T52MSG ." HELLO" 42 ;
        ; Pin the compile path's stored bytes: string start = DP-11
        ; (string 5 + literal 42 = 4 + W_EXIT 2; header 11 +
        ; jsr DOCOL 3 + [W_DQPRINT] 2 + length byte 1 = 17 bytes
        ; precede the string).
        lda     DPL
        sec
        sbc     #11
        sta     SCRPTL
        lda     DPH
        sbc     #0
        sta     SCRPTH
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #'H'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'E'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'L'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'L'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'O'
        FAILJMP st_t52fail
        STLINE  TS_52run       ; T52MSG -> 42
        lda     TOSL
        cmp     #42
        FAILJMP st_t52fail
        lda     TOSH
        FAILJMP st_t52fail
        XCALL   W_DROP
        ; --- S" : interpret pushes addr (deeper) then len (on top) ---
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_52sqinterp  ; S" HELLO" 99
        lda     TOSL
        cmp     #99
        FAILJMP st_t52fail
        lda     TOSH
        FAILJMP st_t52fail
        lda     DSPL
        cmp     #$EA            ; DATASTK-6 = $BFEA (3 items)
        FAILJMP st_t52fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t52fail
        ldy     #0
        lda     (DSPL),Y       ; NOS cell must be len = 5
        cmp     #5
        FAILJMP st_t52fail
        iny
        lda     (DSPL),Y
        FAILJMP st_t52fail
        iny
        lda     (DSPL),Y       ; addr low = $00 ($C000 buffer)
        FAILJMP st_t52fail
        iny
        lda     (DSPL),Y       ; addr high = $C0
        cmp     #$C0
        FAILJMP st_t52fail
        lda     $C000           ; buffer must hold 'H'
        cmp     #'H'
        FAILJMP st_t52fail
        lda     $C004           ; buffer must hold 'O'
        cmp     #'O'
        FAILJMP st_t52fail
        ; --- two-line: S" HELLO" then TYPE on the next line.
        ; The addr must survive the next line's TIB overwrite
        ; (the $C000 buffer, not the TIB). ---
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_52sqline1   ; S" HELLO"
        lda     TOSL
        cmp     #5
        FAILJMP st_t52fail
        lda     TOSH
        FAILJMP st_t52fail
        lda     DSPL
        cmp     #$EC            ; DATASTK-4 = $BFEC (2 items)
        FAILJMP st_t52fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t52fail
        ldy     #0
        lda     (DSPL),Y       ; NOS cell must be addr low = 0
        FAILJMP st_t52fail
        iny
        lda     (DSPL),Y       ; addr high = $C0
        cmp     #$C0
        FAILJMP st_t52fail
        STLINE  TS_52sqline2   ; TYPE (prints HELLO; stack consumed)
        lda     DSPL
        cmp     #<DATASTK     ; stack back to empty
        FAILJMP st_t52fail
        lda     DSPH
        cmp     #>DATASTK
        FAILJMP st_t52fail
        lda     $C000           ; buffer still 'H' after TYPE line
        cmp     #'H'
        FAILJMP st_t52fail
        lda     $C004
        cmp     #'O'
        FAILJMP st_t52fail
        ; --- S" empty: S" " 7 -> len 0, TOS 7 ---
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_52sqempty   ; S" " 7
        lda     TOSL
        cmp     #7
        FAILJMP st_t52fail
        lda     TOSH
        FAILJMP st_t52fail
        lda     DSPL
        cmp     #$EA
        FAILJMP st_t52fail
        ldy     #0
        lda     (DSPL),Y       ; NOS cell must be len = 0
        FAILJMP st_t52fail
        ; --- S" compile: : T52SQ S" HELLO" 42 ; ---
        STLINE  TS_52sqdef     ; : T52SQ S" HELLO" 42 ;
        lda     DPL
        sec
        sbc     #11
        sta     SCRPTL
        lda     DPH
        sbc     #0
        sta     SCRPTH
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #'H'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'E'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'L'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'L'
        FAILJMP st_t52fail
        iny
        lda     (SCRPTL),Y
        cmp     #'O'
        FAILJMP st_t52fail
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_52sqrun     ; T52SQ -> addr, len, 42
        lda     TOSL
        cmp     #42
        FAILJMP st_t52fail
        lda     TOSH
        FAILJMP st_t52fail
        lda     DSPL
        cmp     #$EA
        FAILJMP st_t52fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t52fail
        ; recompute DP-11 (EXEC_LINE may clobber SCRPT)
        lda     DPL
        sec
        sbc     #11
        sta     SCRPTL
        lda     DPH
        sbc     #0
        sta     SCRPTH
        ldy     #0
        lda     (DSPL),Y       ; NOS cell must be len = 5
        cmp     #5
        FAILJMP st_t52fail
        iny
        lda     (DSPL),Y
        FAILJMP st_t52fail
        iny
        lda     (DSPL),Y       ; addr low = DP-11 (first char)
        cmp     SCRPTL
        FAILJMP st_t52fail
        iny
        lda     (DSPL),Y       ; addr high = DP-11 high
        cmp     SCRPTH
        FAILJMP st_t52fail
        bra     st_t52done
st_t52fail:
        jsr     st_fail
st_t52done:

        ; --- T53: .S must leave the stack unchanged (checked via
        ; TOS, DSP and the NOS cell), including on an empty stack.
        ; (Printed text is console-only; stack integrity is what
        ; headless can pin.)
        lda     #53
        sta     CURTEST
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH             ; reset to empty before pushing
        STLINE  TS_53push      ; 10 -5 20 .S
        lda     TOSL
        cmp     #20
        FAILJMP st_t53fail
        lda     TOSH
        FAILJMP st_t53fail
        lda     DSPL
        cmp     #$EA            ; DATASTK-6 = $BFEA (3 items)
        FAILJMP st_t53fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t53fail
        ldy     #0
        lda     (DSPL),Y       ; NOS cell must still be -5 = $FFFB
        cmp     #$FB
        FAILJMP st_t53fail
        iny
        lda     (DSPL),Y
        cmp     #$FF
        FAILJMP st_t53fail
        XCALL   W_DROP
        XCALL   W_DROP
        XCALL   W_DROP
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_53empty     ; .S on empty stack
        lda     DSPL
        cmp     #<DATASTK
        FAILJMP st_t53fail
        lda     DSPH
        cmp     #>DATASTK
        FAILJMP st_t53fail
        ; --- single item: 5 .S (walk skipped, TOS only) ---
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_53single    ; 5 .S
        lda     TOSL
        cmp     #5
        FAILJMP st_t53fail
        lda     TOSH
        FAILJMP st_t53fail
        lda     DSPL
        cmp     #$EE            ; DATASTK-2 = $BEEE
        FAILJMP st_t53fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t53fail
        ; --- -32768 .S (sign-flip boundary) ---
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_53neg       ; -32768 .S
        lda     TOSL
        FAILJMP st_t53fail
        lda     TOSH
        cmp     #$80
        FAILJMP st_t53fail
        lda     DSPL
        cmp     #$EE
        FAILJMP st_t53fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t53fail
        ; --- deep stack: 12 items (DSPL crosses $BF00) ---
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        STLINE  TS_53deep      ; 1 2 3 4 5 6 7 8 9 10 11 12 .S
        lda     TOSL
        cmp     #12
        FAILJMP st_t53fail
        lda     TOSH
        FAILJMP st_t53fail
        lda     DSPL
        cmp     #$D8           ; DATASTK-24 = $BFD8
        FAILJMP st_t53fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t53fail
        ldy     #0
        lda     (DSPL),Y       ; NOS cell must still be 11
        cmp     #11
        FAILJMP st_t53fail
        iny
        lda     (DSPL),Y
        FAILJMP st_t53fail
        ; --- compiled .S: : SHOW .S ; then SHOW ---
        STLINE  TS_53def       ; : SHOW .S ;
        STLINE  TS_53run       ; SHOW
        lda     TOSL
        cmp     #12
        FAILJMP st_t53fail
        lda     TOSH
        FAILJMP st_t53fail
        lda     DSPL
        cmp     #$D8
        FAILJMP st_t53fail
        lda     DSPH
        cmp     #$BF
        FAILJMP st_t53fail
        bra     st_t53done
st_t53fail:
        jsr     st_fail
st_t53done:

        ; --- T54: CONST -- 4660 CONST T54C defines T54C; executing
        ; it pushes 4660 (0x1234) ---
        lda     #54
        sta     CURTEST
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH             ; reset to empty before defining
        STLINE  TS_54def       ; 4660 CONST T54C
        ; FIND must locate T54C
        lda     #<TS_54c
        sta     SCRPTL
        lda     #>TS_54c
        sta     SCRPTH
        jsr     COPYNAM                   ; NAMBUF <- "T54C"
        jsr     FIND
        lda     FNDOK
        beq     st_t54fail
        STLINE  TS_54fetch     ; T54C -> TOS = 4660
        lda     TOSL
        cmp     #$34
        bne     st_t54fail
        lda     TOSH
        cmp     #$12
        bne     st_t54fail
        XCALL   W_DROP                    ; don't leak the 4660
        bra     st_t54done
st_t54fail:
        jsr     st_fail
st_t54done:

        ; --- T55: FILES scan + preview load. Write a fixture, scan
        ; the directory, find FB55.FS in the entry table, then load
        ; its preview and check the first bytes in INCRED. ---
        lda     #55
        sta     CURTEST
        STWR    TS_55n, TS_55text, TS_55len
        FAILJMP st_t55fail
        jsr     FB_SCAN
        ldx     #0
st_t55_find:
        cpx     FBCOUNT
        bcs     st_t55_t1                  ; fixture not in the listing
        txa
        jsr     FB_ENTRY_PTR               ; SCRPTL/H = record
        ldy     #0
        lda     (SCRPTL),Y
        cmp     #7                         ; "FB55.FS" is 7 chars
        bne     st_t55_tn
        bra     st_t55_main
st_t55_t1: jmp     st_t55fail
st_t55_tn: jmp     st_t55_next
st_t55_main:
        ldy     #1
        lda     (SCRPTL),Y
        cmp     #'F'
        bne     st_t55_next
        iny
        lda     (SCRPTL),Y
        cmp     #'B'
        bne     st_t55_next
        iny
        lda     (SCRPTL),Y
        cmp     #'5'
        bne     st_t55_next
        iny
        lda     (SCRPTL),Y
        cmp     #'5'
        bne     st_t55_next
        iny
        lda     (SCRPTL),Y
        cmp     #'.'
        bne     st_t55_next
        iny
        lda     (SCRPTL),Y
        cmp     #'F'
        bne     st_t55_next
        iny
        lda     (SCRPTL),Y
        cmp     #'S'
        bne     st_t55_next
        txa
        sta     FBSEL
        jsr     FB_LOADPV
        lda     FBLOADED
        cmp     #1
        bne     st_t55fail
        lda     INCRED
        cmp     #'F'
        bne     st_t55fail
        lda     INCRED+2
        cmp     #'5'
        bne     st_t55fail
        lda     INCRED+3
        cmp     #'5'
        bne     st_t55fail
        bra     st_t55done
st_t55_next:
        inx
        jmp     st_t55_find
st_t55fail:
        jsr     st_fail
st_t55done:

        ; --- report ---
        lda     TESTFAIL
        bne     st_rf            ; failures: tramp below (short branch)
        ; print "FORTH SELF-TEST: PASS"
        ldx     #0
st_pp:
        lda     PASS_MSG,X
        beq     st_pp_done
        jsr     DEBUG_EMIT
        inx
        jmp     st_pp
st_rf:                             ; tramp: st_report_fail is out of branch
        jmp     st_report_fail   ; range now STARTUP_VIDEO sits between
st_pp_done:
        ; --- REPL cleanup: put the dictionary and the scheduler back
        ; into boot state so interactive mode starts clean. The
        ; self-test defined runtime words (T21-T37), created tasks
        ; (T32-T36) and left DP/LAST/FIRST_TASK/CUR_TASK wherever
        ; the last test left them. On the failure path entry halts
        ; anyway, so the reset only matters here. ---
        lda     #<DICT_END
        sta     DPL
        lda     #>DICT_END
        sta     DPH
        lda     #<LAST_WORD
        sta     LASTL
        lda     #>LAST_WORD
        sta     LASTH
        lda     #<MAIN_TCB
        sta     FIRST_TASK
        sta     CUR_TASK
        lda     #>MAIN_TCB
        sta     FIRST_TASK+1
        sta     CUR_TASK+1
        ; --- Phase 10: clean video startup. Empty stacks for the
        ; REPL (the data stack mirrors FORTH_INIT; the Forth return
        ; stack is separate from the jsr/rts hardware stack, so
        ; resetting it here cannot disturb the return to entry), wipe
        ; every trace of the self-test off both video layers, draw
        ; the logo band, reset the console colours (the editor tests
        ; may have left them changed), park the cursor below the logo
        ; and print the startup banner. ---
        lda     #<DATASTK
        sta     DSPL
        lda     #>DATASTK
        sta     DSPH
        lda     #<RETBASE
        sta     RSPL
        lda     #>RETBASE
        sta     RSPH
        jsr     STARTUP_VIDEO
        rts
.endif

;***************************************************************
; STARTUP_VIDEO -- clean video startup: wipe the console, draw the
; logo band, reset the colours, park the cursor below the logo and
; print the banner. Called by the production boot (entry,
; TESTBOOT=0) and by the test build's st_pp_done (TESTBOOT=1) after
; the self-test. Plain kernel dispatch + RAM; touches no Forth state.
;***************************************************************
STARTUP_VIDEO:
        lda     #FN_CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND             ; command last: triggers dispatch
        jsr     WaitMessage
        jsr     DRAW_LOGO               ; top band, y = 8..68
        ; console colours: white on black, whatever the tests left
        lda     #7
        sta     API_PARAMS+0            ; fg = 7
        stz     API_PARAMS+1            ; bg = 0
        lda     #FN_CON_FB
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        ; cursor to row 10, col 0 (2,7): below the logo band
        stz     API_PARAMS+0
        lda     #10
        sta     API_PARAMS+1
        lda     #FN_CON_POS
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        jsr     BANNER                  ; two lines + blank line
        rts
;***************************************************************
; Self-test helpers, messages and data -- CI builds only, same
; .if TESTBOOT gate as SELF_TEST above (assembled out of the
; production image).
;***************************************************************
.if TESTBOOT
st_report_fail:
        ldx     #0
st_pf:
        lda     FAIL_MSG,X
        beq     st_pf_done
        jsr     DEBUG_EMIT
        inx
        jmp     st_pf
st_pf_done:
        rts

st_fail:
        inc     TESTFAIL
        ; report the failing test number in hex on the debug port
        txa
        pha
        ldx     CURTEST
        txa
        jsr     DEBUG_HEX
        pla
        tax
        rts

; ts17_dump: dump the built WORDS list (WBSDAT/WBCNT) to the debug
; port between [ ] markers -- T17 failure path only, so a passing boot
; stays quiet. 16-bit walk: DEBUG_EMIT preserves A/X/Y/ZP and clobbers
; only Z/N, and every flag-dependent branch re-establishes flags.
ts17_dump:
        lda     #'['
        jsr     DEBUG_EMIT
        lda     #<WBSDAT
        sta     SCR1
        lda     #>WBSDAT
        sta     SCR2                    ; SCR1/2 = read pointer
        clc
        lda     SCR1
        adc     WBCNTL
        sta     SCR3
        lda     SCR2
        adc     WBCNTH
        sta     SCR4                    ; SCR3/4 = end pointer
ts17_dl:
        lda     SCR1
        cmp     SCR3
        bne     ts17_d1
        lda     SCR2
        cmp     SCR4
        beq     ts17_de
ts17_d1:
        ldy     #0
        lda     (SCR1),Y
        jsr     DEBUG_EMIT
        inc     SCR1
        bne     ts17_d2
        inc     SCR2
ts17_d2:
        jmp     ts17_dl
ts17_de:
        lda     #']'
        jsr     DEBUG_EMIT
        rts

st_push5:
        lda     #5
        jsr     st_pushv
        rts
st_push3:
        lda     #3
        jsr     st_pushv
        rts
st_push6:
        lda     #6
        jsr     st_pushv
        rts
st_push7:
        lda     #7
        jsr     st_pushv
        rts
st_push20:
        lda     #20
        jsr     st_pushv
        rts
; T19 helper: write the 4 header bytes at (SVL/SVH) plus the
; 16-byte TS_badbody into a new file "forthbad" (create/
; truncate). Returns A=0 on success, A=1 on any I/O failure.
st_t19_wr:
        lda     #<TS_badn
        sta     SCRPTL
        lda     #>TS_badn
        sta     SCRPTH
        jsr     COPYNAM                   ; NAMBUF <- "FORTHBAD"
        lda     #3                        ; create / truncate
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     st_tw_fail
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     SVL
        sta     API_PARAMS+1
        lda     SVH
        sta     API_PARAMS+2
        lda     #4
        sta     API_PARAMS+3
        lda     #0
        sta     API_PARAMS+4
        lda     #FN_FILE_WRITE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     st_tw_close
        ; the 16-byte body
        lda     #<TS_badbody
        sta     API_PARAMS+1
        lda     #>TS_badbody
        sta     API_PARAMS+2
        lda     #16
        sta     API_PARAMS+3
        lda     #0
        sta     API_PARAMS+4
        lda     #FN_FILE_WRITE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     st_tw_close
        jsr     F_CLOSE
        lda     #0
        rts
st_tw_fail:
        lda     #1
        rts
st_tw_close:
        jsr     F_CLOSE
        lda     #1
        rts

; T19 helper: write the 4 header bytes at (SVL/SVH) plus a body
; of (header.DP - DICT_END) bytes filled with $A5 at EDCBT, into
; "forthbad" (create/truncate). Returns A=0 success, A=1 fail.
st_t19_wr_big:
        sec
        ldy     #0
        lda     (SVL),Y                   ; count = header.DP - DICT_END
        sbc     #<DICT_END
        sta     SCR1
        iny
        lda     (SVL),Y
        sbc     #>DICT_END
        sta     SCR2
        lda     #<TS_badn
        sta     SCRPTL
        lda     #>TS_badn
        sta     SCRPTH
        jsr     COPYNAM
        lda     #3
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     st_tw_fail
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     SVL
        sta     API_PARAMS+1
        lda     SVH
        sta     API_PARAMS+2
        lda     #4
        sta     API_PARAMS+3
        lda     #0
        sta     API_PARAMS+4
        lda     #FN_FILE_WRITE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     st_tw_close
        ; fill EDCBT with count bytes of $A5 (page at a time)
        lda     #<EDTXTBASE
        sta     EDSRC
        lda     #>EDTXTBASE
        sta     EDSRC+1
        lda     SCR1
        sta     EDCNT
        lda     SCR2
        sta     EDCNT+1
twb_fill:
        lda     EDCNT
        ora     EDCNT+1
        beq     twb_filled
        lda     #$A5
        ldy     #0
        sta     (EDSRC),Y
        inc     EDSRC
        bne     twb_nohi
        inc     EDSRC+1
twb_nohi:
        sec
        lda     EDCNT
        bne     twb_dlo
        dec     EDCNT+1
twb_dlo:
        dec     EDCNT
        jmp     twb_fill
twb_filled:
        ; write the body from EDCBT
        lda     #<EDTXTBASE
        sta     API_PARAMS+1
        lda     #>EDTXTBASE
        sta     API_PARAMS+2
        lda     SCR1
        sta     API_PARAMS+3
        lda     SCR2
        sta     API_PARAMS+4
        lda     #FN_FILE_WRITE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     st_twb2_close
        jsr     F_CLOSE
        lda     #0
        rts
st_twb2_close:
        jsr     F_CLOSE
        lda     #1
        rts
; T19: DP/LAST must still equal the known baseline (boot-time
; DICT_END / LAST_WORD) after a junk-header LOAD. Returns
; A=0 when untouched, A=1 (and records the failure) otherwise.
st_t19_check:
        lda     DPL
        cmp     #<DICT_END
        bne     st_t19_bad
        lda     DPH
        cmp     #>DICT_END
        bne     st_t19_bad
        lda     LASTL
        cmp     #<LAST_WORD
        bne     st_t19_bad
        lda     LASTH
        cmp     #>LAST_WORD
        bne     st_t19_bad
        lda     #0
        rts
st_t19_bad:
        jsr     st_fail
        lda     #1
        rts

; st_wrfile: write a fixture file (create/truncate) -- name from
; (SCRPTL/H) via COPYNAM, body/length from WFDATL/WFDLEN (see STWR).
; Returns 0 = ok, 1 = fail in A.
st_wrfile:
        jsr     COPYNAM                   ; NAMBUF <- name at SCRPTL/H
        lda     #3                        ; create / truncate
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     st_wf_openfail            ; not open: no F_CLOSE (the
                                          ; incl_nofile/st_t19_wr
                                          ; convention)
        lda     #FCHAN
        sta     API_PARAMS+0
        lda     WFDATL
        sta     API_PARAMS+1
        lda     WFDATH
        sta     API_PARAMS+2
        lda     WFDLENL
        sta     API_PARAMS+3
        lda     WFDLENH
        sta     API_PARAMS+4
        lda     #FN_FILE_WRITE
        jsr     FIO_TRIGGER
        lda     API_ERROR
        bne     st_wf_closefail
        jsr     F_CLOSE
        lda     #0
        rts
st_wf_closefail:
        jsr     F_CLOSE                   ; close the opened handle
st_wf_openfail:
        lda     #1
        rts

st_pushv:
        sta     SVL
        lda     #0
        sta     SVH
        jmp     PUSH

;***************************************************************
; Self-test data and messages (placed BEFORE the dictionary so the
; runtime dictionary pointer, which grows up from DICT_END, never
; overwrites them). Banner/editor strings live next to BANNER.
;***************************************************************
PASS_MSG:
        .text "FORTH SELF-TEST: PASS"
        .byte 0
FAIL_MSG:
        .text "FORTH SELF-TEST: FAIL"
        .byte 0
; inputs for the self-test (NUL-terminated; ST_SET length-prefixes)
TS_dup:     .text "DUP"
            .byte 0
TS_edit:    .text "EDIT"
            .byte 0
TS_t14:     .text "1 2 +"
            .byte 0
TS_words:   .text "WORDS"
            .byte 0
; T17: exact expected WORDS output (newest first, one leading
; space per name, then NUL). Must mirror the DEFW chain below.
TS_words_exp:
            .byte $20,$46,$49,$4C,$45,$53,$20,$53,$22,$20,$2E,$22,$20,$2E,$53,$20,$5D,$20,$5B
            .text " SPAWN SEM! PRIO! KEY? NOTE SFX BEEP"
            .text " SND-CH-RESET SND-RESET SPR-HIT SPR-HIDE"
            .text " SPR-SET SPR-RESET ELLIPSE RECT LINE PLOT"
            .text " COLOR CLS MS PAUSE ADD_TASK CREATE_TASK I"
            .text " R> >R VARIABLE CONST ALLOT HERE ' MS? WORDS EDIT"
            .text " INCLUDE LOAD SAVE LOOP DO UNTIL BEGIN THEN"
            .text " ELSE IF ; : BASE! DEC HEX U. . TYPE KEY"
            .text " SPACE CR EMIT C! C@ ! @ NIP OVER SWAP DROP"
            .text " DUP U< = * NEGATE - +"
            .byte 0
; T18: 70-char word ("0123456789" x 7). With the R1 fix WORD must
; cap the NAMBUF count at 63 and never touch zero page above $9F.
TS_longword:
            .text "0123456789"
            .text "0123456789"
            .text "0123456789"
            .text "0123456789"
            .text "0123456789"
            .text "0123456789"
            .text "0123456789"
            .byte 0
; T19: junk-header file name + the two bad headers. Junk #1 has
; an in-range DP but LAST above it; junk #2 has DP one past
; EDTXTBASE. Both files carry a COMPLETE body (16 bytes / full
; count) so that pre-R3 code would really restore the bad
; DP/LAST -- otherwise the body read would fail first and hide
; the bug.
TS_badn:
            .text "forthbad"
            .byte 0
TS_loadbad: .text "LOAD forthbad"
            .byte 0
TS_badhdr1: .byte <(DICT_END+$10), >(DICT_END+$10), $FF, $FF
                                       ; DP in range, LAST = $FFFF
TS_badhdr2: .byte $01, $80, $00, $80   ; DP = $8001, LAST = $8000
TS_badbody: .fill 16, $A5              ; junk #1 body (16 bytes)
TS_42:      .text "42"
            .byte 0
TS_defTADD: .text ": TADD 2 3 + ;"
            .byte 0
TS_runTADD: .text "TADD"
            .byte 0
TS_defTIF:  .text ": TIF 1 IF 77 THEN ;"
            .byte 0
TS_runTIF:  .text "TIF"
            .byte 0
TS_defTSL:  .text ": TSL 99 ;"
            .byte 0
TS_runTSL:  .text "TSL"
            .byte 0
TS_save:    .text "SAVE forthtmp"
            .byte 0
TS_load:    .text "LOAD forthtmp"
            .byte 0
; T25: nested colon definitions
TS_defDBL:  .text ": DOUBLE 2 * ;"
            .byte 0
TS_defQUAD: .text ": QUAD DOUBLE DOUBLE ;"
            .byte 0
TS_runQUAD: .text "5 QUAD"
            .byte 0

; Phase 3 test lines
TS_tick:    .text "' TADD"
            .byte 0
TS_hereallot: .text "HERE 3 ALLOT"
            .byte 0
TS_defvar:  .text "VARIABLE T28V"
            .byte 0
TS_varstore: .text "42 T28V !"
            .byte 0
TS_varfetch: .text "T28V @"
            .byte 0
TS_t28v:    .text "T28V"
            .byte 0
TS_tor:     .text ">R"
            .byte 0
TS_fromr:   .text "R>"
            .byte 0
TS_defT30:  .text ": T30 0 5 0 DO I + LOOP ;"
            .byte 0
TS_runT30:  .text "T30"
            .byte 0
TS_msq:     .text "MS?"
            .byte 0

; Phase-5 multitasking tests (T32-T34). Task bodies use "1 +"
; (there is no 1+ word). Every test uses fresh variable names so
; no state leaks between tests. CREATE_TASK defaults every task to
; priority 10, so T32 pokes TCB_PRIO (1 and 5) before ADD_TASK and
; adds B first: correct priority sorting then yields [A,B,MAIN]
; (A runs first), while plain append-at-tail would yield [B,A,MAIN]
; and fail the ordering check.
TS_t32vars:
            .text "VARIABLE VA32 VARIABLE VB32 VARIABLE ORD32 VARIABLE VC32"
            .text " 0 VA32 ! 0 VB32 ! 0 ORD32 ! 0 VC32 !"
            .byte 0
TS_t32ta:
            .text ": TA32 VA32 @ 1 + VA32 ! 1 ORD32 ! PAUSE ;"
            .byte 0
TS_t32tb:
            .text ": TB32 VB32 @ 1 + VB32 ! ORD32 @ VC32 ! PAUSE ;"
            .byte 0
TS_t32ctb:  .text "' TB32 CREATE_TASK"
            .byte 0
TS_t32cta:  .text "' TA32 CREATE_TASK"
            .byte 0
TS_addtask: .text "ADD_TASK"
            .byte 0
TS_t32pause:
            .text "PAUSE"
            .byte 0
TS_t32va:   .text "VA32 @"
            .byte 0
TS_t32vb:   .text "VB32 @"
            .byte 0
TS_t32vc:   .text "VC32 @"
            .byte 0
TS_t33setup:
            .text "VARIABLE VA33 0 VA33 ! VARIABLE SEM 0 SEM !"
            .byte 0
TS_t33ta:
            .text ": TA33 VA33 @ 1 + VA33 ! ;"
            .byte 0
TS_t33sem:  .text "SEM"
            .byte 0
TS_t33ct:   .text "' TA33 CREATE_TASK"
            .byte 0
TS_t33pause:
            .text "PAUSE"
            .byte 0
TS_t33va:   .text "VA33 @"
            .byte 0
TS_t33sig:  .text "1 SEM !"
            .byte 0
TS_t34ms:   .text "50 MS"
            .byte 0
TS_t37def:  .text "VARIABLE T37V"
            .byte 0
TS_t37type: .text "55 T37V 2 TYPE"
            .byte 0
TS_t40color: .text "1 COLOR"
            .byte 0
TS_t40plot:  .text "10 20 PLOT"
            .byte 0
TS_t40line:  .text "0 0 50 50 LINE"
            .byte 0
TS_t40rect:  .text "5 5 20 20 RECT"
            .byte 0
TS_t40ell:   .text "30 30 60 60 ELLIPSE"
            .byte 0
TS_t40cls:   .text "CLS"
            .byte 0
TS_t41reset: .text "SPR-RESET"
            .byte 0
TS_t41set:   .text "0 100 80 128 0 SPR-SET"
            .byte 0
TS_t41hit:   .text "0 1 8 SPR-HIT"
            .byte 0
TS_t41hide:  .text "0 SPR-HIDE"
            .byte 0
TS_t42sreset: .text "SND-RESET"
            .byte 0
TS_t42beep:   .text "BEEP"
            .byte 0
TS_t42sfx:    .text "0 1 SFX"
            .byte 0
TS_t42note:   .text "0 440 10 0 NOTE"
            .byte 0
TS_t42chreset: .text "0 SND-CH-RESET"
            .byte 0
TS_t43var:  .text "VARIABLE BG_CNT BG_CNT"
            .byte 0
TS_t43bg:   .text ": BG43 BEGIN BG_CNT @ 1 + BG_CNT ! 10 MS BG_CNT @ 3 = UNTIL ;"
            .byte 0
TS_t43spawn: .text "' BG43 5 SPAWN"
            .byte 0

; T46: INCLUDE fixture -- file name (NUL-terminated; COPYNAM
; upper-cases it, and the INCLUDE line's WORD does the same, so both
; sides agree), the two run lines, and the file body: two
; definitions, line 1 CR-terminated and line 2 LF-terminated (both
; separators must work).
TS_incn:
            .text "forthinc"
            .byte 0
TS_incl:    .text "INCLUDE FORTHINC"
            .byte 0
TS_run1:    .text "INCTEST"
            .byte 0
TS_run2:    .text "INCTEST2"
            .byte 0
TS_inctext:
            .text ": INCTEST 42 ;"
            .byte $0D
            .text ": INCTEST2 INCTEST 8 + ;"
            .byte $0A
TS_inctlen = *-TS_inctext

; T47: INCLUDE edge-case fixtures. FORTH47: CRLF-terminated line (the
; LF half leaves an empty line), a nested INCLUDE (refused while the
; outer scan continues), a 260-char over-long line (?E, skipped), and
; an LF-terminated line. FORTH47B: one line that opens a definition
; the file never closes -- incl_trunc rolls the WHOLE file back (DP/LAST
; to the entry values), so nothing from it survives and STATE is clear.
TS_47n:
            .text "forth47"
            .byte 0
TS_47incl:  .text "INCLUDE FORTH47"
            .byte 0
TS_47run1:  .text "INC47A"
            .byte 0
TS_47run2:  .text "INC47B"
            .byte 0
TS_47text:
            .text ": INC47A 7 ;"
            .byte $0D, $0A                ; CRLF: LF leaves an empty line
            .text "INCLUDE FORTH47"
            .byte $0D                     ; nested: refused, outer goes on
            .fill   260, $58              ; over-long line: ?E, skipped
            .byte $0A
            .text ": INC47B INC47A 1 + ;"
            .byte $0A
TS_47len = *-TS_47text

TS_47bn:
            .text "forth47b"
            .byte 0
TS_47inclb: .text "INCLUDE FORTH47B"
            .byte 0
TS_47run4:  .text "INC47D"
            .byte 0
TS_47btext:
            .text ": INC47D 1 2 +"        ; no ";" -- file ends mid-definition
            .byte $0A
TS_47blen = *-TS_47btext

; T48: editor text-store fixture -- a two-line definition plus a blank
; line, copied byte-for-byte into EDTXTBASE; TS_48run checks the
; compiled word resolves afterwards (STLINE needs its NUL).
TS_48L1:   .text ": T48WORD"
TS_48L2:   .text "1 2 + ;"
TS_48run:  .text "T48WORD"
            .byte 0

; T49: ANS store semantics -- threaded '!'/'@' and 'C!'/'C@' lines
TS_49var:   .text "VARIABLE T49V"
            .byte 0
TS_49store: .text "42 T49V !"
            .byte 0
TS_49fetch: .text "T49V @"
            .byte 0
TS_49cstore: .text "171 T49V C!"
            .byte 0
TS_49cfetch: .text "T49V C@"
            .byte 0

; T50: < unsigned -- threaded compare lines
TS_50lt:    .text "3 5 U<"
            .byte 0
TS_50gt:    .text "5 3 U<"
            .byte 0
TS_50eq:    .text "5 5 U<"
            .byte 0
TS_50hi:    .text "1 256 U<"
            .byte 0

; T51: [ ] compile-state switching -- Part A compile-time-store lines,
; Part B ' -inside-[ ] spawn fixtures, Part C top-level [
TS_51var:   .text "VARIABLE T51V"
            .byte 0
TS_51def:   .text ": T51FN [ 42 T51V ! ] ;"
            .byte 0
TS_51fetch: .text "T51V @"
            .byte 0
TS_51cnt:   .text "VARIABLE T51CNT T51CNT"
            .byte 0
TS_51inc:   .text ": T51INC T51CNT @ 1 + T51CNT ! ;"
            .byte 0
TS_51def2:  .text ": T51FN2 [ ' T51INC ] 5 SPAWN DROP ;"
            .byte 0
TS_51run2:  .text "T51FN2"
            .byte 0
TS_51brk:   .text "["
            .byte 0

; T52: ." lines (byte-encoded: .text cannot embed a '"' char).
; TS_52interp: ." HELLO WORLD" 99   TS_52empty: ." " 7
; TS_52def:    : T52MSG ." HELLO" 42 ;
TS_52interp: .byte $2E,$22,$20,$48,$45,$4C,$4C,$4F,$20,$57,$4F,$52,$4C,$44,$22,$20,$39,$39,0
TS_52empty:  .byte $2E,$22,$20,$22,$20,$37,0
TS_52def:    .byte $3A,$20,$54,$35,$32,$4D,$53,$47,$20,$2E,$22,$20,$48,$45,$4C,$4C,$4F,$22,$20,$34,$32,$20,$3B,0
TS_52run:    .text "T52MSG"
            .byte 0
TS_52sqinterp: .byte $53,$22,$20,$48,$45,$4C,$4C,$4F,$22,$20,$39,$39,0
TS_52sqempty:  .byte $53,$22,$20,$22,$20,$37,0
TS_52sqdef:    .byte $3A,$20,$54,$35,$32,$53,$51,$20,$53,$22,$20,$48,$45,$4C,$4C,$4F,$22,$20,$34,$32,$20,$3B,0
TS_52sqrun:    .text "T52SQ"
            .byte 0
TS_52sqline1:  .byte $53,$22,$20,$48,$45,$4C,$4C,$4F,$22,0
TS_52sqline2:  .text "TYPE"
            .byte 0

; T53: .S lines
TS_53push:   .text "10 -5 20 .S"
            .byte 0
TS_53empty:  .text ".S"
            .byte 0
TS_53single: .text "5 .S"
            .byte 0
TS_53neg:    .text "-32768 .S"
            .byte 0
TS_53deep:   .text "1 2 3 4 5 6 7 8 9 10 11 12 .S"
            .byte 0
TS_53def:    .text ": SHOW .S ;"
            .byte 0
TS_53run:    .text "SHOW"
            .byte 0

; T54: CONST lines
TS_54def:    .text "4660 CONST T54C"
            .byte 0
TS_54fetch:  .text "T54C"
            .byte 0
TS_54c:      .text "T54C"
            .byte 0

; T55: FILES fixture (FB55.FS)
TS_55n:
            .text "fb55.fs"
            .byte 0
TS_55text:
            .text "FB55 preview line"
            .byte $0A
TS_55len = *-TS_55text

; editor self-test (T12) line contents, copied into EDLINEBUF
TS_edAB:    .text "AB"
            .byte 0
TS_edCDE:   .text "CDE"
            .byte 0
TS_edXYZW:  .text "XYZW"
            .byte 0
TS_edP:     .text "P"
            .byte 0
TS_edQQ:    .text "QQ"
            .byte 0

; pre-built DTC definition: 5 3 + -> 8. The CFA is the 3-byte
; "jsr DOCOL"; threaded 2-byte xt cells follow, ending with W_EXIT.
T6DEF:
        .byte $20, <DOCOL, >DOCOL    ; CFA: jsr DOCOL
        .word W_LIT
        .word 5
        .word W_LIT
        .word 3
        .word W_PLUS
        .word W_EXIT

; test variable for the DO/LOOP body
        .byte 0                         ; pad (keep word alignment simple)
TSTVAR: .word 0

; fake 8-byte TCB slot for the T49 native PRIO!/SEM! order checks:
; PRIO! writes at +TCB_PRIO (6..7), SEM! at +TCB_SEM (2..3), so the
; slot must span at least offset 7. Boot-zeroed CI data; nothing else
; references it.
T49TCB:  .fill 8, 0

; pre-built DTC definition (ANS '!'): TSTVAR:=0; 3 0 DO TSTVAR DUP @ 1+ SWAP !
; LOOP; TSTVAR @
T9DEF:
        .byte $20, <DOCOL, >DOCOL    ; CFA: jsr DOCOL
        .word W_LIT
        .word 0                      ; x = 0 (value deeper, ANS '!')
        .word W_LIT
        .word TSTVAR                ; push &TSTVAR (address on top)
        .word W_STORE                ; TSTVAR := 0
        .word W_LIT
        .word 3                      ; limit
        .word W_LIT
        .word 0                      ; index
        .word W_DO_R
T9LOOP:
        .word W_LIT
        .word TSTVAR                ; push &TSTVAR
        .word W_DUP
        .word W_FETCH                ; @ -> val
        .word W_LIT
        .word 1
        .word W_PLUS                 ; + -> val+1
        .word W_SWAP                 ; ANS '!': value deeper, addr on top
        .word W_STORE                ; ! -> TSTVAR := val+1
        .word W_LOOP_R
        .word W_BRANCH
        .word T9LOOP                ; LOOP -> T9LOOP
        .word W_LIT
        .word TSTVAR                ; push &TSTVAR
        .word W_FETCH                ; @ -> TOS = TSTVAR
        .word W_EXIT
.endif

;***************************************************************
; Phase 9: static colon definitions (permanent words). Each CFA
; is the 3-byte "jsr DOCOL"; threaded 2-byte xt cells follow,
; ending with W_EXIT. Suspension-safe: when one of these yields
; (W_PAUSE -> W_MS), W_MS saves IPL pointing at the cell after the
; PAUSE xt, and load_context resumes threading exactly there.
;***************************************************************

; KEY ( -- c ): cooperative blocking key read. Polls KEY?; while it
; returns 0, DROPs the zero and PAUSEs (yielding to background
; tasks) until a key arrives. Replaces the old native blocking
; W_KEY (kernel ReadCharacter $FFEE), which froze the CPU.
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

; RDLDEF ( -- ): cooperative line reader (see READ_LINE above).
; Polls KEY?; zero -> DROP + PAUSE + loop. A character goes to
; RL_CHAR, which returns flag = 1 on Enter (line complete); the
; loop exits then. TIB[0] tracks the live length.
RDLDEF:
        .byte $20, <DOCOL, >DOCOL    ; CFA: jsr DOCOL
RLLOOP:
        .word W_KEYQ                 ; -- c
        .word W_DUP                  ; c c
        .word W_0BRANCH              ; c == 0 -> RLNULL
        .word RLNULL
RLKEY:                               ; [c], c != 0
        .word W_RLCHAR               ; ( c -- flag )
        .word W_0BRANCH              ; flag == 0 (not Enter) -> RLLOOP
        .word RLLOOP
RLDONE:                              ; flag == 1: line complete
        .word W_EXIT
RLNULL:                              ; [0]
        .word W_DROP                 ; --
        .word W_PAUSE                ; yield; resume at the next cell
        .word W_BRANCH
        .word RLLOOP

; SPAWN ( xt prio -- task_addr ): convenience wrapper -- CREATE_TASK
; with xt, set the task's priority (PRIO!), then ADD_TASK. Returns
; the task address. Stack trace: [xt prio] SWAP -> [prio xt]
; CREATE_TASK -> [prio task] DUP >R -> [prio task] PRIO! -> []
; R> -> [task] DUP ADD_TASK -> [task]. (PRIO! is ANS-order, so
; [prio task] needs no SWAP.)
SPAWNDEF:
        .byte $20, <DOCOL, >DOCOL    ; CFA: jsr DOCOL
        .word W_SWAP
        .word W_CREATE_TASK
        .word W_DUP
        .word W_TO_R
        .word W_PRIO_SET
        .word W_FROM_R
        .word W_DUP
        .word W_ADD_TASK
        .word W_EXIT

;***************************************************************
; LOGO_DATA: table-driven logo bytecode, walked by DRAW_LOGO.
; Top band of the 320x240 screen, y = 8..68:
;   - left emblem (x 16..64): framed badge with three solid bars
;     offset like a rising data stack (red/yellow/green)
;   - block letters FORTH (x 76..210, y 16..52): thick rect
;     strokes plus a double-line R leg, in a retro red/orange/
;     yellow/green/cyan gradient
;   - two accent stripes (y 64/66) spanning x 16..250
; Colour indices are the firmware's default Pico-8 palette
; (1 red, 2 green, 3 yellow, 6 cyan, 7 white, 11 orange).
;***************************************************************
LOGO_DATA:
        ; --- emblem: cyan frame, solid stack bars ---
        .byte $01,$06                   ; colour: cyan
        .byte $03,$10,$0C,$40,$3C       ; RECT  16,12 ->  64,60  frame
        .byte $05,$01                   ; solid fill on
        .byte $01,$01                   ; colour: red
        .byte $03,$14,$2E,$32,$34       ; RECT  20,46 ->  50,52  bottom bar
        .byte $01,$03                   ; colour: yellow
        .byte $03,$18,$24,$36,$2A       ; RECT  24,36 ->  54,42  middle bar
        .byte $01,$02                   ; colour: green
        .byte $03,$1C,$1A,$3A,$22       ; RECT  28,26 ->  58,32  top bar
        ; --- FORTH: gradient letters, solid strokes ---
        .byte $01,$01                   ; colour: red
        .byte $03,$4C,$10,$51,$34       ; F stem   76,16 ->  81,52
        .byte $03,$4C,$10,$62,$15       ; F top    76,16 ->  98,21
        .byte $03,$4C,$20,$5C,$25       ; F mid    76,32 ->  92,37
        .byte $01,$0B                   ; colour: orange
        .byte $03,$68,$10,$7E,$15       ; O top   104,16 -> 126,21
        .byte $03,$68,$2F,$7E,$34       ; O bottom 104,47 -> 126,52
        .byte $03,$68,$15,$6D,$2F       ; O left  104,21 -> 109,47
        .byte $03,$79,$15,$7E,$2F       ; O right 121,21 -> 126,47
        .byte $01,$03                   ; colour: yellow
        .byte $03,$84,$10,$89,$34       ; R stem  132,16 -> 137,52
        .byte $03,$84,$10,$9A,$15       ; R top   132,16 -> 154,21
        .byte $03,$95,$15,$9A,$25       ; R side  149,21 -> 154,37
        .byte $03,$84,$20,$9A,$25       ; R mid   132,32 -> 154,37
        .byte $02,$8C,$25,$94,$34       ; R leg   140,37 -> 148,52
        .byte $02,$8F,$25,$9A,$34       ; R leg   143,37 -> 154,52
        .byte $01,$02                   ; colour: green
        .byte $03,$A0,$10,$B6,$15       ; T top   160,16 -> 182,21
        .byte $03,$A8,$15,$AE,$34       ; T stem  168,21 -> 174,52
        .byte $01,$06                   ; colour: cyan
        .byte $03,$BC,$10,$C1,$34       ; H left  188,16 -> 193,52
        .byte $03,$CB,$10,$D0,$34       ; H right 203,16 -> 208,52
        .byte $03,$C1,$20,$CB,$25       ; H mid   193,32 -> 203,37
        ; --- accent stripes ---
        .byte $05,$00                   ; solid fill off
        .byte $01,$06                   ; colour: cyan
        .byte $02,$10,$40,$FA,$40       ; LINE  16,64 -> 250,64
        .byte $01,$01                   ; colour: red
        .byte $02,$10,$42,$FA,$42       ; LINE  16,66 -> 250,66
        .byte $00                       ; end of table

;***************************************************************
; MAIN_TCB: the boot task's control block (Phase 4). Reserved
; here (below DICT_END, outside the region the runtime dictionary
; grows up through) so nothing can allocate over it. .fill keeps
; it zero-filled in the image; FORTH_INIT sets PRIO/NEXT and the
; list pointers.
;***************************************************************
MAIN_TCB:
        .fill 108,0

;***************************************************************
; Dictionary. Header: [link:2][len:1][name][cfa:2].
; len bit6 ($40) = immediate (compile-time execution).
; Each entry links to the previous; LAST_WORD = the final header.
;***************************************************************
DEFW .macro pl, ln, cfa, nm
        .word \pl
        .byte \ln
        .text \nm
        .word \cfa
.endm

H_PLUS:    DEFW 0,             1,        W_PLUS,    "+"
H_MINUS:   DEFW H_PLUS,        1,        W_MINUS,   "-"
H_NEGATE:  DEFW H_MINUS,       6,        W_NEGATE,  "NEGATE"
H_MUL:     DEFW H_NEGATE,      1,        W_MUL,     "*"
H_EQ:      DEFW H_MUL,         1,        W_EQUAL,   "="
H_ULESS:   DEFW H_EQ,          2,        W_ULESS,   "U<"
H_DUP:     DEFW H_ULESS,       3,        W_DUP,     "DUP"
H_DROP:    DEFW H_DUP,         4,        W_DROP,    "DROP"
H_SWAP:    DEFW H_DROP,        4,        W_SWAP,    "SWAP"
H_OVER:    DEFW H_SWAP,        4,        W_OVER,    "OVER"
H_NIP:     DEFW H_OVER,        3,        W_NIP,     "NIP"
H_FETCH:   DEFW H_NIP,         1,        W_FETCH,   "@"
H_STORE:   DEFW H_FETCH,       1,        W_STORE,   "!"
H_CFETCH:  DEFW H_STORE,       2,        W_CFETCH,  "C@"
H_CSTORE:  DEFW H_CFETCH,      2,        W_CSTORE,  "C!"
H_EMIT:    DEFW H_CSTORE,      4,        W_EMIT,    "EMIT"
H_CR:      DEFW H_EMIT,        2,        W_CR,      "CR"
H_SPACE:   DEFW H_CR,          5,        W_SPACE,   "SPACE"
H_KEY:     DEFW H_SPACE,       3,        KEYDEF,    "KEY"
H_TYPE:    DEFW H_KEY,         4,        W_TYPE,    "TYPE"
H_DOT:     DEFW H_TYPE,        1,        W_DOT,     "."
H_UDOT:    DEFW H_DOT,         2,        W_UDOT,    "U."
H_HEX:     DEFW H_UDOT,        3,        W_HEX,     "HEX"
H_DEC:     DEFW H_HEX,         3,        W_DEC,     "DEC"
H_SETBASE: DEFW H_DEC,         5,        W_SETBASE, "BASE!"
H_COLON:   DEFW H_SETBASE,     1,        W_COLON,   ":"
H_SEMI:    DEFW H_COLON,       1|$40,    W_SEMI,    ";"
H_IF:      DEFW H_SEMI,        2|$40,    W_IF,      "IF"
H_ELSE:    DEFW H_IF,          4|$40,    W_ELSE,    "ELSE"
H_THEN:    DEFW H_ELSE,        4|$40,    W_THEN,    "THEN"
H_BEGIN:   DEFW H_THEN,        5|$40,    W_BEGIN,   "BEGIN"
H_UNTIL:   DEFW H_BEGIN,       5|$40,    W_UNTIL,   "UNTIL"
H_DO:      DEFW H_UNTIL,       2|$40,    W_DO_C,    "DO"
H_LOOP:    DEFW H_DO,          4|$40,    W_LOOP_C,  "LOOP"
H_SAVE:    DEFW H_LOOP,        4,        W_SAVE,    "SAVE"
H_LOAD:    DEFW H_SAVE,        4,        W_LOAD,    "LOAD"
H_INCLUDE: DEFW H_LOAD,        7,        W_INCLUDE, "INCLUDE"
H_EDIT:    DEFW H_INCLUDE,     4,        W_EDIT,    "EDIT"
H_WORDS:   DEFW H_EDIT,        5,        W_WORDS,   "WORDS"
H_MSQ:     DEFW H_WORDS,       3,        W_MSQ,     "MS?"
H_TICK:    DEFW H_MSQ,         1,        W_TICK,    "'"
H_HERE:    DEFW H_TICK,        4,        W_HERE,    "HERE"
H_ALLOT:   DEFW H_HERE,        5,        W_ALLOT,   "ALLOT"
H_CONST:   DEFW H_ALLOT,       5,        W_CONST,   "CONST"
H_VAR:     DEFW H_CONST,       8,        W_VAR,     "VARIABLE"
H_TO_R:    DEFW H_VAR,         2,        W_TO_R,    ">R"
H_FROM_R:  DEFW H_TO_R,        2,        W_FROM_R,  "R>"
H_I:       DEFW H_FROM_R,      1,        W_I,       "I"
H_CTASK:   DEFW H_I,           11,       W_CREATE_TASK, "CREATE_TASK"
H_ADDT:    DEFW H_CTASK,       8,        W_ADD_TASK,   "ADD_TASK"
H_PAUSE:   DEFW H_ADDT,        5,        W_PAUSE,      "PAUSE"
H_MS:      DEFW H_PAUSE,       2,        W_MS,         "MS"
H_CLS:     DEFW H_MS,          3,        W_CLS,        "CLS"
H_COLOR:   DEFW H_CLS,         5,        W_COLOR,      "COLOR"
H_PLOT:    DEFW H_COLOR,       4,        W_PLOT,       "PLOT"
H_LINE:    DEFW H_PLOT,        4,        W_LINE,       "LINE"
H_RECT:    DEFW H_LINE,        4,        W_RECT,       "RECT"
H_ELLIPSE: DEFW H_RECT,        7,        W_ELLIPSE,    "ELLIPSE"
H_SPRRESET: DEFW H_ELLIPSE,    9,        W_SPR_RESET,  "SPR-RESET"
H_SPRSET:  DEFW H_SPRRESET,    7,        W_SPR_SET,    "SPR-SET"
H_SPRHIDE: DEFW H_SPRSET,      8,        W_SPR_HIDE,   "SPR-HIDE"
H_SPRHIT:  DEFW H_SPRHIDE,     7,        W_SPR_HIT,    "SPR-HIT"
H_SNDRESET: DEFW H_SPRHIT,     9,        W_SND_RESET,  "SND-RESET"
H_SNDCHRST: DEFW H_SNDRESET,   12,       W_SND_CH_RESET, "SND-CH-RESET"
H_BEEP:    DEFW H_SNDCHRST,    4,        W_BEEP,       "BEEP"
H_SFX:     DEFW H_BEEP,        3,        W_SFX,        "SFX"
H_NOTE:    DEFW H_SFX,         4,        W_NOTE,       "NOTE"
H_KEYQ:    DEFW H_NOTE,        4,        W_KEYQ,       "KEY?"
H_PRIOSET: DEFW H_KEYQ,        5,        W_PRIO_SET,   "PRIO!"
H_SEMSET:  DEFW H_PRIOSET,     4,        W_SEM_SET,    "SEM!"
H_SPAWN:   DEFW H_SEMSET,      5,        SPAWNDEF,     "SPAWN"
H_LBRACK:  DEFW H_SPAWN,       1|$40,    W_LBRACK,     "["
H_RBRACK:  DEFW H_LBRACK,      1,        W_RBRACK,     "]"
H_DOTS:    DEFW H_RBRACK,      2,        W_DOTS,      ".S"
H_DOTQUOTE:
        .word H_DOTS
        .byte 2|$40                ; immediate; EXEC_LINE intercepts it
        .byte $2E, $22            ; name: '.' '"' (no .text escape for '"')
        .word W_DOTQUOTE
H_SQUOTE:
        .word H_DOTQUOTE
        .byte 2|$40                ; immediate; EXEC_LINE intercepts it
        .byte $53, $22            ; name: 'S' '"' (no .text escape for '"')
        .word W_SQUOTE
H_FILES:   DEFW H_SQUOTE,      5,        W_FILES,   "FILES"

LAST_WORD = H_FILES
DICT_END  = *

;***************************************************************
; End of image.
;***************************************************************