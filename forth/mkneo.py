#!/usr/bin/env python3
#***************************************************************
# Wrap a raw 6502 image in the Neo6502 "NEO Load" file format
# so the real machine's kernel loader (LoadExtended / message
# 3,2) can load it from a USB stick or SD card and autorun it.
#
# Format (verified against the firmware source,
# core/firmware/common/sources/interface/fileinterface.cpp,
# and the emulator's copy in core/emulator/src/core/sys_processor.cpp):
#
#   Header (8 bytes):
#     [0]    0x03                not a valid opcode / first program byte
#     [1..3] 'N' 'E' 'O'         magic
#     [4..5] version major/minor ($00 $00)
#     [6..7] execute address, little-endian ($FFFF = do not autorun)
#
#   Block(s), repeated while control bit 7 is set:
#     [0]    control byte (bit 7 = another block follows)
#     [1..2] load address, little-endian ($FFFF = graphics memory)
#     [3..4] size in bytes, little-endian
#     ...    ASCIIZ comment (parser reads until NUL; min. 1 byte)
#     ...    size bytes of data
#
# After loading, the firmware writes "JMP <execute address>" into
# the parameter area ($FF08) and the kernel JSRs it — that is how
# BASIC's `load "FILE.NEO"` (and autostart.bas) end up running the
# loaded program.
#***************************************************************
import argparse


def build_neo(data: bytes, load_addr: int, exec_addr: int, comment: str) -> bytes:
    if len(data) > 0xFFFF:
        raise SystemExit("error: image larger than 64K — cannot fit one NEO block")
    out = bytearray()
    # header: magic, version, execute address (little-endian)
    out += bytes([0x03]) + b"NEO" + bytes([0x00, 0x00])
    out += bytes([exec_addr & 0xFF, (exec_addr >> 8) & 0xFF])
    # single block: control, load address, size (all little-endian)
    out += bytes([0x00])                                   # last block
    out += bytes([load_addr & 0xFF, (load_addr >> 8) & 0xFF])
    out += bytes([len(data) & 0xFF, (len(data) >> 8) & 0xFF])
    # ASCIIZ comment (the parser always reads at least one byte)
    out += comment.encode("ascii") + b"\x00"
    out += data
    return bytes(out)


def main() -> None:
    ap = argparse.ArgumentParser(
        description="Wrap a raw 6502 image in the Neo6502 NEO Load file format.")
    ap.add_argument("input", help="raw 6502 image file")
    ap.add_argument("-o", "--output", help="output file (default: <input>.neo)")
    ap.add_argument("-x", "--exec", default="0x0800",
                    help="execute address (default: 0x0800)")
    ap.add_argument("-a", "--load-address", default=None,
                    help="load address (default: same as execute address)")
    ap.add_argument("-c", "--comment", default="neo6502 image",
                    help="ASCIIZ block comment")
    args = ap.parse_args()

    exec_addr = int(args.exec, 0)
    load_addr = exec_addr if args.load_address is None else int(args.load_address, 0)
    output = args.output or (args.input + ".neo")

    with open(args.input, "rb") as f:
        data = f.read()

    with open(output, "wb") as f:
        f.write(build_neo(data, load_addr, exec_addr, args.comment))
    print(f"{output}: {len(data)} bytes at ${load_addr:04X}, execute ${exec_addr:04X}")


if __name__ == "__main__":
    main()