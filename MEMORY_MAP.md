# Neo6502 memory map

Actual layout of the 64 KB 6502 address space used by `forth/forth.asm`
(FORTHBOOT.neo), verified against the current build's `forth.lbl` labels.
Addresses in hex. `[test]` = region touched only during the 54-test boot
self-test, which runs only in the CI build (`test.sh`, `-D TESTBOOT=1`) — the
production build (`run.sh`/`make_hw.sh`, `-D TESTBOOT=0`) skips it; interactive
mode never goes there either way.

```
╔════════════════════════════════════════════════════════════════════════════════╗
║Neo6502 — 6502 soft-core address space (64 KB cpuMemory)                        ║
╠════════════════════════════════════════════════════════════════════════════════╣
║$0000-$000F  ZP hot vars: TOS, DSP, SV, RSP, BASE, STATE, WL/IP, HPTR           ║
║$0010-$001F  ZP: DP0 stash, WBPT/WBCNT, T43/T51 stashes, COMPFLG         [test] ║
║$0020-$0021  ZP: SCRPT scratch pointer                                          ║
║$0022-$002C  ZP: scheduler (FIRST_TASK, CUR_TASK, TMP_TASK, NOW, FWAKE)         ║
║$0030-$003D  ZP: TIBPTR, INOFF, CNT, SGN, DIG, IDX, SCR1-6, FIX                 ║
║$003E        ZP: CURTEST                                                 [test] ║
║$0040-$004F  ZP: DBGBUF (U. output scratch)                                     ║
║$0050-$0055  ZP: EDSRC / EDDST / EDTXTPT (editor move pointers)                 ║
║$0060-$009F  ZP: NAMBUF (63-char upper-case name)                               ║
║$00A0-$00A5  ZP: INCPTL/H (INCLUDE walker), INCSVL/H + EDSVL/H (saved           ║
║              thread pointers for INCLUDE / EDIT)                               ║
║$00A6-$00A9  ZP: INCDPL/H + INCLPL/H — INCLUDE DP/LAST rollback at EOF          ║
║$00AA-$00AF  ZP: fixture-writer + T47 DP scratch (test-only)            [test]  ║
║$00B0-$00FF  ZP: T49 DSP-baseline stash ($B0/$B1), rest free  [test]            ║
╠════════════════════════════════════════════════════════════════════════════════╣
║$0100-$01FF  6502 hardware stack (SP starts $FF, grows DOWN)                    ║
║$0200-$02FF  Forth return stack (RETBASE, grows UP, 256 B)                      ║
║$0300-$030C  sys vars: LAST, DP, FIND/NUMBER results, TIBLO/HI, ERRFLG          ║
║$030D-$0311  TESTFAIL + T33 test stashes                                 [test] ║
║$0312-$0314  INCFLAG (INCLUDE nest guard), INENDL/H (buffer region end)         ║
║$0315-$03FF  free                                                               ║
║$0400-$04FF  NAMBUFB + EDLINEBUF (editor line scratch)                          ║
║$0500-$05FF  TIBBASE (terminal input buffer)                                    ║
║$0600-$06FF  HDRBUF, FMODE/FERR, EDLCNT/EDLINENO/EDLEN/EDFOUND/EDCNT            ║
║$0700-$07FF  FILES browser state (FBCOUNT/FBSEL/... FBNAMEBUF $0780)           ║
╠═══════════════════ FORTH IMAGE  ($0800-$2F9C)  —  10,141 B ═══════════════════╣
║$0800        entry — FORTHBOOT.neo image starts                                 ║
║              code: interpreter, primitives, editor, scheduler,                 ║
║              kernel-API wrappers (CI build adds the self-test)                 ║
║$2BC3        RDLDEF                                                             ║
║$2BDE        SPAWNDEF                                                           ║
║$2BF3-$2C85  LOGO_DATA (147 B logo bytecode table)                              ║
║$2C86-$2D0D  MAIN_TCB (108 B boot-task control block)                           ║
║$2D0E-$2F92  static dictionary → LAST_WORD (H_FILES $2F93)                      ║
║$2F9D        DICT_END = image end                                               ║
╠════════════════════════════════════════════════════════════════════════════════╣
║$2F9D-$7FFF  FREE dictionary growth room — 20,579 B  <-- banner N               ║
║              (LOAD refuses DP >= $8000)                                        ║
║$8000-...    EDTXTBASE: editor text store, [len][chars...] lines, UP            ║
║$A000-$A8FF  FBENT: FILES entry table (64 × 36 B)                             ║
║              (WBSDAT: WORDS_BUILD list, ~800 B, also here      [test]       ║
║               during the boot self-test — never concurrently)                   ║
║$A901-$BFEF  free RAM (~6 KB, between FBENT/WBSDAT and the data stack)         ║
║$BFF0        DATASTK top — data stack grows DOWN from here (toward              ║
║              the image; collision only after ~20K entries)                     ║
║$C000-$FBFF  INCRED: INCLUDE / FILES-preview buffer — whole text file      ║
║              read here (15,360 B, below the kernel; above the data stack)      ║
║$FC00-$FEFF  kernel / unused                                                    ║
╠════════════════════════════════════════════════════════════════════════════════╣
║$FF00-$FF04  kernel API mailbox: COMMAND, FUNCTION, ERROR, STATUS,              ║
║              PARAMS (4 x int16) — store COMMAND last to dispatch               ║
║$FFEB        ReadLine          ┐ native kernel entry vectors                    ║
║$FFEE        ReadCharacter     ├ (jsr targets handled by the                    ║
║$FFF1        WriteCharacter    ├  firmware, not 6502 ROM)                       ║
║$FFF4        WaitMessage       ├                                                ║
║$FFF7        SendMessage       ┘                                                ║
║$FFFC-$FFFD  reset/IRQ vectors (cold start writes exec addr here)               ║
╚════════════════════════════════════════════════════════════════════════════════╝
```


## Not in the 6502 map

The screen lives in native RP2040 C++ memory, outside `cpuMemory`:
`graphicsMemory` (320x240 framebuffer), `consoleMemory`, the palette and
sprite/object memory. The kernel composites console characters *into*
`graphicsMemory`; the DVI output (real hardware) and the emulator window
both scan `graphicsMemory` out. That is why a graphics bug can be
invisible to `API_ERROR` yet obvious in a framebuffer read.

## Growth directions at a glance

- Dictionary: grows **up** from `DICT_END` ($2F9D) toward the editor store —
  20,579 B of room up to `EDTXTBASE` ($8000); `LOAD` refuses DP >= $8000.
- Editor text store: starts at `EDTXTBASE` ($8000), grows **up**.
- `WBSDAT` (WORDS_BUILD scratch list, self-test only): from $A000 up.
- Data stack: top at `DATASTK` ($BFF0), grows **down**.
- Forth return stack: base at `RETBASE` ($0200), grows **up** (256 B).
- 6502 hardware stack: SP starts at $FF, grows **down** through $0100-$01FF.

In interactive mode everything between $2F9D and $BFF0 is effectively one
growable pool: dictionary up, editor store up, data stack down.

_Figures above are for the production build (`-D TESTBOOT=0`): image 10,141 B,
`DICT_END` $2F9D, banner free 20,579 B — the 55-test self-test is assembled
OUT of it entirely. The CI build (`-D TESTBOOT=1`) adds the self-test (code,
helpers, messages, data): 21,316 B, `DICT_END` $5B44, free 9,404 B. Exact
image size and free-room figures shift with any code change._
