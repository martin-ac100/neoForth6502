# Neo6502 Hello World (6502 assembly)

> **Note:** this directory holds the minimal *Hello World* example only.
> The full Forth system (interactive loop, screen editor, file SAVE/LOAD)
> lives in [`forth/`](forth/) — run it with `./forth/run.sh` or
> `cd forth && ./run.sh`. This example has **no keyboard input**: it
> prints its message and loops forever by design.

A minimal "Hello, World!" for the [Neo6502](http://www.neo6502.com) retro-computer,
written in 6502 assembly and tested with the emulator from
[`../neo6502-firmware`](../neo6502-firmware).

## What it does

1. Sounds the startup beep (API group 8, function 3)
2. Moves the cursor to the home position (API group 2, function 7)
3. Prints `Hello, World!` on the console, one character at a time
   (API group 2, function 6, via the kernel's `WriteCharacter` ROM routine at `$fff1`)
4. Mirrors the text to the debug port (API group 1, function 10), which the emulator
   writes to its stderr — this is what makes the example testable headlessly
5. Loops forever; close the emulator window to quit

The program uses the kernel API include shipped with the firmware:
`../neo6502-firmware/examples/assembly/neo6502.asm.inc` (constants, jump vectors
and macros). Note its `API_*` constants embed the `#` immediate marker, so they
are written `lda API_FN_BEEP` (immediate), never `lda #API_FN_BEEP`.

## Usage

```
./run.sh      # assemble with 64tass and run in the emulator (opens a window)
./test.sh     # headless end-to-end test (dummy SDL drivers, no window)
```

Both scripts assemble `hello.asm` to `hello.neo` (raw image for `$0800`, plus a
`hello.lst` listing) and then invoke `../neo6502-firmware/bin/neo`:

```
neo hello.neo@800 cold    # load the image at $0800, cold-boot into it
```

The emulator embeds the Neo6502 kernel and BASIC, so no extra images are needed.
`test.sh` runs the emulator with `SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy`
and a timeout, then checks that `Hello, World!` came out on the debug port —
the same message data the console loop prints, through the real API path.

## Requirements

- `64tass` (assembler)
- The `neo6502-firmware` emulator built (`make linux` in that directory)# neoForth6502
# neoForth6502
