# Memory map (forth-subr)

## Zero page

| Addr | Name | Purpose |
|---|---|---|
| $00/$01 | TOSL/TOSH | data-stack top cache |
| $02/$03 | DSPL/DSPH | data-stack pointer (top stored element) |
| $04/$05 | SVL/SVH | scratch value (PUSH/POP exchange) |
| $06/$07 | SCR1/SCR2 | scratch pair 1 |
| $08/$09 | SCR3/SCR4 | scratch pair 2 |
| $0A/$0B | PTRL/PTRH | generic pointer / JMP vector |
| $0C | BASE | number base (10 or 16) |
| $0D | STATE | 0 interpret, 1 compile |
| $0E | TIBLEN | input line length |
| $0F | INOFF | parse offset into TIB chars |
| $10/$11 | DPL/DPH | dictionary pointer (HERE) |
| $12/$13 | LASTL/LASTH | most recent header |
| $14/$15 | FIRST_TASK | head of priority-sorted TCB list |
| $16/$17 | CUR_TASK | currently executing TCB |
| $18/$19 | TMP_TASK | scheduler scan pointer |
| $1A/$1B | NOW | current time, ms (100 Hz timer x 10) |
| $1C/$1D | FWAKE | earliest upcoming wake time (scan seeds $FFFF; only time-not-ready/skip paths fold into it) |
| $1E | NUMOK | `W_NUMBER`: 1 if NAMBUF parsed as a number, else 0 |
| $36 | IN_HEAD | input-ring write offset (mod 128) |
| $37 | IN_TAIL | input-ring read offset (mod 128) |
| $1F | COMPFLG | 1 while a colon definition is open |
| $20/$21 | HPTRL/HPTRH | FIND walk pointer |
| $22/$23 | FCDL/FCDH | FIND result CFA |
| $24 | FCTY | FIND length byte |
| $25 | FNDOK | 1 if found |
| $26/$27 | FIXL/FIXH | fixup-stack pointer (into $0200) |
| $28/$29 | TASK_XT | zero-page vector for TASK_ENTRY `jmp (TASK_XT)` |
| $2A/$2B | BRNCHL/BRNCHH | branch target temp |
| $2C/$2D | TMP1/TMP2 | scratch pair 3 |
| $2E/$2F | YLD_TASK | task that last yielded (pause-yield rule) |
| $30 | MS_SKIP | skip yielding task once on first scan pass |
| $31 | NUMPEND | pending number flag in compile state |
| $60-$9F | NAMBUF | word-parse buffer, [len][chars], 63-char cap |

## RAM regions

| Range | Purpose |
|---|---|
| $0100-$01FF | hardware stack (SP starts $FF; return addresses for JSR/RTS) |
| $0200-$021F | fixup stack of the runtime (interpret-mode) compiler, 16 entries x 2 bytes |
| $0220-$03FF | test stashes (TESTFAIL $0300, SEQ $0301, SEMG $0302) and word stashes ($0330/$0332/$0334 sched/io, $0336/$0338/$033A INCLUDE) |
| $0500-$05FF | TIB ([len] at $0E, chars at $0501..) |
| $0600-$07FF | file-I/O scratch; $0680-$06FF input ring (128 bytes, `lib/repl.fth` producer/consumer); $0700-$07FF INCLUDE file buffer |
| $0400-$04FF | FILES/EDIT state (`ui.asm`): FB `$0400-$0413`, ED `$0420-$043C`, `EDNAME $0440`, `EDCMD $0480`, `FBNAMEBUF $04C0`; zero-page `$50/$52/$54` for `EDSRC`/`EDDST`/`EDTXTPT` |
| $0800-$5113 | TESTBOOT image (code, static dictionary, generated dictionary); production image ends $40c6 |
| $5113/$40c6- | runtime dictionary grows up from DP (`GEN_END`) to `DICT_MAX` $8000; TCBs are allocated here by `ST_ALLOC_TASK`/`CREATE_TASK` |
| $A000 | FILES entry table (`FBENT`, stride 36, max 64) |
| $C000-$FBFF | `INCRED` editor/preview buffer (cap `$3C00`) |

## TCB (108 bytes = 54 cells, allocated at DP)

| Byte off | Field | Notes |
|---|---|---|
| +0 | wake_at | 16-bit ms timestamp; eligible if NOW >= wake_at (unsigned carry-set test) |
| +2 | *semaphore | 0 = always ready; else ready iff `*sem != 0` |
| +4 | *next_task | 0 = end of list |
| +6 | priority | lower = higher priority |
| +8 | DSP | saved data-stack pointer |
| +10 | RSP | saved return-address slot pointer (into RS_bottom) |
| +12..+54 | DS_bottom | 22 cells at even offsets; data stack grows down from +56 (prime cell at +56/+57) |
| +55 | loop depth | DO..LOOP frame depth byte |
| +56/+57 | prime cell | primed xt on first dispatch |
| +58..+73 | loop frames | up to 8 frames x 2 bytes: DSPL at DO entry |
| +74 | sentinel | $FF = not yet dispatched |
| +75 | saved frame count | byte count of the RS_bottom segment |
| +76..+107 | RS_bottom | saved hardware-stack segment (32 bytes); primed with TASK_ENTRY-1 (count 2) on first dispatch |

Data stacks live inside TCBs; there is no global data-stack region.
