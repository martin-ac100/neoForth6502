;***************************************************************
; ui.asm -- FILES browser and EDIT editor.
;
; Ported from forth/forth.asm (FB_* at lines 4240-5282, ED_* at
; 5309-7511), adapted to subroutine threading: W_FILES / W_EDIT
; are static-dictionary primitives (declared in runtime.asm), so
; the old `jmp NEXT` exits became `rts`.  File/console helpers use
; the forth-subr API order directly (params -> function ->
; command, then WaitMessage).  FB_ACTION's IPL/IPH save-restore
; is gone: forth-subr's EXEC_LINE is rts-style and resets INOFF.
;
; Memory (all free in forth-subr; $0680 input ring and $0700
; INCLUDE buffer are deliberately avoided):
;   $0400-$0413  FILES state        $0420-$043C  EDIT state
;   $043D/$043E  FMODE / FERR       $0440 EDNAME (64 bytes)
;   $0480        EDCMD (32)         $04A8 digit buffer, $04B0 count
;   $04C0        FBNAMEBUF (32)     $A000 entry table (64 x 36)
;   $C000-$FBFF  file buffer (INCRED); forth-subr INCLUDE uses
;                $0700, so $C000 is private to FILES/EDIT here.
;   ZP $50/$52/$54: EDSRC / EDDST / EDTXTPT walk pointers (free).
;   $0342        INCFLAG: set by INCLUDE (lib/fileio.fth) while it
;                interprets; EDIT refuses while it is set.
;
; The TUI loops never call W_MS/PAUSE, so the KBD producer task
; cannot run (and cannot steal keys) while browsing or editing.
;***************************************************************

; --- Local API function numbers (group 2 console, group 3 file) --
CON_KEY  = $01                         ; 2,1 non-blocking read key
CON_CLR  = $0C                         ; 2,12 clear screen
CON_POS  = $07                         ; 2,7 set cursor position
CON_FB   = $0F                         ; 2,15 set fore/back colour
CON_VIS  = $13                         ; 2,19 show/hide cursor
CON_REV  = $10                         ; 2,16 invert cursor cell
CON_SIZE = $09                         ; 2,9 screen size in chars
FILE_OPEN  = $04                       ; 3,4 open channel
FILE_CLOSE = $05                       ; 3,5 close channel
FILE_READ  = $08                       ; 3,8 read from channel
FILE_WRITE = $09                       ; 3,9 write to channel
FILE_SIZE  = $0A                       ; 3,10 file size (u32 -> params 1-4)
DIR_OPEN   = $11                       ; 3,17 open directory
DIR_READ   = $12                       ; 3,18 read directory entry
DIR_CLOSE  = $13                       ; 3,19 close directory

FCHAN   = $01                           ; channel used by FILES/EDIT
FMODE   = $043D                        ; open mode for F_OPEN
FERR    = $043E                        ; last API error code
INCFLAG = $0342                        ; 1 while INCLUDE interprets

; --- FILES state ($0400-$0413) ---------------------------------
FBCOUNT = $0400                        ; number of entries scanned
FBSEL   = $0401                        ; selected entry index
FBTOP   = $0402                        ; first visible list index
FBPV    = $0403                        ; first visible preview line
FBWIDTH = $0404                        ; console width in chars
FBHEIGHT= $0405                        ; console height in chars
FBLW    = $0406                        ; left pane width (divider column)
FBPVW   = $0407                        ; preview pane width
FBLOADED= $040A                        ; 1 = preview buffer holds FBSEL
FB_TMP  = $040B                        ; scratch byte
FB_I    = $040C                        ; list row index
FB_R    = $040D                        ; current screen row
FB_ENDL = $040E                        ; preview region end (16-bit)
FB_ENDH = $040F
FB_CNT  = $0410                        ; scratch counter
FB_VIS  = $0411                        ; visible list rows (HEIGHT-2)
FB_ACT  = $0413                        ; FB_ACTION: 0 = INCLUDE, 1 = LOAD

FBENT   = $A000                        ; [len][name..31][size:2][attrib], stride 36, max 64
FBNAMEBUF = $04C0                      ; ReadDir scratch: [len][name]

; --- EDIT state ($0420-$043C) ----------------------------------
EDW     = $0420                        ; console width
EDH     = $0421                        ; console height
EDCUR   = $0422                        ; cursor byte pointer (2)
EDEND   = $0424                        ; one past last buffer byte (2)
EDTOP   = $0426                        ; first visible line start (2)
EDROW   = $0428                        ; cursor screen row (0-based)
EDCOL   = $0429                        ; cursor column in line (2)
EDNUM   = $042B                        ; cursor line number, 1-based (2)
EDGOAL  = $042D                       ; desired column for j/k (2)
EDMODE  = $042F                        ; 0 normal, 1 insert, 2 command
EDMOD   = $0430                        ; 1 = unsaved changes
EDCLEN  = $0431                        ; ':' command length
EDPEND  = $0432                        ; pending 'd' for dd
EDMSG   = $0433                        ; status message index (0 = none)
EDCNT   = $0434                        ; move byte count (2)
EDTERM  = $0436                        ; 0 = LF, 1 = CR, 2 = CRLF
ED_TMP  = $0437                        ; current key / row scratch
ED_TMP2 = $0438                        ; scratch
ED_SCOL = $0439                        ; cursor screen column
ED_RMAX = $043A                        ; visible text rows (EDH-1)
ED_DONE = $043B                        ; 1 = exit the editor loop
ED_TMP3 = $043C                        ; scratch
EDNAME  = $0440                        ; [len][name], 64 bytes
EDCMD   = $0480                        ; ':' command text (no length byte)

INCRED  = $C000                        ; file buffer: whole file
INCCAP  = $3C00                        ; buffer capacity ($C000-$FBFF)
EDSRC   = $50                          ; move source pointer (2, zero page)
EDDST   = $52                          ; move dest pointer (2, zero page)
EDTXTPT = $54                          ; walk pointer into buffer (2, zp)

; FIO_TRIG: A = function number; API_PARAMETERS must already be set.
FIO_TRIG:
        sta     API_FUNCTION
        lda     #GRP_FILEIO
        sta     API_COMMAND               ; trigger dispatch
        jsr     WaitMessage
        rts

; F_OPEN: open FCHAN on the length-prefixed name at NAMBUF,
; mode from FMODE. Result in FERR.
F_OPEN:
        lda     #FCHAN
        sta     API_PARAMETERS+0
        lda     #<NAMBUF
        sta     API_PARAMETERS+1
        lda     #>NAMBUF
        sta     API_PARAMETERS+2
        lda     FMODE
        sta     API_PARAMETERS+3
        lda     #FILE_OPEN
        jsr     FIO_TRIG
        lda     API_ERROR
        sta     FERR
        rts

; F_CLOSE: close FCHAN. Result in FERR.
F_CLOSE:
        lda     #FCHAN
        sta     API_PARAMETERS+0
        lda     #FILE_CLOSE
        jsr     FIO_TRIG
        lda     API_ERROR
        sta     FERR
        rts

;***************************************************************
; FILES ( -- ): interactive two-pane file browser over the
; storage directory (kernel group 3, directory enumeration
; 3,17/3,18/3,19). Left pane: the file listing; right pane: a
; preview of the selected file's text (read into INCRED, $C000,
; cap $3C00). Keys:
;   UP / DOWN (or K / J)  move the selection (preview reloads)
;   PGUP / PGDN            scroll the preview
;   HOME / END             first / last entry
;   ENTER / I              INCLUDE the selected file
;   L                      LOAD the selected file
;   E                      EDIT the selected file (native editor)
;   Q                      quit back to the REPL
; Directories are listed (marked '/') but have no preview and
; cannot be included/loaded -- the browser works on the current
; storage directory only and never changes it. INCLUDE/LOAD are
; reused by building a synthetic "INCLUDE name" / "LOAD name"
; line in the TIB and running it through EXEC_LINE, so all of
; INCLUDE's guard / error behaviour applies. The key poll is a
; native loop (like the editor's FB_POLL), so background tasks
; do not run while browsing.
;***************************************************************

W_FILES:
        jsr     FB_MAIN
                rts

; FB_MAIN: rts-style entry. Query the screen size, scan the
; directory, draw, then poll keys until Q.
FB_MAIN:
        lda     #CON_SIZE
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_ERROR
        bne     fb_defsize
        lda     API_PARAMETERS+0
        cmp     #20
        bcc     fb_defsize
        cmp     #81
        bcs     fb_defsize
        sta     FBWIDTH
        lda     API_PARAMETERS+1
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
        cmp     #'e'
        beq     fb_t_edit
        cmp     #'E'
        beq     fb_t_edit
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
fb_t_edit: jmp     fb_edit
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
; fb_edit: open the selected file in the native editor. The record
; name is copied verbatim into EDNAME (not round-tripped through
; the upper-casing WORD parser). Refused for empty listings,
; directories, compiling, or an active INCLUDE. ED_OPEN invalidates
; FBLOADED/FBPV; FB_DRAW reloads the preview afterwards.
fb_edit:
        lda     FBCOUNT
        beq     fb_edit_t
        lda     STATE
        bne     fb_edit_t
        lda     COMPFLG
        bne     fb_edit_t
        lda     INCFLAG
        bne     fb_edit_t
        jmp     fb_edit_main
fb_edit_t: jmp     fb_keyloop
fb_edit_main:
        lda     FBSEL
        jsr     FB_ENTRY_PTR               ; PTRL/H = record
        ldy     #35
        lda     (PTRL),Y
        and     #1
        bne     fb_edit_t                  ; directory
        ldy     #0
        lda     (PTRL),Y                 ; name length
        sta     EDNAME
        sta     FB_TMP
        iny
fb_edit_cp:
        lda     FB_TMP
        beq     fb_edit_go
        lda     (PTRL),Y
        sta     EDNAME,Y
        iny
        dec     FB_TMP
        jmp     fb_edit_cp
fb_edit_go:
        jsr     ED_OPEN
        jsr     FB_DRAW
        jmp     fb_keyloop
fb_quit:
        lda     #7
        sta     API_PARAMETERS+0
        stz     API_PARAMETERS+1
        lda     #CON_FB
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     #CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; FB_POLL: A = next key code, 0 when the queue is empty.
FB_POLL:
        stz     API_PARAMETERS
        lda     #CON_KEY
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        ldx     #200                       ; brief pause between polls
fb_poll_wait:
        dex
        bne     fb_poll_wait
        lda     API_PARAMETERS                 ; reload after the delay loop:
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
        jsr     FB_ENTRY_PTR               ; PTRL/H = record
        ldy     #35
        lda     (PTRL),Y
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
        sta     TIB,X
        inx
        inc     SCR1
        bne     fb_act_verb_loop
        inc     SCR2
        jmp     fb_act_verb_loop
fb_act_name:
        lda     FBSEL
        jsr     FB_ENTRY_PTR               ; PTRL/H = record
        ldy     #0
        lda     (PTRL),Y                 ; name length
        sta     FB_TMP
        iny
fb_act_name_loop:
        lda     FB_TMP
        beq     fb_act_run
        lda     (PTRL),Y
        sta     TIB,X
        inx
        iny
        dec     FB_TMP
        jmp     fb_act_name_loop
fb_act_run:
        dex
        stx     TIB                    ; TIB[0] = length
        jsr     EXEC_LINE                  ; resets INOFF itself
        stz     FBLOADED                   ; INCLUDE used $0700
        stz     FBPV
        jsr     FB_DRAW
fb_act_done:
        rts

; FB_SCAN: enumerate "." into the entry table at FBENT.
; Skips "." / ".."; names capped at 31 chars; max 64 entries.
FB_SCAN:
        stz     FBCOUNT
        lda     #<FBDOT
        sta     API_PARAMETERS+0
        lda     #>FBDOT
        sta     API_PARAMETERS+1
        lda     #DIR_OPEN
        jsr     FIO_TRIG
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
        sta     API_PARAMETERS+0
        lda     #>FBNAMEBUF
        sta     API_PARAMETERS+1
        lda     #DIR_READ
        jsr     FIO_TRIG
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
        jsr     FB_ENTRY_PTR               ; PTRL/H = record
        lda     FBNAMEBUF
        cmp     #31
        bcc     fb_scan_lenok
        lda     #31
fb_scan_lenok:
        ldy     #0
        sta     (PTRL),Y                 ; length (capped)
        sta     FB_TMP
        ldy     #1
fb_scan_copy:
        lda     FB_TMP
        beq     fb_scan_meta
        lda     FBNAMEBUF,Y
        sta     (PTRL),Y
        iny
        dec     FB_TMP
        jmp     fb_scan_copy
fb_scan_meta:
        ldy     #33
        lda     API_PARAMETERS+2               ; size low
        sta     (PTRL),Y
        iny
        lda     API_PARAMETERS+3               ; size high
        sta     (PTRL),Y
        iny
        lda     API_PARAMETERS+6               ; attrib (bit0 = directory)
        sta     (PTRL),Y
        inc     FBCOUNT
        jmp     fb_scan_loop
fb_scan_close:
        lda     #DIR_CLOSE
        jsr     FIO_TRIG
fb_scan_done:
        rts

; FB_ENTRY_PTR: A = entry index -> PTRL/H = FBENT + A*36.
FB_ENTRY_PTR:
        sta     FB_TMP
        lda     #<FBENT
        sta     PTRL
        lda     #>FBENT
        sta     PTRH
fb_ep_loop:
        lda     FB_TMP
        beq     fb_ep_done
        clc
        lda     PTRL
        adc     #36
        sta     PTRL
        lda     PTRH
        adc     #0
        sta     PTRH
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
        lda     (PTRL),Y
        and     #1
        bne     fb_pv_t1                   ; directory: no preview
        bra     fb_pv_name0
fb_pv_t1: jmp     fb_pv_empty
fb_pv_name0:
        ldy     #0
        lda     (PTRL),Y                 ; name length
        sta     NAMBUF
        sta     FB_TMP
        iny
fb_pv_name:
        lda     FB_TMP
        beq     fb_pv_open
        lda     (PTRL),Y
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
        sta     API_PARAMETERS+0
        lda     #FILE_SIZE
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     fb_pv_close_empty
        lda     API_PARAMETERS+3
        ora     API_PARAMETERS+4
        bne     fb_pv_close_empty          ; size >= $10000
        lda     API_PARAMETERS+2
        cmp     #>INCCAP
        bcc     fb_pv_read
        bne     fb_pv_close_empty
        lda     API_PARAMETERS+1
        bne     fb_pv_close_empty          ; size > $3C00
fb_pv_read:
        lda     API_PARAMETERS+1
        sta     API_PARAMETERS+3
        lda     API_PARAMETERS+2
        sta     API_PARAMETERS+4
        lda     #<INCRED
        sta     API_PARAMETERS+1
        lda     #>INCRED
        sta     API_PARAMETERS+2
        lda     #FCHAN
        sta     API_PARAMETERS+0
        lda     #FILE_READ
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     fb_pv_close_empty
        clc
        lda     #<INCRED
        adc     API_PARAMETERS+3
        sta     FB_ENDL
        lda     #>INCRED
        adc     API_PARAMETERS+4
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

; FB_ATEND: PTRL/H vs FB_ENDL/H -> C = 1 if pointer >= end.
FB_ATEND:
        lda     PTRH
        cmp     FB_ENDH
        bcc     fb_atend_no
        bne     fb_atend_yes
        lda     PTRL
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
        sta     API_PARAMETERS+0
        txa
        sta     API_PARAMETERS+1
        lda     #CON_POS
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; FB_FB: A = fg, X = bg -> fore/back colour (2,15).
FB_FB:
        sta     API_PARAMETERS+0
        txa
        sta     API_PARAMETERS+1
        lda     #CON_FB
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

; FB_STRW: NUL-terminated string at (PTRL), A = max chars.
FB_STRW:
        sta     FB_TMP
        ldy     #0
fb_strw_loop:
        lda     FB_TMP
        beq     fb_strw_done
        lda     (PTRL),Y
        beq     fb_strw_done
        jsr     WriteCharacter
        iny
        dec     FB_TMP
        jmp     fb_strw_loop
fb_strw_done:
        rts

; FB_DRAW: clear, header, list pane, preview pane, footer.
FB_DRAW:
        lda     #CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     #7
        sta     API_PARAMETERS+0
        stz     API_PARAMETERS+1
        lda     #CON_FB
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
        sta     PTRL
        lda     #>FB_HDR
        sta     PTRH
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
        sta     PTRL
        lda     #>FB_PREV_HDR
        sta     PTRH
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
        sta     PTRL
        lda     #>FB_HELP
        sta     PTRH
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
        sta     PTRL
        lda     #>FB_NOFILES
        sta     PTRH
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
        lda     (PTRL),Y                 ; name length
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
        lda     (PTRL),Y
        jsr     WriteCharacter
        iny
        dec     FB_CNT
        dec     FB_TMP
        jmp     fb_list_name
fb_list_slash:
        ldy     #35
        lda     (PTRL),Y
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
        lda     (PTRL),Y                 ; name length
        sta     FB_CNT
        lda     FBPVW
        sta     FB_TMP                     ; room for the title
        ldy     #1
fb_prev_title:
        lda     FB_CNT
        beq     fb_prev_title_end
        lda     FB_TMP
        beq     fb_prev_title_end
        lda     (PTRL),Y
        jsr     WriteCharacter
        iny
        dec     FB_CNT
        dec     FB_TMP
        jmp     fb_prev_title
fb_prev_title_end:
        ldy     #35
        lda     (PTRL),Y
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
        lda     (PTRL),Y
        and     #1
        bne     fb_prev_t2                 ; directory: blank content
        bra     fb_prev_skip0
fb_prev_t2: jmp     fb_prev_blankall
fb_prev_skip0:
        ; skip FBPV lines from the start of the preview buffer
        lda     #<INCRED
        sta     PTRL
        lda     #>INCRED
        sta     PTRH
        lda     FBPV
        sta     FB_CNT                     ; lines to skip
fb_prev_skip:
        lda     FB_CNT
        beq     fb_prev_rows
        jsr     FB_ATEND
        bcs     fb_prev_rows               ; at end: rows stay blank
        ldy     #0
        lda     (PTRL),Y
        cmp     #$0D
        beq     fb_prev_skip_cr
        cmp     #$0A
        beq     fb_prev_skip_lf
        inc     PTRL
        bne     fb_prev_skip
        inc     PTRH
        jmp     fb_prev_skip
fb_prev_skip_cr:
        inc     PTRL
        bne     fb_prev_skip_cr2
        inc     PTRH
fb_prev_skip_cr2:
        jsr     FB_ATEND
        bcs     fb_prev_skip_done
        ldy     #0
        lda     (PTRL),Y
        cmp     #$0A
        bne     fb_prev_skip_done
        inc     PTRL
        bne     fb_prev_skip_done
        inc     PTRH
fb_prev_skip_done:
        dec     FB_CNT
        jmp     fb_prev_skip
fb_prev_skip_lf:
        inc     PTRL
        bne     fb_prev_skip_lf2
        inc     PTRH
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
        lda     (PTRL),Y
        cmp     #$0D
        beq     fb_prev_eol
        cmp     #$0A
        beq     fb_prev_eol
        jsr     WriteCharacter
        dec     FB_TMP
        inc     PTRL
        bne     fb_prev_char
        inc     PTRH
        jmp     fb_prev_char
fb_prev_skiprest:
        jsr     FB_ATEND
        bcs     fb_prev_pad
        ldy     #0
        lda     (PTRL),Y
        cmp     #$0D
        beq     fb_prev_eol
        cmp     #$0A
        beq     fb_prev_eol
        inc     PTRL
        bne     fb_prev_skiprest
        inc     PTRH
        jmp     fb_prev_skiprest
fb_prev_eol:
        ldy     #0
        lda     (PTRL),Y
        cmp     #$0D
        bne     fb_prev_eol_lf
        inc     PTRL
        bne     fb_prev_eol_cr2
        inc     PTRH
fb_prev_eol_cr2:
        jsr     FB_ATEND
        bcs     fb_prev_nextrow
        ldy     #0
        lda     (PTRL),Y
        cmp     #$0A
        bne     fb_prev_nextrow
        inc     PTRL
        bne     fb_prev_nextrow
        inc     PTRH
        jmp     fb_prev_nextrow
fb_prev_eol_lf:
        inc     PTRL
        bne     fb_prev_nextrow
        inc     PTRH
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
        sta     PTRL
        lda     #>FB_NOFILES
        sta     PTRH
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
        .text "UP/DN move PGUP/PGDN scroll ENTER inc L load E edit Q quit"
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

W_EDIT:
        jsr     W_WORD                    ; filename -> NAMBUF
        lda     NAMBUF
        beq     wedit_done                ; no name: nothing to do
        lda     STATE
        bne     wedit_done                ; compiling: refuse
        lda     COMPFLG
        bne     wedit_done                ; definition open: refuse
        lda     INCFLAG
        bne     wedit_done                ; INCLUDE active: refuse
        ; copy NAMBUF -> EDNAME (both [len][chars])
        lda     #<NAMBUF
        sta     PTRL
        lda     #>NAMBUF
        sta     PTRH
        ldy     #0
        lda     (PTRL),Y
        sta     EDNAME
        tax
        beq     wedit_run
        ldy     #1
wedit_cp:
        lda     (PTRL),Y
        sta     EDNAME,Y
        iny
        dex
        bne     wedit_cp
wedit_run:
        jsr     ED_OPEN
        bcs     wedit_done                ; editor ran (or quit)
        lda     #'?'                      ; load failed: ?F marker
        jsr     WriteCharacter
        lda     #'F'
        jsr     WriteCharacter
wedit_done:
                rts

; ED_OPEN: rts-style entry. EDNAME holds [len][name] (verbatim,
; from the REPL or the FILES record). Loads the file into INCRED,
; runs the editor loop, restores the console. Returns C=1 when
; the editor ran, C=0 on load failure (buffer untouched by the
; loop; FBLOADED/FBPV invalidated either way -- INCRED is reused).
ED_OPEN:
        stz     FBLOADED                  ; preview buffer is reused
        stz     FBPV
        ; EDNAME -> NAMBUF (F_OPEN reads NAMBUF)
        lda     EDNAME
        sta     NAMBUF
        ldy     #1
edop_cp:
        lda     EDNAME
        cmp     #1
        bcc     edop_cp2
        lda     EDNAME,Y
        sta     NAMBUF,Y
        iny
        lda     EDNAME
        cpy     EDNAME
        bcc     edop_cp
edop_cp2:
        lda     #0                        ; mode 0: read-only
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     edop_t_fail
        ; file size (u32) -> API_PARAMETERS+1..+4
        lda     #FCHAN
        sta     API_PARAMETERS+0
        lda     #FILE_SIZE
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     edop_t_close
        lda     API_PARAMETERS+3
        ora     API_PARAMETERS+4
        bne     edop_t_close           ; size >= $10000
        lda     API_PARAMETERS+2
        cmp     #>INCCAP
        bcc     edop_read                 ; hi < $3C: fits
        bne     edop_t_close           ; hi > $3C: too big
        lda     API_PARAMETERS+1
        bne     edop_t_close           ; hi == $3C, lo != 0
        bra     edop_read
edop_t_fail:  jmp     edop_fail
edop_t_close: jmp     edop_close_fail
edop_read:
        lda     API_PARAMETERS+1
        sta     API_PARAMETERS+3
        lda     API_PARAMETERS+2
        sta     API_PARAMETERS+4
        lda     #<INCRED
        sta     API_PARAMETERS+1
        lda     #>INCRED
        sta     API_PARAMETERS+2
        lda     #FCHAN
        sta     API_PARAMETERS+0
        lda     #FILE_READ
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     edop_t_close
        clc
        lda     #<INCRED
        adc     API_PARAMETERS+3
        sta     EDEND
        lda     #>INCRED
        adc     API_PARAMETERS+4
        sta     EDEND+1
        jsr     F_CLOSE
        jsr     ED_DETECT_TERM
        ; screen size (2,9): param0 = width, param1 = height
        lda     #CON_SIZE
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     API_ERROR
        bne     edop_defsize
        lda     API_PARAMETERS+0
        cmp     #20
        bcc     edop_defsize
        cmp     #81
        bcs     edop_defsize
        sta     EDW
        lda     API_PARAMETERS+1
        cmp     #5
        bcc     edop_defsize
        sta     EDH
        bra     edop_sizeset
edop_defsize:
        lda     #53
        sta     EDW
        lda     #30
        sta     EDH
edop_sizeset:
        lda     EDH
        sec
        sbc     #1
        sta     ED_RMAX                   ; text rows (last row = status)
        lda     #<INCRED
        sta     EDCUR
        lda     #>INCRED
        sta     EDCUR+1
        lda     #<INCRED
        sta     EDTOP
        lda     #>INCRED
        sta     EDTOP+1
        stz     EDMODE
        stz     EDMOD
        stz     EDCLEN
        stz     EDPEND
        stz     EDMSG
        stz     ED_DONE
        lda     #0
        sta     EDGOAL
        sta     EDGOAL+1
        jsr     ED_SYNC
        jsr     ED_DRAW                   ; initial frame
edop_loop:
        lda     ED_DONE
        bne     edop_exit
        jsr     FB_POLL                   ; A = key, 0 = none
        cmp     #0
        beq     edop_loop                 ; idle: no redraw
        sta     ED_TMP                    ; current key
        lda     EDMODE
        cmp     #2
        beq     edop_cmd
        cmp     #1
        beq     edop_ins
        jmp     edop_norm
edop_cmd:
        jsr     ED_CMD_KEY
        jmp     edop_redraw
edop_ins:
        jsr     ED_INS_KEY
        jmp     edop_redraw
edop_norm:
        jsr     ED_NORM_KEY
edop_redraw:
        jsr     ED_DRAW                   ; one frame per key
        jmp     edop_loop
edop_exit:
        ; restore a plain console for the caller
        lda     #7
        ldx     #0
        jsr     FB_FB
        lda     #CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        sec
        rts
edop_close_fail:
        jsr     F_CLOSE
edop_fail:
        clc
        rts

; ED_DETECT_TERM: scan INCRED..EDEND for the first CR or LF.
; EDTERM = 2 (CRLF), 1 (CR only), 0 (LF only); default 2.
ED_DETECT_TERM:
        lda     #2
        sta     EDTERM
        lda     #<INCRED
        sta     EDTXTPT
        lda     #>INCRED
        sta     EDTXTPT+1
edt_loop:
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     edt_get
        bne     edt_done
        lda     EDTXTPT
        cmp     EDEND
        bcs     edt_done
edt_get:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     edt_cr
        cmp     #$0A
        bne     edt_next
        lda     #0
        sta     EDTERM
        rts
edt_cr:
        ; CR: CRLF if a LF follows, else CR only
        inc     EDTXTPT
        bne     edt_cr2
        inc     EDTXTPT+1
edt_cr2:
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     edt_cr3
        bne     edt_cr_only
        lda     EDTXTPT
        cmp     EDEND
        bcs     edt_cr_only
edt_cr3:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0A
        beq     edt_done                  ; EDTERM already 2
edt_cr_only:
        lda     #1
        sta     EDTERM
        rts
edt_next:
        inc     EDTXTPT
        bne     edt_loop
        inc     EDTXTPT+1
        jmp     edt_loop
edt_done:
        rts

; ED_SYNC: recompute EDNUM (1-based) and EDCOL from EDCUR by
; scanning INCRED..EDCUR, treating CRLF as one line break.
; Clobbers A, X, Y, EDTXTPT, EDDST (last line start).
ED_SYNC:
        lda     #1
        sta     EDNUM
        lda     #0
        sta     EDNUM+1
        lda     #<INCRED
        sta     EDTXTPT
        lda     #>INCRED
        sta     EDTXTPT+1
        lda     #<INCRED
        sta     EDDST
        lda     #>INCRED
        sta     EDDST+1
eds_loop:
        lda     EDTXTPT+1
        cmp     EDCUR+1
        bcc     eds_get
        bne     eds_done
        lda     EDTXTPT
        cmp     EDCUR
        bcs     eds_done
eds_get:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     eds_cr
        cmp     #$0A
        bne     eds_next
        ; LF: new line
        inc     EDNUM
        bne     eds_lf1
        inc     EDNUM+1
eds_lf1:
        inc     EDTXTPT
        bne     eds_lf2
        inc     EDTXTPT+1
eds_lf2:
        lda     EDTXTPT
        sta     EDDST
        lda     EDTXTPT+1
        sta     EDDST+1
        jmp     eds_loop
eds_cr:
        inc     EDNUM
        bne     eds_c1
        inc     EDNUM+1
eds_c1:
        inc     EDTXTPT
        bne     eds_c2
        inc     EDTXTPT+1
eds_c2:
        ; skip a following LF (CRLF = one break)
        lda     EDTXTPT+1
        cmp     EDCUR+1
        bcc     eds_c3
        bne     eds_c4
        lda     EDTXTPT
        cmp     EDCUR
        bcs     eds_c4
eds_c3:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0A
        bne     eds_c4
        inc     EDTXTPT
        bne     eds_c4
        inc     EDTXTPT+1
eds_c4:
        lda     EDTXTPT
        sta     EDDST
        lda     EDTXTPT+1
        sta     EDDST+1
        jmp     eds_loop
eds_next:
        inc     EDTXTPT
        bne     eds_loop
        inc     EDTXTPT+1
        jmp     eds_loop
eds_done:
        ; EDCOL = EDCUR - EDDST
        sec
        lda     EDCUR
        sbc     EDDST
        sta     EDCOL
        lda     EDCUR+1
        sbc     EDDST+1
        sta     EDCOL+1
        rts

; ED_LINE_START: EDTXTPT := start of the line containing EDTXTPT.
ED_LINE_START:
        lda     EDTXTPT+1
        cmp     #>INCRED
        bcc     els_done
        bne     els_dec
        lda     EDTXTPT
        cmp     #<INCRED
        beq     els_done
els_dec:
        sec
        lda     EDTXTPT
        sbc     #1
        sta     EDTXTPT
        bcs     els_chk
        dec     EDTXTPT+1
els_chk:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     els_inc
        cmp     #$0A
        beq     els_inc
        jmp     els_dec
els_inc:
        inc     EDTXTPT
        bne     els_done
        inc     EDTXTPT+1
els_done:
        rts

; ED_LINE_END: EDTXTPT := first CR/LF at or after EDTXTPT, or EDEND.
ED_LINE_END:
ele_loop:
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     ele_get
        bne     ele_done
        lda     EDTXTPT
        cmp     EDEND
        bcs     ele_done
ele_get:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     ele_done
        cmp     #$0A
        beq     ele_done
        inc     EDTXTPT
        bne     ele_loop
        inc     EDTXTPT+1
        jmp     ele_loop
ele_done:
        rts

; ED_NEXT_LINE: EDTXTPT (a line start) := next line start, or EDEND.
ED_NEXT_LINE:
        jsr     ED_LINE_END
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     enl_chk
        bne     enl_done
        lda     EDTXTPT
        cmp     EDEND
        bcs     enl_done
enl_chk:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        bne     enl_lf
        inc     EDTXTPT
        bne     enl_cr2
        inc     EDTXTPT+1
enl_cr2:
        ; skip a following LF (CRLF)
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     enl_cr3
        bne     enl_done
        lda     EDTXTPT
        cmp     EDEND
        bcs     enl_done
enl_cr3:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0A
        bne     enl_done
        inc     EDTXTPT
        bne     enl_done
        inc     EDTXTPT+1
        rts
enl_lf:
        inc     EDTXTPT
        bne     enl_done
        inc     EDTXTPT+1
enl_done:
        rts

; ED_PREV_LINE: EDTXTPT (a line start) := previous line start.
ED_PREV_LINE:
        lda     EDTXTPT+1
        cmp     #>INCRED
        bcc     epv_done
        bne     epv_dec
        lda     EDTXTPT
        cmp     #<INCRED
        beq     epv_done
epv_dec:
        sec
        lda     EDTXTPT
        sbc     #1
        sta     EDTXTPT
        bcs     epv_done
        dec     EDTXTPT+1
epv_done:
        jmp     ED_LINE_START

; ED_GOTO_COL: EDCUR is at a line start; advance to column EDGOAL
; (clamped to the line end). EDCOL tracks the byte column.
ED_GOTO_COL:
egc_loop:
        lda     EDCOL+1
        cmp     EDGOAL+1
        bcc     egc_adv
        bne     egc_done
        lda     EDCOL
        cmp     EDGOAL
        bcs     egc_done
egc_adv:
        lda     EDCUR+1
        cmp     EDEND+1
        bcc     egc_chk
        bne     egc_done
        lda     EDCUR
        cmp     EDEND
        bcs     egc_done
egc_chk:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     egc_done
        cmp     #$0A
        beq     egc_done
        inc     EDCUR
        bne     egc_c1
        inc     EDCUR+1
egc_c1:
        inc     EDCOL
        bne     egc_loop
        inc     EDCOL+1
        jmp     egc_loop
egc_done:
        rts

; ED_MOVE_DOWN: one line down, preserving EDGOAL.
ED_MOVE_DOWN:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_START
        lda     EDTXTPT
        sta     EDDST
        lda     EDTXTPT+1
        sta     EDDST+1
        jsr     ED_LINE_END
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     emd_go
        bne     emd_done
        lda     EDTXTPT
        cmp     EDEND
        bcs     emd_done                 ; last line: no next line
emd_go:
        lda     EDDST
        sta     EDTXTPT
        lda     EDDST+1
        sta     EDTXTPT+1
        jsr     ED_NEXT_LINE
        lda     EDTXTPT
        sta     EDCUR
        lda     EDTXTPT+1
        sta     EDCUR+1
        lda     #0
        sta     EDCOL
        sta     EDCOL+1
        jsr     ED_GOTO_COL
        jsr     ED_SYNC
emd_done:
        rts

; ED_MOVE_UP: one line up, preserving EDGOAL.
ED_MOVE_UP:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_START
        lda     EDTXTPT+1
        cmp     #>INCRED
        bcc     emu_done
        bne     emu_go
        lda     EDTXTPT
        cmp     #<INCRED
        beq     emu_done
emu_go:
        jsr     ED_PREV_LINE
        lda     EDTXTPT
        sta     EDCUR
        lda     EDTXTPT+1
        sta     EDCUR+1
        lda     #0
        sta     EDCOL
        sta     EDCOL+1
        jsr     ED_GOTO_COL
        jsr     ED_SYNC
emu_done:
        rts

; ED_MOVE_LEFT: one byte left, not past the line start.
ED_MOVE_LEFT:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_START
        lda     EDCUR+1
        cmp     EDTXTPT+1
        bcc     eml_done
        bne     eml_dec
        lda     EDCUR
        cmp     EDTXTPT
        beq     eml_done
eml_dec:
        sec
        lda     EDCUR
        sbc     #1
        sta     EDCUR
        bcs     eml_c1
        dec     EDCUR+1
eml_c1:
        sec
        lda     EDCOL
        sbc     #1
        sta     EDCOL
        bcs     eml_done
        dec     EDCOL+1
eml_done:
        rts

; ED_MOVE_RIGHT: one byte right, not past the line end.
ED_MOVE_RIGHT:
        lda     EDCUR+1
        cmp     EDEND+1
        bcc     emr_chk
        bne     emr_done
        lda     EDCUR
        cmp     EDEND
        bcs     emr_done
emr_chk:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     emr_done
        cmp     #$0A
        beq     emr_done
        inc     EDCUR
        bne     emr_c1
        inc     EDCUR+1
emr_c1:
        inc     EDCOL
        bne     emr_done
        inc     EDCOL+1
emr_done:
        rts

; ED_HOME: cursor to the line start.
ED_HOME:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_START
        lda     EDTXTPT
        sta     EDCUR
        lda     EDTXTPT+1
        sta     EDCUR+1
        jsr     ED_SYNC
        rts

; ED_END_LINE: cursor to the line end (before the terminator).
ED_END_LINE:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_START
        jsr     ED_LINE_END
        lda     EDTXTPT
        sta     EDCUR
        lda     EDTXTPT+1
        sta     EDCUR+1
        jsr     ED_SYNC
        rts

; ED_GOTO_FIRST: cursor to INCRED.
ED_GOTO_FIRST:
        lda     #<INCRED
        sta     EDCUR
        lda     #>INCRED
        sta     EDCUR+1
        jsr     ED_SYNC
        rts

; ED_GOTO_LAST: cursor to the last line start.
ED_GOTO_LAST:
        lda     #<INCRED
        sta     EDDST
        lda     #>INCRED
        sta     EDDST+1
egl_loop:
        lda     EDDST
        sta     EDTXTPT
        lda     EDDST+1
        sta     EDTXTPT+1
        jsr     ED_LINE_END
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     egl_next
        bne     egl_done
        lda     EDTXTPT
        cmp     EDEND
        bcs     egl_done
egl_next:
        lda     EDDST
        sta     EDTXTPT
        lda     EDDST+1
        sta     EDTXTPT+1
        jsr     ED_NEXT_LINE
        lda     EDTXTPT
        sta     EDDST
        lda     EDTXTPT+1
        sta     EDDST+1
        jmp     egl_loop
egl_done:
        lda     EDDST
        sta     EDCUR
        lda     EDDST+1
        sta     EDCUR+1
        jsr     ED_SYNC
        rts

; ED_PAGE: A = +1 (down) or -1 (up): move ED_RMAX lines.
ED_PAGE:
        sta     ED_TMP2
        lda     ED_TMP2
        bmi     edp_up
edp_dn:
        lda     ED_RMAX
        sta     ED_TMP3
edp_dn_loop:
        lda     ED_TMP3
        beq     edp_done
        jsr     ED_MOVE_DOWN
        dec     ED_TMP3
        jmp     edp_dn_loop
edp_up:
        lda     ED_RMAX
        sta     ED_TMP3
edp_up_loop:
        lda     ED_TMP3
        beq     edp_done
        jsr     ED_MOVE_UP
        dec     ED_TMP3
        jmp     edp_up_loop
edp_done:
        rts

; ED_SHIFT_UP: move EDCNT bytes from (EDSRC) to (EDDST) with
; EDDST > EDSRC; copies backwards. (Old ED_MOVDN.)
ED_SHIFT_UP:
        lda     EDCNT
        ora     EDCNT+1
        beq     esu_done
        clc
        lda     EDSRC
        adc     EDCNT
        sta     EDSRC
        lda     EDSRC+1
        adc     EDCNT+1
        sta     EDSRC+1
        clc
        lda     EDDST
        adc     EDCNT
        sta     EDDST
        lda     EDDST+1
        adc     EDCNT+1
        sta     EDDST+1
esu_loop:
        sec
        lda     EDSRC
        sbc     #1
        sta     EDSRC
        bcs     esu_s2
        dec     EDSRC+1
esu_s2:
        sec
        lda     EDDST
        sbc     #1
        sta     EDDST
        bcs     esu_d2
        dec     EDDST+1
esu_d2:
        ldy     #0
        lda     (EDSRC),Y
        sta     (EDDST),Y
        sec
        lda     EDCNT
        sbc     #1
        sta     EDCNT
        lda     EDCNT+1
        bcs     esu_nb
        dec     A
        sta     EDCNT+1
esu_nb:
        lda     EDCNT
        ora     EDCNT+1
        bne     esu_loop
esu_done:
        rts

; ED_SHIFT_DOWN: move EDCNT bytes from (EDSRC) to (EDDST) with
; EDDST < EDSRC; copies forwards. (Old ED_MOVEUP.)
ED_SHIFT_DOWN:
        lda     EDCNT
        ora     EDCNT+1
        beq     esd_done
esd_loop:
        ldy     #0
        lda     (EDSRC),Y
        sta     (EDDST),Y
        inc     EDSRC
        bne     esd_s1
        inc     EDSRC+1
esd_s1:
        inc     EDDST
        bne     esd_d1
        inc     EDDST+1
esd_d1:
        sec
        lda     EDCNT
        sbc     #1
        sta     EDCNT
        lda     EDCNT+1
        bcs     esd_nb
        dec     A
        sta     EDCNT+1
esd_nb:
        lda     EDCNT
        ora     EDCNT+1
        bne     esd_loop
esd_done:
        rts

; ED_INSERT_BYTE: A = byte, inserted at EDCUR (EDCUR++).
; Refused (EDMSG = 6) when the buffer is full ($FC00).
ED_INSERT_BYTE:
        sta     ED_TMP2
        lda     EDEND+1
        cmp     #>$FC00
        bcc     eib_go
        bne     eib_full
        lda     EDEND
        cmp     #<$FC00
        bcc     eib_go
eib_full:
        lda     #6
        sta     EDMSG
        rts
eib_go:
        lda     EDCUR
        sta     EDSRC
        lda     EDCUR+1
        sta     EDSRC+1
        clc
        lda     EDCUR
        adc     #1
        sta     EDDST
        lda     EDCUR+1
        adc     #0
        sta     EDDST+1
        sec
        lda     EDEND
        sbc     EDCUR
        sta     EDCNT
        lda     EDEND+1
        sbc     EDCUR+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     eib_store
        jsr     ED_SHIFT_UP
eib_store:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        ldy     #0
        lda     ED_TMP2
        sta     (EDTXTPT),Y
        inc     EDEND
        bne     eib_c1
        inc     EDEND+1
eib_c1:
        inc     EDCUR
        bne     eib_c2
        inc     EDCUR+1
eib_c2:
        lda     #1
        sta     EDMOD
        rts

; ED_INSERT_TERM: insert the file's line terminator at EDCUR.
ED_INSERT_TERM:
        lda     EDTERM
        cmp     #1
        beq     eit_cr
        cmp     #0
        beq     eit_lf
        lda     #$0D
        jsr     ED_INSERT_BYTE
        lda     #$0A
        jmp     ED_INSERT_BYTE
eit_cr:
        lda     #$0D
        jmp     ED_INSERT_BYTE
eit_lf:
        lda     #$0A
        jmp     ED_INSERT_BYTE

; ED_DELETE_AT: delete the byte at EDCUR (no-op at EDEND or on a
; terminator). EDCUR unchanged.
ED_DELETE_AT:
        lda     EDCUR+1
        cmp     EDEND+1
        bcc     eda_chk
        bne     eda_done
        lda     EDCUR
        cmp     EDEND
        bcs     eda_done
eda_chk:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     eda_done
        cmp     #$0A
        beq     eda_done
        clc
        lda     EDCUR
        adc     #1
        sta     EDSRC
        lda     EDCUR+1
        adc     #0
        sta     EDSRC+1
        lda     EDCUR
        sta     EDDST
        lda     EDCUR+1
        sta     EDDST+1
        sec
        lda     EDEND
        sbc     EDSRC
        sta     EDCNT
        lda     EDEND+1
        sbc     EDSRC+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     eda_shrink
        jsr     ED_SHIFT_DOWN
eda_shrink:
        sec
        lda     EDEND
        sbc     #1
        sta     EDEND
        bcs     eda_c1
        dec     EDEND+1
eda_c1:
        lda     #1
        sta     EDMOD
eda_done:
        rts

; ED_DELETE_BEFORE: BACKSPACE. Deletes the byte before EDCUR,
; joining lines when EDCUR is at a line start (CRLF removed as a
; pair). No-op at INCRED.
ED_DELETE_BEFORE:
        lda     EDCUR+1
        cmp     #>INCRED
        bcc     edb_t_done
        bne     edb_go
        lda     EDCUR
        cmp     #<INCRED
        beq     edb_t_done
        jmp     edb_go
edb_t_done: jmp     edb_done
edb_t_one:  jmp     edb_one
edb_go:
        ; previous byte LF and the one before CR -> remove both
        sec
        lda     EDCUR
        sbc     #1
        sta     EDTXTPT
        bcs     edb_p1
        dec     EDTXTPT+1
edb_p1:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0A
        bne     edb_t_one
        lda     EDTXTPT+1
        cmp     #>INCRED
        bcc     edb_t_one
        bne     edb_crlf
        lda     EDTXTPT
        cmp     #<INCRED
        beq     edb_t_one
edb_crlf:
        sec
        lda     EDTXTPT
        sbc     #1
        sta     ED_TMP3
        bcs     edb_c2
        lda     EDTXTPT+1
        sec
        sbc     #1
        sta     ED_TMP2
        bra     edb_c3
edb_c2:
        lda     EDTXTPT+1
        sta     ED_TMP2
edb_c3:
        lda     ED_TMP3
        sta     EDTXTPT
        lda     ED_TMP2
        sta     EDTXTPT+1
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        bne     edb_one
        ; delete the CRLF pair: dest = EDCUR-2, src = EDCUR
        lda     ED_TMP3
        sta     EDDST
        lda     ED_TMP2
        sta     EDDST+1
        lda     EDCUR
        sta     EDSRC
        lda     EDCUR+1
        sta     EDSRC+1
        sec
        lda     EDEND
        sbc     EDCUR
        sta     EDCNT
        lda     EDEND+1
        sbc     EDCUR+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     edb_shrink2
        jsr     ED_SHIFT_DOWN
edb_shrink2:
        sec
        lda     EDEND
        sbc     #2
        sta     EDEND
        bcs     edb_c4
        dec     EDEND+1
edb_c4:
        sec
        lda     EDCUR
        sbc     #2
        sta     EDCUR
        bcs     edb_mod
        dec     EDCUR+1
        jmp     edb_mod
edb_one:
        ; delete one byte before EDCUR
        sec
        lda     EDCUR
        sbc     #1
        sta     EDDST
        bcs     edb_o1
        dec     EDDST+1
edb_o1:
        lda     EDCUR
        sta     EDSRC
        lda     EDCUR+1
        sta     EDSRC+1
        sec
        lda     EDEND
        sbc     EDCUR
        sta     EDCNT
        lda     EDEND+1
        sbc     EDCUR+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     edb_shrink1
        jsr     ED_SHIFT_DOWN
edb_shrink1:
        sec
        lda     EDEND
        sbc     #1
        sta     EDEND
        bcs     edb_c5
        dec     EDEND+1
edb_c5:
        sec
        lda     EDCUR
        sbc     #1
        sta     EDCUR
        bcs     edb_mod
        dec     EDCUR+1
edb_mod:
        lda     #1
        sta     EDMOD
edb_done:
        rts

; ED_DELETE_LINE: dd -- delete the current line including its
; terminator (the last line without a terminator is removed to
; EDEND). Cursor goes to the line start (clamped to EDEND).
ED_DELETE_LINE:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_START
        lda     EDTXTPT
        sta     EDDST
        lda     EDTXTPT+1
        sta     EDDST+1
        jsr     ED_LINE_END
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     edl_go
        bne     edl_last
        lda     EDTXTPT
        cmp     EDEND
        bcs     edl_last
edl_go:
        lda     EDDST
        sta     EDTXTPT
        lda     EDDST+1
        sta     EDTXTPT+1
        jsr     ED_NEXT_LINE
        jmp     edl_shift
edl_last:
        lda     EDEND
        sta     EDTXTPT
        lda     EDEND+1
        sta     EDTXTPT+1
edl_shift:
        ; delete [EDDST, EDTXTPT): src = EDTXTPT, dst = EDDST.
        ; Save the line start: ED_SHIFT_DOWN advances EDDST.
        lda     EDDST
        sta     ED_TMP3
        lda     EDDST+1
        sta     ED_TMP2
        lda     EDTXTPT
        sta     EDSRC
        lda     EDTXTPT+1
        sta     EDSRC+1
        sec
        lda     EDEND
        sbc     EDSRC
        sta     EDCNT
        lda     EDEND+1
        sbc     EDSRC+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     edl_shrink
        jsr     ED_SHIFT_DOWN
edl_shrink:
        ; EDEND -= (EDTXTPT - saved line start)
        sec
        lda     EDTXTPT
        sbc     ED_TMP3
        sta     EDCNT
        lda     EDTXTPT+1
        sbc     ED_TMP2
        sta     EDCNT+1
        sec
        lda     EDEND
        sbc     EDCNT
        sta     EDEND
        lda     EDEND+1
        sbc     EDCNT+1
        sta     EDEND+1
        lda     ED_TMP3
        sta     EDCUR
        lda     ED_TMP2
        sta     EDCUR+1
        ; clamp EDCUR to EDEND
        lda     EDCUR+1
        cmp     EDEND+1
        bcc     edl_mod
        bne     edl_clamp
        lda     EDCUR
        cmp     EDEND
        bcc     edl_mod
edl_clamp:
        lda     EDEND
        sta     EDCUR
        lda     EDEND+1
        sta     EDCUR+1
edl_mod:
        lda     #1
        sta     EDMOD
        jsr     ED_SYNC
        rts

; ED_DELETE_TO_EOL: D -- delete from EDCUR to the line end.
ED_DELETE_TO_EOL:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_END
        ; delete [EDCUR, EDTXTPT)
        lda     EDTXTPT
        sta     EDSRC
        lda     EDTXTPT+1
        sta     EDSRC+1
        sec
        lda     EDEND
        sbc     EDSRC
        sta     EDCNT
        lda     EDEND+1
        sbc     EDSRC+1
        sta     EDCNT+1
        lda     EDCNT
        ora     EDCNT+1
        beq     ede_shrink
        lda     EDCUR
        sta     EDDST
        lda     EDCUR+1
        sta     EDDST+1
        jsr     ED_SHIFT_DOWN
ede_shrink:
        sec
        lda     EDTXTPT
        sbc     EDCUR
        sta     EDCNT
        lda     EDTXTPT+1
        sbc     EDCUR+1
        sta     EDCNT+1
        sec
        lda     EDEND
        sbc     EDCNT
        sta     EDEND
        lda     EDEND+1
        sbc     EDCNT+1
        sta     EDEND+1
        lda     #1
        sta     EDMOD
        jsr     ED_SYNC
        rts

; ED_ENSURE_VISIBLE: keep EDCUR on screen, scrolling EDTOP.
ED_ENSURE_VISIBLE:
        lda     EDCUR+1
        cmp     EDTOP+1
        bcc     ee_t_above
        bne     ee_below
        lda     EDCUR
        cmp     EDTOP
        bcc     ee_t_above
        jmp     ee_below
ee_t_above: jmp     ee_above
ee_below:
        ; row of EDCUR relative to EDTOP (ED_TMP)
        lda     #0
        sta     ED_TMP
        lda     EDTOP
        sta     EDTXTPT
        lda     EDTOP+1
        sta     EDTXTPT+1
ee_loop:
        lda     EDTXTPT+1
        cmp     EDCUR+1
        bcc     ee_get
        bne     ee_check
        lda     EDTXTPT
        cmp     EDCUR
        bcs     ee_check
ee_get:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     ee_cr
        cmp     #$0A
        bne     ee_next
        inc     ED_TMP
        inc     EDTXTPT
        bne     ee_loop
        inc     EDTXTPT+1
        jmp     ee_loop
ee_cr:
        inc     ED_TMP
        inc     EDTXTPT
        bne     ee_cr2
        inc     EDTXTPT+1
ee_cr2:
        lda     EDTXTPT+1
        cmp     EDCUR+1
        bcc     ee_cr3
        bne     ee_loop
        lda     EDTXTPT
        cmp     EDCUR
        bcs     ee_loop
ee_cr3:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0A
        bne     ee_loop
        inc     EDTXTPT
        bne     ee_loop
        inc     EDTXTPT+1
        jmp     ee_loop
ee_next:
        inc     EDTXTPT
        bne     ee_loop
        inc     EDTXTPT+1
        jmp     ee_loop
ee_check:
        lda     ED_TMP
        cmp     ED_RMAX
        bcc     ee_done
        ; scroll one line: EDTOP = next line start
        lda     EDTOP
        sta     EDTXTPT
        lda     EDTOP+1
        sta     EDTXTPT+1
        jsr     ED_NEXT_LINE
        lda     EDTXTPT
        sta     EDTOP
        lda     EDTXTPT+1
        sta     EDTOP+1
        dec     ED_TMP
        jmp     ee_check
ee_above:
        lda     EDCUR
        sta     EDTXTPT
        lda     EDCUR+1
        sta     EDTXTPT+1
        jsr     ED_LINE_START
        lda     EDTXTPT
        sta     EDTOP
        lda     EDTXTPT+1
        sta     EDTOP+1
ee_done:
        rts

; ED_CURSOR_POS: EDROW / ED_SCOL of EDCUR relative to EDTOP,
; expanding tabs to the next multiple of 4.
ED_CURSOR_POS:
        lda     #0
        sta     EDROW
        sta     ED_SCOL
        lda     EDTOP
        sta     EDTXTPT
        lda     EDTOP+1
        sta     EDTXTPT+1
ecp_loop:
        lda     EDTXTPT+1
        cmp     EDCUR+1
        bcc     ecp_get
        bne     ecp_done
        lda     EDTXTPT
        cmp     EDCUR
        bcs     ecp_done
ecp_get:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     ecp_cr
        cmp     #$0A
        bne     ecp_next
        inc     EDROW
        lda     #0
        sta     ED_SCOL
        inc     EDTXTPT
        bne     ecp_loop
        inc     EDTXTPT+1
        jmp     ecp_loop
ecp_cr:
        inc     EDROW
        lda     #0
        sta     ED_SCOL
        inc     EDTXTPT
        bne     ecp_cr2
        inc     EDTXTPT+1
ecp_cr2:
        lda     EDTXTPT+1
        cmp     EDCUR+1
        bcc     ecp_cr3
        bne     ecp_loop
        lda     EDTXTPT
        cmp     EDCUR
        bcs     ecp_loop
ecp_cr3:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0A
        bne     ecp_loop
        inc     EDTXTPT
        bne     ecp_loop
        inc     EDTXTPT+1
        jmp     ecp_loop
ecp_next:
        cmp     #$09
        beq     ecp_tab
        inc     ED_SCOL
        inc     EDTXTPT
        bne     ecp_loop
        inc     EDTXTPT+1
        jmp     ecp_loop
ecp_tab:
        ; ED_SCOL = (ED_SCOL + 4) & ~3
        clc
        lda     ED_SCOL
        adc     #4
        and     #$FC
        sta     ED_SCOL
        inc     EDTXTPT
        bne     ecp_loop
        inc     EDTXTPT+1
        jmp     ecp_loop
ecp_done:
        rts

; ED_PRINT_DEC: print SV (16-bit) as unsigned decimal.
; Repeated subtraction by 10; digits buffered at $04A8, printed reversed.
ED_PRINT_DEC:
        lda     SVL
        ora     SVH
        bne     epd_nz
        lda     #'0'
        jsr     WriteCharacter
        rts
epd_nz:
        lda     #0
        sta     $04B0                  ; digit count
epd_div:
        lda     #0
        sta     $55
        sta     $56                    ; quot = 0
epd_sub:
        lda     SVH
        bne     epd_do_sub
        lda     SVL
        cmp     #10
        bcc     epd_rem
epd_do_sub:
        sec
        lda     SVL
        sbc     #10
        sta     SVL
        lda     SVH
        sbc     #0
        sta     SVH
        inc     $55
        bne     epd_sub
        inc     $56
        jmp     epd_sub
epd_rem:
        ldx     $04B0
        lda     SVL
        ora     #'0'
        sta     $04A8,X
        inc     $04B0
        lda     $55
        sta     SVL
        lda     $56
        sta     SVH
        lda     $55
        ora     $56
        bne     epd_div
        ldx     $04B0
        dex
epd_print:
        lda     $04A8,X
        jsr     WriteCharacter
        dex
        bpl     epd_print
        rts

; ED_STR: NUL-terminated string at (PTRL), A = max chars.
ED_STR:
        sta     ED_TMP
        ldy     #0
edstr_loop:
        lda     ED_TMP
        beq     edstr_done
        lda     (PTRL),Y
        beq     edstr_done
        jsr     WriteCharacter
        iny
        dec     ED_TMP
        jmp     edstr_loop
edstr_done:
        rts

; ED_DRAW: full redraw -- text rows from EDTOP, status row, cursor.
ED_DRAW:
        jsr     ED_ENSURE_VISIBLE
        lda     #CON_CLR
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     #1
        sta     API_PARAMETERS+0
        lda     #CON_VIS
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        lda     #7
        ldx     #0
        jsr     FB_FB
        lda     EDTOP
        sta     EDTXTPT
        lda     EDTOP+1
        sta     EDTXTPT+1
        lda     #0
        sta     EDROW
        jmp     edr_row
edr_t_status: jmp    edr_status
edr_t_rowend: jmp    edr_row_end
edr_row:
        lda     EDROW
        cmp     ED_RMAX
        bcs     edr_t_status
        lda     EDTXTPT
        sta     EDDST
        lda     EDTXTPT+1
        sta     EDDST+1
        lda     #0
        ldx     EDROW
        jsr     FB_POS
        lda     EDW
        sta     ED_TMP              ; remaining width
        lda     #0
        sta     ED_TMP2             ; screen column
edr_char:
        lda     ED_TMP
        beq     edr_t_rowend
        lda     EDTXTPT+1
        cmp     EDEND+1
        bcc     edr_get
        bne     edr_blank
        lda     EDTXTPT
        cmp     EDEND
        bcs     edr_blank
edr_get:
        ldy     #0
        lda     (EDTXTPT),Y
        cmp     #$0D
        beq     edr_t_rowend
        cmp     #$0A
        beq     edr_t_rowend
        cmp     #$09
        beq     edr_tab
        cmp     #32
        bcc     edr_dot
        cmp     #127
        bcs     edr_dot
        jsr     WriteCharacter
        dec     ED_TMP
        inc     ED_TMP2
        inc     EDTXTPT
        bne     edr_char
        inc     EDTXTPT+1
        jmp     edr_char
edr_dot:
        lda     #'.'
        jsr     WriteCharacter
        dec     ED_TMP
        inc     ED_TMP2
        inc     EDTXTPT
        bne     edr_char
        inc     EDTXTPT+1
        jmp     edr_char
edr_tab:
        ; spaces to the next multiple of 4
        lda     ED_TMP2
        and     #3
        eor     #3
        inc     A
        sta     ED_TMP3             ; spaces needed
edr_tab_loop:
        lda     ED_TMP
        beq     edr_tab_done
        lda     ED_TMP3
        beq     edr_tab_done
        lda     #' '
        jsr     WriteCharacter
        dec     ED_TMP
        inc     ED_TMP2
        dec     ED_TMP3
        jmp     edr_tab_loop
edr_tab_done:
        inc     EDTXTPT
        bne     edr_char
        inc     EDTXTPT+1
        jmp     edr_char
edr_blank:
        ; ED_DRAW cleared the screen first, so blank rows need
        ; no padding -- just advance to the next row.
        jmp     edr_row_next
edr_row_end:
edr_row_next:
        lda     EDDST
        sta     EDTXTPT
        lda     EDDST+1
        sta     EDTXTPT+1
        jsr     ED_NEXT_LINE
        inc     EDROW
        jmp     edr_row
edr_t_cmd: jmp     edr_cmdline
edr_status:
        jsr     ED_CURSOR_POS
        lda     EDMODE
        cmp     #2
        beq     edr_t_cmd
        lda     #0
        ldx     EDH
        dex
        jsr     FB_POS
        lda     #3
        ldx     #0
        jsr     FB_FB
        ; filename
        ldy     #0
        lda     EDNAME
        sta     ED_TMP
        ldy     #1
edr_name:
        lda     ED_TMP
        beq     edr_name_done
        lda     EDNAME,Y
        jsr     WriteCharacter
        iny
        dec     ED_TMP
        jmp     edr_name
edr_name_done:
        lda     #' '
        jsr     WriteCharacter
        lda     #' '
        jsr     WriteCharacter
        lda     #<ED_LN
        sta     PTRL
        lda     #>ED_LN
        sta     PTRH
        lda     #255
        jsr     ED_STR
        lda     EDNUM
        sta     SVL
        lda     EDNUM+1
        sta     SVH
        jsr     ED_PRINT_DEC
        lda     #<ED_COL
        sta     PTRL
        lda     #>ED_COL
        sta     PTRH
        lda     #255
        jsr     ED_STR
        lda     EDCOL
        sta     SVL
        lda     EDCOL+1
        sta     SVH
        jsr     ED_PRINT_DEC
        lda     #' '
        jsr     WriteCharacter
        lda     EDMODE
        beq     edr_mnorm
        lda     #<ED_MODE_INS
        sta     PTRL
        lda     #>ED_MODE_INS
        sta     PTRH
        bra     edr_mprint
edr_mnorm:
        lda     #<ED_MODE_NORM
        sta     PTRL
        lda     #>ED_MODE_NORM
        sta     PTRH
edr_mprint:
        lda     #255
        jsr     ED_STR
        lda     EDMOD
        beq     edr_msg
        lda     #' '
        jsr     WriteCharacter
        lda     #'['
        jsr     WriteCharacter
        lda     #'+'
        jsr     WriteCharacter
        lda     #']'
        jsr     WriteCharacter
edr_msg:
        lda     EDMSG
        beq     edr_cursor
        lda     #' '
        jsr     WriteCharacter
        lda     EDMSG
        cmp     #1
        beq     edr_msg1
        cmp     #2
        beq     edr_msg2
        cmp     #3
        beq     edr_msg3
        cmp     #4
        beq     edr_msg4
        cmp     #5
        beq     edr_msg5
        cmp     #6
        beq     edr_msg6
        jmp     edr_cursor
edr_msg1:
        lda     #<ED_MSG_SAVED
        sta     PTRL
        lda     #>ED_MSG_SAVED
        sta     PTRH
        bra     edr_msgprint
edr_msg2:
        lda     #<ED_MSG_UNSAVED
        sta     PTRL
        lda     #>ED_MSG_UNSAVED
        sta     PTRH
        bra     edr_msgprint
edr_msg3:
        lda     #<ED_MSG_BIG
        sta     PTRL
        lda     #>ED_MSG_BIG
        sta     PTRH
        bra     edr_msgprint
edr_msg4:
        lda     #<ED_MSG_OPEN
        sta     PTRL
        lda     #>ED_MSG_OPEN
        sta     PTRH
        bra     edr_msgprint
edr_msg5:
        lda     #<ED_MSG_WRITE
        sta     PTRL
        lda     #>ED_MSG_WRITE
        sta     PTRH
        bra     edr_msgprint
edr_msg6:
        lda     #<ED_MSG_FULL
        sta     PTRL
        lda     #>ED_MSG_FULL
        sta     PTRH
edr_msgprint:
        lda     #255
        jsr     ED_STR
edr_cursor:
        lda     ED_SCOL
        ldx     EDROW
        jsr     FB_POS
        jsr     ED_CURSOR_TOGGLE
        rts
edr_cmdline:
        lda     #0
        ldx     EDH
        dex
        jsr     FB_POS
        lda     #3
        ldx     #0
        jsr     FB_FB
        lda     #':'
        jsr     WriteCharacter
        ldx     #0
edr_cmdloop:
        cpx     EDCLEN
        bcs     edr_cmdcursor
        lda     EDCMD,X
        jsr     WriteCharacter
        inx
        jmp     edr_cmdloop
edr_cmdcursor:
        clc
        lda     EDCLEN
        adc     #1
        ldx     EDH
        dex
        jsr     FB_POS
        jsr     ED_CURSOR_TOGGLE
        rts
; ED_CURSOR_TOGGLE: invert the cursor cell (2,16). ED_DRAW cleared
; and redrew the frame first, so one toggle per draw leaves the
; cursor block visible.
ED_CURSOR_TOGGLE:
        lda     #CON_REV
        sta     API_FUNCTION
        lda     #GRP_CONSOLE
        sta     API_COMMAND
        jsr     WaitMessage
        rts

; ED_WRITE: write INCRED..EDEND to EDNAME (mode 3). Returns C=1
; on success (EDMOD cleared, EDMSG = 1), C=0 on failure
; (EDMSG = 5, EDMOD kept).
ED_WRITE:
        ; EDNAME -> NAMBUF
        lda     EDNAME
        sta     NAMBUF
        ldy     #1
edw_cp:
        lda     EDNAME
        cmp     #1
        bcc     edw_cp2
        lda     EDNAME,Y
        sta     NAMBUF,Y
        iny
        lda     EDNAME
        cpy     EDNAME
        bcc     edw_cp
edw_cp2:
        lda     #3                        ; mode 3: create / truncate
        sta     FMODE
        jsr     F_OPEN
        lda     FERR
        bne     edw_fail
        sec
        lda     EDEND
        sbc     #<INCRED
        sta     API_PARAMETERS+3
        lda     EDEND+1
        sbc     #>INCRED
        sta     API_PARAMETERS+4
        lda     #<INCRED
        sta     API_PARAMETERS+1
        lda     #>INCRED
        sta     API_PARAMETERS+2
        lda     #FCHAN
        sta     API_PARAMETERS+0
        lda     #FILE_WRITE
        jsr     FIO_TRIG
        lda     API_ERROR
        bne     edw_close_fail
        jsr     F_CLOSE
        stz     EDMOD
        lda     #1
        sta     EDMSG
        sec
        rts
edw_close_fail:
        jsr     F_CLOSE
edw_fail:
        lda     #5
        sta     EDMSG
        clc
        rts

; ED_CMD_EXEC: run the ':' command in EDCMD (upper-cased).
ED_CMD_EXEC:
        lda     EDCLEN
        beq     ece_unknown
        cmp     #1
        beq     ece_len1
        cmp     #2
        beq     ece_len2
        jmp     ece_unknown
ece_len1:
        lda     EDCMD
        cmp     #'W'
        beq     ece_w
        cmp     #'Q'
        beq     ece_q
        jmp     ece_unknown
ece_len2:
        lda     EDCMD
        cmp     #'W'
        bne     ece_qbang
        lda     EDCMD+1
        cmp     #'Q'
        beq     ece_wq
        jmp     ece_unknown
ece_qbang:
        cmp     #'Q'
        bne     ece_unknown
        lda     EDCMD+1
        cmp     #'!'
        beq     ece_qbang_go
        jmp     ece_unknown
ece_w:
        jsr     ED_WRITE
        jmp     ece_done
ece_wq:
        jsr     ED_WRITE
        bcc     ece_done                  ; write failed: stay
        lda     #1
        sta     ED_DONE
        jmp     ece_done
ece_q:
        lda     EDMOD
        bne     ece_unsaved
        lda     #1
        sta     ED_DONE
        jmp     ece_done
ece_qbang_go:
        lda     #1
        sta     ED_DONE
        jmp     ece_done
ece_unsaved:
        lda     #2
        sta     EDMSG
        jmp     ece_done
ece_unknown:
        lda     #3
        sta     EDMSG
ece_done:
        lda     #0
        sta     EDMODE
        stz     EDCLEN
        rts

; ED_CMD_KEY: key handling in command mode. ED_TMP = key.
ED_CMD_KEY:
        lda     ED_TMP
        cmp     #$03                      ; Ctrl-C: cancel
        beq     eck_cancel
        cmp     #$08                      ; BACKSPACE
        beq     eck_bs
        cmp     #$0D                      ; ENTER: execute
        beq     eck_exec
        cmp     #32
        bcc     eck_done
        cmp     #127
        bcs     eck_done
        lda     EDCLEN
        cmp     #31
        bcs     eck_done
        lda     ED_TMP                   ; reload key (A held EDCLEN)
        cmp     #'a'
        bcc     eck_store
        cmp     #'z'+1
        bcs     eck_store
        and     #$DF                     ; to upper case
eck_store:
        ldx     EDCLEN
        sta     EDCMD,X
        inc     EDCLEN
        rts
eck_cancel:
        lda     #0
        sta     EDMODE
        stz     EDCLEN
        rts
eck_bs:
        lda     EDCLEN
        beq     eck_done
        dec     EDCLEN
        lda     #0
        ldx     EDCLEN
        sta     EDCMD,X
        rts
eck_exec:
        jsr     ED_CMD_EXEC
eck_done:
        rts

; ED_INS_KEY: key handling in insert mode. ED_TMP = key.
ED_INS_KEY:
        lda     ED_TMP
        cmp     #$03                      ; Ctrl-C: back to normal
        beq     eik_normal
        cmp     #$08                      ; BACKSPACE
        beq     eik_bs
        cmp     #$0D                      ; ENTER: newline
        beq     eik_enter
        cmp     #$1A                      ; DELETE
        beq     eik_del
        cmp     #$09                      ; TAB
        beq     eik_tab
        cmp     #32
        bcc     eik_done
        cmp     #127
        bcs     eik_done
        lda     ED_TMP
        jsr     ED_INSERT_BYTE
        jmp     eik_sync
eik_normal:
        lda     #0
        sta     EDMODE
        jsr     ED_SYNC
        rts
eik_bs:
        jsr     ED_DELETE_BEFORE
        jmp     eik_sync
eik_enter:
        jsr     ED_INSERT_TERM
        jmp     eik_sync
eik_del:
        jsr     ED_DELETE_AT
        jmp     eik_sync
eik_tab:
        lda     #$09
        jsr     ED_INSERT_BYTE
eik_sync:
        jsr     ED_SYNC
eik_done:
        rts

; ED_NORM_KEY: key handling in normal mode. ED_TMP = key.
ED_NORM_KEY:
        ; pending 'd': a second 'd' deletes the line
        lda     EDPEND
        beq     enk_main
        lda     ED_TMP
        cmp     #'d'
        bne     enk_clearpend
        stz     EDPEND
        jsr     ED_DELETE_LINE
        rts
enk_clearpend:
        stz     EDPEND
enk_main:
        lda     ED_TMP
        cmp     #$17                      ; UP
        beq     enk_t_up
        cmp     #$13                      ; DOWN
        beq     enk_t_dn
        cmp     #'j'
        beq     enk_t_dn
        cmp     #'J'
        beq     enk_t_dn
        cmp     #'k'
        beq     enk_t_up
        cmp     #'K'
        beq     enk_t_up
        cmp     #$12                      ; PGUP
        beq     enk_t_pup
        cmp     #$06                      ; PGDN
        beq     enk_t_pdn
        cmp     #$14                      ; HOME
        beq     enk_t_home
        cmp     #$07                      ; END
        beq     enk_t_end
        cmp     #'0'
        beq     enk_t_home
        cmp     #'$'
        beq     enk_t_end
        cmp     #'G'
        beq     enk_t_last
        cmp     #'g'
        beq     enk_t_first
        cmp     #'h'
        beq     enk_t_left
        cmp     #$01                      ; LEFT
        beq     enk_t_left
        cmp     #'l'
        beq     enk_t_right
        cmp     #$04                      ; RIGHT
        beq     enk_t_right
        cmp     #'i'
        beq     enk_t_insert
        cmp     #'a'
        beq     enk_t_append
        cmp     #'A'
        beq     enk_t_append_end
        cmp     #'I'
        beq     enk_t_insert_home
        cmp     #'o'
        beq     enk_t_open_below
        cmp     #'O'
        beq     enk_t_open_above
        cmp     #'x'
        beq     enk_t_x
        cmp     #'d'
        beq     enk_t_dpend
        cmp     #'D'
        beq     enk_t_D
        cmp     #':'
        beq     enk_t_colon
        rts
enk_t_up: jmp     enk_up
enk_t_dn: jmp     enk_dn
enk_t_pup: jmp     enk_pup
enk_t_pdn: jmp     enk_pdn
enk_t_home: jmp     enk_home
enk_t_end: jmp     enk_end
enk_t_last: jmp     enk_last
enk_t_first: jmp     enk_first
enk_t_left: jmp     enk_left
enk_t_right: jmp     enk_right
enk_t_insert: jmp     enk_insert
enk_t_append: jmp     enk_append
enk_t_append_end: jmp     enk_append_end
enk_t_insert_home: jmp     enk_insert_home
enk_t_open_below: jmp     enk_open_below
enk_t_open_above: jmp     enk_open_above
enk_t_x: jmp     enk_x
enk_t_dpend: jmp     enk_dpend
enk_t_D: jmp     enk_D
enk_t_colon: jmp     enk_colon
enk_up:
        lda     EDCOL
        sta     EDGOAL
        lda     EDCOL+1
        sta     EDGOAL+1
        jsr     ED_MOVE_UP
        rts
enk_dn:
        lda     EDCOL
        sta     EDGOAL
        lda     EDCOL+1
        sta     EDGOAL+1
        jsr     ED_MOVE_DOWN
        rts
enk_pup:
        lda     EDCOL
        sta     EDGOAL
        lda     EDCOL+1
        sta     EDGOAL+1
        lda     #$FF
        jsr     ED_PAGE
        rts
enk_pdn:
        lda     EDCOL
        sta     EDGOAL
        lda     EDCOL+1
        sta     EDGOAL+1
        lda     #1
        jsr     ED_PAGE
        rts
enk_home:
        lda     #0
        sta     EDGOAL
        sta     EDGOAL+1
        jsr     ED_HOME
        rts
enk_end:
        jsr     ED_END_LINE
        lda     EDCOL
        sta     EDGOAL
        lda     EDCOL+1
        sta     EDGOAL+1
        rts
enk_last:
        jsr     ED_GOTO_LAST
        lda     #0
        sta     EDGOAL
        sta     EDGOAL+1
        rts
enk_first:
        jsr     ED_GOTO_FIRST
        lda     #0
        sta     EDGOAL
        sta     EDGOAL+1
        rts
enk_left:
        jsr     ED_MOVE_LEFT
        lda     EDCOL
        sta     EDGOAL
        lda     EDCOL+1
        sta     EDGOAL+1
        rts
enk_right:
        jsr     ED_MOVE_RIGHT
        lda     EDCOL
        sta     EDGOAL
        lda     EDCOL+1
        sta     EDGOAL+1
        rts
enk_insert:
        lda     #1
        sta     EDMODE
        rts
enk_append:
        jsr     ED_MOVE_RIGHT
        lda     #1
        sta     EDMODE
        rts
enk_append_end:
        jsr     ED_END_LINE
        lda     #1
        sta     EDMODE
        rts
enk_insert_home:
        jsr     ED_HOME
        lda     #1
        sta     EDMODE
        rts
enk_open_below:
        jsr     ED_END_LINE
        jsr     ED_INSERT_TERM
        jsr     ED_SYNC
        lda     #1
        sta     EDMODE
        rts
enk_open_above:
        jsr     ED_HOME
        lda     EDCUR
        sta     EDDST
        lda     EDCUR+1
        sta     EDDST+1
        jsr     ED_INSERT_TERM
        lda     EDDST
        sta     EDCUR
        lda     EDDST+1
        sta     EDCUR+1
        jsr     ED_SYNC
        lda     #1
        sta     EDMODE
        rts
enk_x:
        jsr     ED_DELETE_AT
        jsr     ED_SYNC
        rts
enk_dpend:
        lda     #1
        sta     EDPEND
        rts
enk_D:
        jsr     ED_DELETE_TO_EOL
        rts
enk_colon:
        lda     #2
        sta     EDMODE
        stz     EDCLEN
        rts

; Editor strings (production image; NUL-terminated).
ED_LN:
        .text " LN "
        .byte 0
ED_COL:
        .text " COL "
        .byte 0
ED_MODE_NORM:
        .text "NORMAL"
        .byte 0
ED_MODE_INS:
        .text "INSERT"
        .byte 0
ED_MSG_SAVED:
        .text "SAVED"
        .byte 0
ED_MSG_UNSAVED:
        .text "Unsaved changes: :wq to save, :q! to discard"
        .byte 0
ED_MSG_BIG:
        .text "Unknown command"
        .byte 0
ED_MSG_OPEN:
        .text "Cannot open"
        .byte 0
ED_MSG_WRITE:
        .text "Write error"
        .byte 0
ED_MSG_FULL:
        .text "Buffer full"
        .byte 0
