# Neo6502 memory map

Actual layout of the 64 KB 6502 address space used by `forth/forth.asm`
(FORTHBOOT.neo), verified against the current build's `forth.lbl` labels.
Addresses in hex. `[test]` = region touched only during the 45-test boot
self-test, which runs only in the CI build (`test.sh`, `-D TESTBOOT=1`) — the
production build (`run.sh`/`make_hw.sh`, `-D TESTBOOT=0`) skips it; interactive
mode never goes there either way.

```
╔════════════════════════════════════════════════════════════════════════════════╗
║Neo6502 — 6502 soft-core address space (64 KB cpuMemory)                        ║
╠════════════════════════════════════════════════════════════════════════════════╣
║$0000-$000F  ZP hot vars: TOS, DSP, SV, RSP, BASE, STATE, WL/IP, HPTR           ║
║$0010-$001F  ZP: DP0 stash, WBPT/WBCNT (WORDS_BUILD), T43 stashes        [test] ║
║$0020-$0021  ZP: SCRPT scratch pointer                                          ║
║$0022-$002C  ZP: scheduler (FIRST_TASK, CUR_TASK, TMP_TASK, NOW, FWAKE)         ║
║$0030-$003D  ZP: TIBPTR, INOFF, CNT, SGN, DIG, IDX, SCR1-6, FIX                 ║
║$003E        ZP: CURTEST                                                 [test] ║
║$0040-$004F  ZP: DBGBUF (U. output scratch)                                     ║
║$0050-$0055  ZP: EDSRC / EDDST / EDTXTPT (editor move pointers)                 ║
║$0060-$009F  ZP: NAMBUF (63-char upper-case name)                               ║
║$00A0-$00FF  ZP: free                                                           ║
╠════════════════════════════════════════════════════════════════════════════════╣
║$0100-$01FF  6502 hardware stack (SP starts $FF, grows DOWN)                    ║
║$0200-$02FF  Forth return stack (RETBASE, grows UP, 256 B)                      ║
║$0300-$030C  sys vars: LAST, DP, FIND/NUMBER results, TIBLO/HI, ERRFLG          ║
║$030E-$0310  T33 test stashes                                            [test] ║
║$0311-$03FF  free                                                               ║
║$0400-$04FF  NAMBUFB + EDLINEBUF (editor line scratch)                          ║
║$0500-$05FF  TIBBASE (terminal input buffer)                                    ║
║$0600-$06FF  HDRBUF, FMODE/FERR, EDLCNT/EDLINENO/EDLEN/EDFOUND/EDCNT            ║
║$0700-$07FF  free                                                               ║
╠═══════════════════ FORTH IMAGE  ($0800-$21F9)  —  6,649 B ═════════════════════╣
║$0800        entry — FORTHBOOT.neo image starts                                 ║
║              code: interpreter, primitives, editor, scheduler,                 ║
║              kernel-API wrappers (CI build adds the self-test)                 ║
║$1E5E        RDLDEF                                                             ║
║$1E79        SPAWNDEF                                                           ║
║$1E90-$1F22  LOGO_DATA (147 B logo bytecode table)                              ║
║$1F23-$1F8E  MAIN_TCB (108 B boot-task control block)                           ║
║$1F8F-$21F8  static dictionary continues → LAST_WORD (H_SPAWN $21EF)            ║
║$21F9        DICT_END = image end                                               ║
╠════════════════════════════════════════════════════════════════════════════════╣
║$21F9-$7FFF  FREE dictionary growth room — 24,071 B  <-- banner N               ║
║              (LOAD refuses DP >= $8000)                                        ║
║$8000-...    EDTXTBASE: editor text store, [len][chars...] lines, UP            ║
║$A000-~$A320 WBSDAT: WORDS_BUILD list (~800 B)                     [test]       ║
║$4800-$4BFF  T38 ED_MOVDN scratch (zeroed + pattern blocks)          [test]     ║
║$4C00-$BFEF  free RAM (~29 KB, minus the editor store & WBSDAT above)           ║
║$BFF0        DATASTK top — data stack grows DOWN from here (toward              ║
║              the image; collision only after ~22K entries)                     ║
║$C000-$FEFF  free / unused (~16 KB)                                             ║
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

- Dictionary: grows **up** from `DICT_END` ($21F9) toward the editor store —
  24,071 B of room up to `EDTXTBASE` ($8000); `LOAD` refuses DP >= $8000.
- Editor text store: starts at `EDTXTBASE` ($8000), grows **up**.
- `WBSDAT` (WORDS_BUILD scratch list, self-test only): from $A000 up.
- Data stack: top at `DATASTK` ($BFF0), grows **down**.
- Forth return stack: base at `RETBASE` ($0200), grows **up** (256 B).
- 6502 hardware stack: SP starts at $FF, grows **down** through $0100-$01FF.

In interactive mode everything between $21F9 and $BFF0 is effectively one
growable pool: dictionary up, editor store up, data stack down.

_Figures above are for the production build (`-D TESTBOOT=0`): image 6,649 B,
`DICT_END` $21F9, banner free 24,071 B — the 45-test self-test is assembled
OUT of it entirely. The CI build (`-D TESTBOOT=1`) adds the self-test (code,
helpers, messages, data): 13,559 B, `DICT_END` $3CF7, free 17,161 B. Exact
image size and free-room figures shift with any code change._
