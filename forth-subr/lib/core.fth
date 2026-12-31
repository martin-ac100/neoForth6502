\ core.fth -- fundamental building blocks for the subroutine-threaded Forth.
\
\ Compiled by crossforth.py into the generated dictionary, first in the
\ library chain (core -> io -> sched -> fileio; later files may call earlier
\ ones, never the reverse).  Only INTERFACE.md primitives are used.
\
\ Bodies are plain 6502 code ending in RTS, called with JSR (subroutine
\ threading: no NEXT, no instruction pointer, no Forth return stack).
\
\ Label note: crossforth.py sanitises names to [A-Z0-9_], so `1+` and `1-`
\ would both become G_1_ (collision).  Collision-prone short names are
\ therefore NOT defined; sources use `1 +` / `1 -` inline instead.

\ NEG? ( x -- flag )  true when x is negative (valid for -32767..32767).
\ Trick: -x interpreted as unsigned is smaller than x exactly when x < 0.
: NEG? DUP NEGATE SWAP U< ;

\ C+ ( addr -- addr+1 )  advance a pointer by one byte.
: C+ 1 + ;