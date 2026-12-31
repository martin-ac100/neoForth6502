\ repl.fth -- REPL as a colon-word task, plus the keyboard producer.
\
\ Compiled after sched.fth (uses PAUSE).  The REPL is not assembly:
\ boot primes MAIN_TCB with the xt of G_REPL and points the TCB+2
\ *semaphore field at D_UNREAD (the low byte of UNREAD).  W_MS
\ dispatches a task whose *semaphore is non-NULL only when *sem != 0,
\ so a REPL PAUSE makes it inactive until UNREAD > 0 -- i.e. until
\ the producer has buffered at least one unread character.  No
\ polling of KEY? in the REPL itself, and no blocking ReadCharacter.
\
\ Producer: KBD (boot allocates it as a prio-1 task) polls KEY? and,
\ when a key is available, fetches it with KEY (safe: no W_MS can run
\ between the poll and the fetch, so the queued key is still there),
\ normalises LF (10) -> CR (13) and ^H (8) -> DEL ($7F), appends it
\ to the input ring and bumps UNREAD.  When no key is pending (or the
\ ring is full) it sleeps 1 MS so the scheduler can wait instead of
\ spinning.
\
\ Input ring: INBUF at $0680, 128 bytes, IN_HEAD ($36) = write
\ offset, IN_TAIL ($37) = read offset (both byte offsets, modulo
\ 128).  $0680-$06FF is file-I/O scratch that SAVE/LOAD only use at
\ $0600 and INCLUDE only at $0700, so the ring shares the page
\ safely.  UNREAD is a VARIABLE (2-byte cell, low byte = count);
\ the semaphore check reads only the low byte, hence the 128 cap.
\ $0330/$0332 stashes are only used inside IN-PUT (producer side,
\ never nested in ADD_TASK/WORDS/EXEC_LINE).

VARIABLE UNREAD

\ IN-WRAP ( n -- n mod 128 )  ring offset arithmetic (no AND word).
: IN-WRAP 128 /MOD DROP ;

\ IN-PUT ( c -- )  append one character to the ring, UNREAD++.
\ Caller (KBD) guarantees the ring is not full.
: IN-PUT
  $0330 C!                \ stash char
  $0680 $36 C@ + $0332 !  \ stash INBUF+head
  $0330 C@ $0332 @ C!     \ ring[head] := char
  $36 C@ 1 + IN-WRAP $36 C!   \ head++
  UNREAD C@ 1 + UNREAD C!     \ UNREAD++ (low byte is the semaphore)
  ;

\ IN-GET ( -- c )  consume one buffered character, UNREAD--.
\ Only called by REPL after its PAUSE gate passed (*UNREAD != 0),
\ so the ring is never empty here.
: IN-GET
  $0680 $37 C@ + C@       \ c
  $37 C@ 1 + IN-WRAP $37 C!   \ tail++
  UNREAD C@ 1 - UNREAD C!     \ UNREAD--
  ;                       \ ( c )

\ KBD-NORM ( c -- c' )  LF -> CR, ^H -> DEL (REPL checks one code each).
: KBD-NORM
  DUP 10 = IF DROP 13 ELSE DUP 8 = IF DROP $7F THEN THEN ;

\ KBD ( -- )  keyboard producer task.  Loops forever; a plain `;`
\ would re-enter via TASK_ENTRY, so BEGIN..0 UNTIL is used instead.
: KBD
  BEGIN
    KEY? IF
      UNREAD C@ 128 = IF 1 MS ELSE KEY KBD-NORM IN-PUT THEN
    ELSE
      1 MS
    THEN
  0 UNTIL ;

\ REPL-BS ( -- )  erase the last TIB character (DEL key).
: REPL-BS
  $0E C@ 0=
  IF ELSE $0E C@ 1 - $0E C! 8 EMIT 32 EMIT 8 EMIT THEN ;

\ REPL-CHAR ( c -- )  echo and append to TIB ($0501+TIBLEN), cap 255.
: REPL-CHAR
  DUP EMIT
  $0E C@ 255 =
  IF DROP
  ELSE $0501 $0E C@ + C! $0E C@ 1 + $0E C! THEN ;

\ REPL ( -- )  the REPL task (boot primes MAIN_TCB with this xt).
\ Prompt, then one PAUSE-gated character at a time: PAUSE switches
\ context and, via the UNREAD semaphore, keeps the REPL inactive
\ until KBD has buffered input.  CR runs the line through
\ EXEC_LINE; STATE is deliberately not reset (multi-line `: ... ;`).
: REPL
  BEGIN
    62 EMIT 32 EMIT            \ prompt "> "
    0 $0E C!                   \ TIBLEN := 0
    BEGIN
      PAUSE
      IN-GET                   \ ( c ) -- exactly one unread char
      DUP 13 =
      IF DROP 13 EMIT EXEC_LINE 1
      ELSE DUP $7F = IF DROP REPL-BS 0 ELSE REPL-CHAR 0 THEN
      THEN
    UNTIL
  0 UNTIL ;
