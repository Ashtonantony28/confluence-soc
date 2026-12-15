#!/usr/bin/env python3
"""Run the CX-1 chip-level C tests on the Verilator chip model (ADR 0010).

    python3 tb/chip/run_tests.py [--model build/chip/Vcx1_tb] [-j 2] [--only hello,timer]

Each test is sw/tests/<name>.c built into build/sw/tests/<name>.bin, loaded into SDRAM, booted
through the boot ROM (sim fast boot) and must end with the sifive_test PASS write within its
cycle budget. Console logs and frame dumps land in build/chip/tests/<name>/.
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import os
import subprocess
import sys
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# name -> (max cycles, extra plusargs)
TESTS = {
    "hello":   (2_000_000, []),
    "timer":   (3_000_000, []),
    "plic":    (3_000_000, []),
    "l2":      (6_000_000, []),
    "march":   (40_000_000, []),
    "display": (6_000_000, []),
    "npu":     (4_000_000, []),
    "hart1":   (4_000_000, []),
    "gpu":     (2_000_000, []),
    "fpu":     (3_000_000, ["+commit_log=rtl.trace"]),
}
# cx1-emu (ferrite/emu) for the commit-log cross-check; the check is skipped when it is absent
EMU = Path(os.environ.get("CX1_EMU", "/mnt/project-files/ferrite/emu/cx1-emu-linux-x86_64"))


def read_png_rgb(path: Path) -> tuple[int, int, bytes]:
    """Decode the bench's 8-bit RGB PNG (filter type 0 rows) into packed RGB bytes."""
    data = path.read_bytes()
    pos, idat = 8, b""
    w = h = 0
    while pos < len(data):
        n = int.from_bytes(data[pos:pos + 4], "big")
        kind, body = data[pos + 4:pos + 8], data[pos + 8:pos + 8 + n]
        if kind == b"IHDR":
            w, h = int.from_bytes(body[0:4], "big"), int.from_bytes(body[4:8], "big")
        elif kind == b"IDAT":
            idat += body
        pos += 12 + n
    raw = zlib.decompress(idat)
    stride = 1 + 3 * w
    assert all(raw[y * stride] == 0 for y in range(h)), "unexpected PNG row filter"
    return w, h, b"".join(raw[y * stride + 1:(y + 1) * stride] for y in range(h))


def display_pattern(x: int, y: int, w: int = 640, h: int = 480) -> int:
    """Python twin of sw/tests/display.c pattern() (RGB565)."""
    if x in (0, w - 1) or y in (0, h - 1):
        return 0xFFFF
    if y < 240:
        return (0xFFFF, 0xFFE0, 0x07FF, 0x07E0, 0xF81F, 0xF800, 0x001F, 0x0000)[x // 80]
    r, g = (x * 31) // 639, ((y - 240) * 63) // 239
    return r << 11 | g << 5 | (31 - r)


def check_display(out: Path) -> str:
    png = out / "display.png"
    if not png.exists():
        return "no frame dump"
    w, h, rgb = read_png_rgb(png)
    if (w, h) != (640, 480):
        return f"frame is {w}x{h}"
    bad = 0
    for y in range(h):
        for x in range(w):
            p = display_pattern(x, y)
            r, g, b = p >> 11, (p >> 5) & 63, p & 31
            exp = bytes(((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)))
            i = 3 * (y * w + x)
            bad += rgb[i:i + 3] != exp
    return f"{bad} pixels differ" if bad else ""


def find_emu() -> Path | None:
    """The emulator binary; the shared copy is not executable, so run a private copy of it."""
    if not EMU.exists():
        return None
    if EMU.stat().st_mode & 0o111:
        return EMU
    local = ROOT / "build/cx1-emu"
    if not local.exists() or local.stat().st_mtime < EMU.stat().st_mtime:
        local.parent.mkdir(parents=True, exist_ok=True)
        local.write_bytes(EMU.read_bytes())
        local.chmod(0o755)
    return local


def check_trace(out: Path) -> str:
    """RTL commit log vs cx1-emu running the same boot ROM + image (tb/chip/trace_diff.py)."""
    emu = find_emu()
    if emu is None:
        return ""
    img = ROOT / "build/sw/tests" / f"{out.name}.bin"
    subprocess.run([str(emu), "--bootrom", str(ROOT / "build/sw/bootrom.bin"), "--bin", str(img),
                    "--no-stdin", "--quiet", "--trace", str(out / "emu.trace")],
                   capture_output=True, timeout=120)
    p = subprocess.run([sys.executable, str(ROOT / "tb/chip/trace_diff.py"), str(out / "rtl.trace"),
                        str(out / "emu.trace"), "--start-pc", "0x1000"], capture_output=True, text=True)
    (out / "trace_diff.log").write_text(p.stdout + p.stderr)
    return "" if p.returncode == 0 else "commit log differs from cx1-emu (trace_diff.log)"


CHECKS = {"display": check_display, "fpu": check_trace}


def run(model: Path, name: str) -> tuple[str, bool, str, float]:
    cycles, extra = TESTS[name]
    out = ROOT / "build/chip/tests" / name
    out.mkdir(parents=True, exist_ok=True)
    img = ROOT / "build/sw/tests" / f"{name}.bin"
    cmd = [str(model.resolve()), f"+image={img}", f"+max_cycles={cycles}", f"+log={out / 'console.log'}",
           f"+fb={out}/", "+quiet", "+trace=16"] + extra
    t0 = time.time()
    p = subprocess.run(cmd, capture_output=True, text=True, cwd=out)
    (out / "sim.log").write_text(p.stdout + p.stderr)
    summary = next((l for l in p.stderr.splitlines() if l.startswith("cx1_tb: ") and "cycles" in l), "")
    ok = p.returncode == 0
    if ok and name in CHECKS:
        err = CHECKS[name](out)
        if err:
            ok, summary = False, f"{name} check: {err}; {summary}"
    return name, ok, summary.replace("cx1_tb: ", ""), time.time() - t0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", type=Path, default=ROOT / "build/chip/Vcx1_tb")
    ap.add_argument("-j", type=int, default=2)
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    names = [n for n in TESTS if (not a.only or n in a.only.split(","))
             and (ROOT / "sw/tests" / f"{n}.c").exists()]
    subprocess.run(["make", "-s", "-C", str(ROOT / "sw"), "tests"], check=True)
    fails = 0
    with cf.ThreadPoolExecutor(a.j) as ex:
        for name, ok, summary, dt in ex.map(lambda n: run(a.model, n), names):
            fails += not ok
            print(f"{'PASS' if ok else 'FAIL':5s} {name:8s} {dt:6.1f}s  {summary}", flush=True)
    print(f"test-chip: {len(names) - fails}/{len(names)} passed")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
