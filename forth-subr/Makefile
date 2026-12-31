FW ?= /home/martin/src/ai/neo6502-firmware
TESTBOOT ?= 0

all: forth.neo

dict_generated.asm: lib/core.fth lib/io.fth lib/sched.fth lib/repl.fth lib/fileio.fth crossforth.py
	python3 crossforth.py lib/core.fth lib/io.fth lib/sched.fth lib/repl.fth lib/fileio.fth > dict_generated.asm

forth.neo: main.asm runtime.asm ui.asm dict_generated.asm
	64tass --mw65c02 --nostart -I $(FW)/examples/assembly -D TESTBOOT=$(TESTBOOT) --list forth.lst --output=forth.neo main.asm

clean:
	rm -f forth.neo forth.lst dict_generated.asm

.PHONY: all clean
