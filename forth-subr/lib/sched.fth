\ sched.fth -- cooperative multitasking helpers (TCB list management).
\
\ Compiled after io.fth (uses HERE/ALLOT).  The TCB layout, the
\ priority-sorted FIRST_TASK list and the W_MS/W_TCB_INIT contracts are in
\ INTERFACE.md.  Stash cells $0330 (np) / $0332 (prev) / $0334 (cur) live in
\ the $0300 absolute-variable region; they are only valid while these words
\ run (do not nest ADD_TASK into itself).

\ PAUSE ( -- )  yield: wake immediately (wake_at = NOW + 0), hand the CPU
\ to the scheduler.  INTERFACE.md writes this lowercase (`: pause 0 ms ;`);
\ headers are upper-case, so the word is PAUSE.
: PAUSE 0 MS ;

\ CREATE_TASK ( xt -- task_addr )  allocate a 108-byte TCB at DP and prime
\ it.  HERE gives the block address, ALLOT(108) advances DP, then TCB_INIT
\ zeroes the fields, sets priority 10 and primes the return/data stacks.
\
\ ASSUMPTION (flagged in CROSSFORTH.md): TCB_INIT leaves task_addr on TOS
\ after consuming ( task_addr xt -- ).  The stack-effect column in
\ INTERFACE.md shows no output cell, but CREATE_TASK/SPAWN would be useless
\ without the task address, and the older system's CREATE_TASK returned it.
: CREATE_TASK
  HERE 108 ALLOT
  SWAP
  TCB_INIT ;

\ ADD_TASK ( task_addr -- )  insert a primed TCB into the FIRST_TASK list,
\ sorted by priority (lower number = higher priority; U< is unsigned, so
\ priorities must stay in 0..32767).
\
\ Walk: while cur != 0 and np >= prio(cur): prev := cur, cur := *next_task
\ (*next_task is the cell at TCB+4).  Then splice: head or prev.next :=
\ task, and task.next := cur (0 at list end).
\
\ Stack discipline: the loop body must leave exactly ( task flag ) on
\ entry to UNTIL (UNTIL pops only the flag).  Every branch therefore
\ DROPs the `cur` it pushed before pushing its flag -- the previous
\ version pushed `cur` each pass and dropped only one cell after
\ UNTIL, so the splice's OVER copied a junk cell instead of `task`
\ and wrote task->next through a wrong address (head self-link when
\ inserting at the head, a zero-page clobber at the tail).
: ADD_TASK
  DUP 6 + @ $0330 !        \ np := priority field (TCB+6, 16-bit)
  0 $0332 !                \ prev := 0
  $14 @ $0334 !            \ cur := FIRST_TASK
  BEGIN
    $0334 @                \ ( task cur )
    DUP 0=
    IF
      DROP 1               \ cur == 0: list end; exit flag
    ELSE
      $0334 @ 6 + @        \ ( task curp )  priority of cur
      $0330 @              \ ( task curp np )
      SWAP U<              \ ( task flag )  flag = np < curp
      IF
        DROP 1             \ insert before cur; exit flag
      ELSE
        DROP               \ ( task )  drop cur
        $0334 @ $0332 !    \ prev := cur
        $0334 @ 4 + @ $0334 !   \ cur := *next_task
        0                  \ keep walking
      THEN
    THEN
  UNTIL                    \ ( task )  exactly one cell
  $0334 @ OVER 4 + !       \ task.next := cur   ( x=cur, addr=task+4 )
  $0332 @ 0=
  IF
    $14 !                  \ prev == 0: FIRST_TASK := task
  ELSE
    $0332 @ 4 + !          \ prev.next := task
  THEN ;

\ SPAWN ( xt -- task_addr )  create a task from an xt and insert it into
\ the scheduler list; returns the task address.  Priority is the
\ TCB_INIT default 10 -- higher than the REPL task (100), so a spawned
\ task runs first and the REPL resumes when it yields (PAUSE/MS) or
\ sleeps.  Finite tasks must end with TASK_EXIT (a plain `;` would
\ re-enter the body via TASK_ENTRY); periodic tasks loop with PAUSE.
: SPAWN
  CREATE_TASK
  DUP
  ADD_TASK ;

\ PRIO! ( prio task_addr -- )  store the 16-bit priority at TCB+6
\ (lower number = higher priority).  ANS store order; a plain offset
\ store, so a colon word on `!` -- no assembly needed.
: PRIO! 6 + ! ;

\ SPAWN-PRIO ( xt prio -- task_addr )  like SPAWN, but store `prio`
\ into the TCB (PRIO!, ANS store order) before ADD_TASK, so the
\ priority-sorted insert sees the intended value.  The prio is parked
\ in stash $0330 (only while this word runs) until PRIO! consumes it.
: SPAWN-PRIO
  $0330 !                  \ park prio; ( xt )
  CREATE_TASK              \ ( task )
  DUP $0330 @ SWAP PRIO!   \ ( task )  task+6 := prio
  DUP
  ADD_TASK ;