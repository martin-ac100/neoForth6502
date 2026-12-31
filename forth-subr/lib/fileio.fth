\ fileio.fth -- BEST-EFFORT file SAVE / LOAD / INCLUDE built only from the
\ FOPEN / FCLOSE / FREAD / FWRITE primitives (INTERFACE.md):
\
\   FOPEN  ( addr channel mode -- )   addr -> [len][name] buffer (NAMBUF)
\                                     mode: 0 read / 1 write / 2 rw /
\                                     3 create-truncate-rw   (kernel 3,4)
\   FCLOSE ( channel -- )             (kernel 3,5)
\   FREAD  ( channel addr count -- actual )   (kernel 3,8)
\   FWRITE ( channel addr count -- actual )   (kernel 3,9)
\
\ Correctness priority goes to core/io/sched; this file is documented
\ best-effort and its assumptions are listed at the bottom.  Storage is
\ rooted at the emulator's `path:` directory, so names resolve there.
\
\ Fixed addresses used (INTERFACE.md memory map):
\   $0060  NAMBUF   ([len][chars], filled by WORD)
\   $0500  TIB      ([len][chars])
\   $0600  file-I/O scratch (save/load header buffer)
\   $0700  INCLUDE file buffer
\   $0330/$0332/$0334/$0336/$0338/$033A  stashes in the $0300 variable region
\ Channel 1 is used for file ops (the old system's FCHAN = $01).

\ ---------------------------------------------------------------------------
\ SAVE ( -- )  parse a filename (WORD), then store:
\   [DP:2][LAST:2] header at $0600, followed by the image bytes $0800..DP.
\ Contract wording: "header [DP][LAST] + dictionary bytes from $0800".
\ ---------------------------------------------------------------------------
: SAVE
  WORD                 \ filename -> NAMBUF ($60)
  $60 1 3 FOPEN DROP   \ channel 1, mode 3 (create / truncate)
  $10 @ $0600 !        \ header+0: DP
  $12 @ $0602 !        \ header+2: LAST
  1 $0600 4 FWRITE DROP     \ the 4-byte header
  1 $0800 $10 @ $0800 - FWRITE DROP   \ image bytes $0800..DP
  1 FCLOSE DROP ;

\ ---------------------------------------------------------------------------
\ LOAD ( -- )  parse a filename, open read-only, read the 4-byte header,
\ restore DP/LAST from it, then read the payload into $0800.
\
\ DANGER (documented, best-effort): the payload covers $0800..DP, i.e. the
\ running code AND the data stacks / TCBs below DP.  If the file was saved
\ from the same build the code bytes are identical, but the stack contents
\ are the ones from SAVE time, so any live return addresses / stack frames
\ are overwritten.  LOAD is therefore only safe from a context that can
\ survive it (e.g. invoked before tasks exist, or with the runtime expecting
\ a full re-boot of stack state).  Error reporting is absent: FOPEN/FREAD
\ expose no error flag in the primitive set.
\ ---------------------------------------------------------------------------
: LOAD
  WORD
  $60 1 0 FOPEN DROP   \ mode 0 (read)
  1 $0600 4 FREAD DROP      \ 4-byte header -> $0600
  $0600 @ $10 !        \ DP := saved DP
  $0602 @ $12 !        \ LAST := saved LAST
  1 $0800 $10 @ $0800 - FREAD DROP   \ payload -> $0800
  1 FCLOSE DROP ;

\ ---------------------------------------------------------------------------
\ INCLUDE ( -- )  parse a filename, read the WHOLE file into $0700 (total
\ length in $0338), close it, then interpret the text line-by-line, split on
\ CR / LF (CRLF counted once).  Each line is copied into TIB ($0500) as
\ [len][chars] with TIBLEN ($0E) / INOFF ($0F) set, and handed to
\ EXEC_LINE, which drives WORD/FIND/NUMBER and compiles vs executes
\ per STATE (preserving NUMPEND across lines for multi-line
\ definitions).
\
\ Lines longer than 250 characters are truncated (TIB is 256 bytes); a NUL
\ byte inside the file acts as a line separator.  Each line is handed to
\ EXEC_LINE (not a manual WORD/FIND loop): EXEC_LINE handles compile vs
\ execute, pending literals and multi-line definitions, and resets INOFF
\ itself.  A manual loop that EXECUTEs found words would run body words
\ (DUP, *, ...) instead of compiling them during a definition.
\ ---------------------------------------------------------------------------
: INCLUDE
  WORD
  $0342 C@ 0= IF           \ re-entrance guard (INCFLAG): a nested
  1 $0342 C!               \ INCLUDE would clobber $0700/$0336/$0338
  $60 1 0 FOPEN DROP
  \ ---- read the whole file into $0700, total length -> $0338 ----
  0 $0338 !
  $0700                        \ src pointer
  BEGIN
    1 OVER 256 FREAD           \ ( src actual ) keep src: FREAD
                               \ consumes channel/addr/count
    DUP 0=
    IF
      DROP 0 1                 \ EOF: leave one junk cell
    ELSE
      $0334 !                  \ stash actual; ( src ) -- `!`
                                \ consumes its operands, so `actual`
                                \ must be stashed before updating
                                \ total, else `SWAP +` would swap
                                \ src with the cell below it.
      $0334 @ $0338 @ + $0338 !   \ total := total + actual
      $0334 @ +                \ src := src + actual
      0                        \ keep reading (UNTIL consumes it)
    THEN
  UNTIL
  DROP          \ junk cell left by the EOF branch
  DROP          \ src pointer
  1 FCLOSE DROP  \ discard the error word
  \ ---- interpret line by line ----
  $0700                        \ src
  BEGIN
    DUP $0338 @ $0700 + U<     \ ( src flag ) flag = src < end
    IF
      \ ---- copy one line into TIB ($0500), length -> $0336 ----
      \ ch is stashed in $033A so src stays on TOS: with only
      \ DUP/DROP/SWAP/OVER/NIP, src (third from top) is otherwise
      \ unreachable in the terminator predicate, which previously
      \ compared the accumulator instead and stored the accumulator
      \ instead of ch, corrupting every line after its first char.
      0 $0336 !
      BEGIN
        DUP C@                 \ ( src ch )
        $033A !                \ stash ch; ( src )
        DUP $0338 @ $0700 + U< 0=   \ ( src endflag ) -1 if src >= end
        $033A @ 13 = +         \ + CR?
        $033A @ 10 = +         \ + LF?
        $033A @ 0 = +          \ + NUL?
        $0336 @ 250 U< 0= +       \ + line-length cap? (no DUP: the
                                \ accumulator must stay single, so
                                \ the IF DROP removes it)
        DUP 0=                 \ continue iff no terminator condition
        IF
          \ continue: drop the accumulator, store ch at
          \ $0501+len, len++, src++
          DROP
          $033A @ $0501 $0336 @ + C!   \ ( ch addr ) C! order
          $0336 @ 1 + $0336 !
          C+
          0
        ELSE
          \ line complete: drop the accumulator, so UNTIL
          \ exits with ( src ) pointing at the terminator
          \ (or the cap char)
          DROP
          1
        THEN
      UNTIL
      DUP C@ 13 = IF C+ THEN   \ skip CR ...
      DUP C@ 10 = IF C+ THEN   \ ... then an optional LF (CRLF pair)
      DUP C@ 0 = IF C+ THEN    \ ... or a NUL separator
      \ ---- hand the line to EXEC_LINE (resets INOFF, honours
      \      STATE/NUMPEND across lines for multi-line definitions) ----
      $0336 @ $0500 C!         \ TIB[0] := len
      $0336 @ $0E C!           \ TIBLEN := len
      EXEC_LINE
      0                        \ next line
    ELSE
      1                        \ done
    THEN
  UNTIL
  DROP                       \ src pointer
  0 $0342 C!
  THEN ;

\ ---------------------------------------------------------------------------
\ Assumptions / limitations (best-effort file):
\  1. WORD leaves NAMBUF as [len][upper-case chars] at $60 (old system
\     contract) and parses from the input stream / TIB.
\  2. FOPEN/FREAD/FWRITE/FCLOSE swallow kernel errors; no error flag is
\     exposed, so failures are silent.
\  3. EXEC_LINE behaves as documented in INTERFACE.md (it drives
\     WORD/FIND/NUMBER and compiles vs executes per STATE).
\  4. SAVE/LOAD image format: [DP:2][LAST:2] + bytes $0800..DP.  LOAD
\     overwrites live stack memory (see DANGER above).
\  5. INCLUDE cannot nest: the body is guarded by INCFLAG ($0342) and
\     a nested call returns immediately without touching the $0700 /
\     $0336 / $0338 stashes.  EDIT also refuses while INCFLAG is set.
\ ---------------------------------------------------------------------------