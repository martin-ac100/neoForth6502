\ io.fth -- character/device output, number formatting, dictionary-pointer
\ services and dictionary listing for the subroutine-threaded Forth.
\
\ Compiled after core.fth (may call 0=/NEG?/C+ from it).  Only
\ INTERFACE.md primitives are used.  `$xx` literals are cross-compiler hex
\ constants (zero-page addresses from the INTERFACE memory map).

\ ---------------------------------------------------------------------------
\ Number output
\ ---------------------------------------------------------------------------

\ .POS ( u -- )  print an unsigned 16-bit decimal, recursively.
\ No Forth return stack exists (subroutine threading), so the classic
\ digit-pad approach is replaced by recursion: each JSR frame costs 2 bytes
\ of the task's 32-byte RS segment; 5 digits fit comfortably.
: .POS
  10 /MOD              \ ( rem quot )  rem = u % 10, quot = u / 10
  DUP 0=            \ test the quotient (TOS)
  IF
    DROP               \ quotient == 0: this was the last digit
    48 + EMIT          \ '0' + rem
  ELSE
    .POS               \ recurse on the quotient (TOS)
    48 + EMIT          \ then this digit
  THEN ;

\ . ( n -- )  print a signed 16-bit decimal.
: .
  DUP NEG?             \ keep n for .POS; negative? (-32767..32767)
  IF
    45 EMIT            \ '-'
    NEGATE
    .POS
  ELSE
    .POS
  THEN ;

\ ---------------------------------------------------------------------------
\ Character output
\ ---------------------------------------------------------------------------

\ TYPE ( addr count -- )  print `count` characters starting at `addr`.
\ count must be >= 1 (the zero case is split off by the IF so the loop
\ never emits a spurious character or underflows).
: TYPE
  DUP 0=
  IF
    DROP DROP          \ nothing to print: consume addr and count
  ELSE
    BEGIN
      OVER C@ EMIT     \ emit the character at addr
      SWAP C+ SWAP     \ addr := addr + 1
      1 -              \ count := count - 1
      DUP 0=
    UNTIL
    DROP DROP          \ consume final addr+1 and count (0)
  THEN ;

\ SPACE ( -- )  emit one space.
: SPACE 32 EMIT ;

\ CR ( -- )  emit a newline.
: CR 13 EMIT ;

\ ---------------------------------------------------------------------------
\ Runtime number base (REPL only -- the cross-compiler's HEX/DEC tokens are
\ a separate compile-time parse-base switch; a colon body can therefore NOT
\ call these words, the token would be eaten as a directive).
\ BASE is the one-byte zero-page variable at $0C.
\ ---------------------------------------------------------------------------

: HEX 16 $0C C! ;
: DEC 10 $0C C! ;

\ ---------------------------------------------------------------------------
\ Dictionary pointer services (zero page: DPL/DPH = $10/$11,
\ LASTL/LASTH = $12/$13).  Reading the 16-bit cell at $10 yields DP.
\ ---------------------------------------------------------------------------

\ HERE ( -- addr )  current dictionary pointer.
: HERE $10 @ ;

\ LAST ( -- addr )  most recent dictionary header.
: LAST $12 @ ;

\ ALLOT ( n -- )  allocate n bytes: DP := DP + n.  (HERE before ALLOT is
\ the classic way to obtain the allocated block's address.)
: ALLOT $10 @ + $10 ! ;

\ ---------------------------------------------------------------------------
\ Dictionary listing
\ ---------------------------------------------------------------------------
\ WORDS ( -- )  print every dictionary word name, newest first.
\
\ Walks the header chain from LAST.  Header layout: [link:2][len:1][name]
\ [cfa:2]; the name length is the len byte masked to 6 bits (the $40
\ immediate and $80 colon bits are stripped with `64 /MOD DROP`,
\ keeping the remainder).
\
\ Termination: the walk stops when the next link is 0 (static dictionary
\ head) or when it is NOT strictly below the current header.  That second
\ rule is a guard against a non-descending chain (which would print
\ garbage); the real chain descends strictly -- the first GENERATED
\ header links to DICT_END, the last static header (H_TASK_EXIT), whose
\ link is 0.  The walk also must leave the data stack exactly as it
\ found it: the loop flag is a single value, since UNTIL consumes only
\ one -- an extra push per iteration drifts DSP down through the TCB
\ and zeroes the static headers below it (T18 pins this).
\
\ Stash cells $0332 (cur) / $0334 (next) live in the $0300 absolute
\ variable region (INTERFACE.md: "TESTFAIL, stashes").  They are only
\ valid while WORDS runs -- do not call WORDS from inside itself.
: WORDS
  LAST $0332 !                \ cur := LAST
  BEGIN
    $0332 @                   \ ( cur )
    DUP 0=
    IF
      DROP 1                  \ empty chain: drop cur, exit flag
    ELSE
      DUP DUP 2 + C@          \ keep cur below: ( cur cur lenbyte )
      64 /MOD DROP            \ name length = len mod 64 (strips $40/$80)
      SWAP 3 + SWAP            \ ( cur name_addr count )
      TYPE SPACE              \ ( cur )
      DUP @                   \ ( cur next )  next = *link
      DUP $0334 !             \ stash next
      SWAP U<                 \ continue while next < cur (unsigned)
      IF
        $0334 @ $0332 !       \ cur := next
        0                     \ loop flag: UNTIL consumes it, stack empty
      ELSE
        1                     \ exit flag
      THEN
    THEN
  UNTIL ;

\ ---------------------------------------------------------------------------
\ KEY? helpers
\ ---------------------------------------------------------------------------

\ EMPTY? ( -- flag )  true when no character is pending (KEY? inverted).
: EMPTY? KEY? 0= ;