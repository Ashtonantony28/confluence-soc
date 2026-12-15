#!/usr/bin/env python3
"""bin2hex64.py IN.bin OUT.hex64 [--pad BYTES]: flat binary -> one 64-bit little-endian word per
line ($readmemh format of cx_rom_1r / vortex_ram INIT_FILE), zero-padded to --pad bytes."""
import argparse
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument("src", type=Path)
ap.add_argument("dst", type=Path)
ap.add_argument("--pad", type=int, default=0)
a = ap.parse_args()
b = a.src.read_bytes()
if a.pad and len(b) > a.pad:
    raise SystemExit(f"bin2hex64: {a.src} is {len(b)} bytes > {a.pad}")
b += bytes(max(a.pad, (len(b) + 7) // 8 * 8) - len(b))
a.dst.write_text("".join(f"{int.from_bytes(b[i:i + 8], 'little'):016x}\n" for i in range(0, len(b), 8)))
