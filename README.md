# neoForth6502

A complete interactive Forth system for the [Neo6502](http://www.neo6502.com)
retro-computer, written in 6502 assembly for the emulator in
[`../neo6502-firmware`](../neo6502-firmware).

## What's in it

- **Direct-threaded Forth**: interpreter and colon compiler (`:` `;`),
  arithmetic, `IF/ELSE/THEN`, `BEGIN/UNTIL`, `DO/LOOP`, `VARIABLE`,
  `>R`/`R>`, `WORDS`, …
- **Screen editor** (kernel group-13 callback FSM) with `EDIT`
- **File `SAVE`/`LOAD`** (kernel group 3) round-trip
- **Cooperative multitasking**: priority-sorted tasks, `PAUSE`/`MS`,
  semaphores, `CREATE_TASK`/`ADD_TASK`
- **34-test headless boot self-test**, reported on the debug port
  (`FORTH SELF-TEST: PASS`)

## Usage

```
cd forth
./run.sh      # assemble with 64tass and run in the emulator (opens a window)
./test.sh     # headless end-to-end test (boot self-test must print PASS)
```

The full documentation — word reference, memory map, build details — lives in
[`forth/README.md`](forth/README.md). The multitasking upgrade instructions
that drove the design are in
[`neo6502_forth_upgrade_multitasking_instructions.md`](neo6502_forth_upgrade_multitasking_instructions.md).

## Requirements

- `64tass` (assembler)
- The `neo6502-firmware` emulator built (`make linux` in that directory)