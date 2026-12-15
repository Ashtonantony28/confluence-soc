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
import subprocess
import sys
import time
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
}


def run(model: Path, name: str) -> tuple[str, bool, str, float]:
    cycles, extra = TESTS[name]
    out = ROOT / "build/chip/tests" / name
    out.mkdir(parents=True, exist_ok=True)
    img = ROOT / "build/sw/tests" / f"{name}.bin"
    cmd = [str(model), f"+image={img}", f"+max_cycles={cycles}", f"+log={out / 'console.log'}",
           f"+fb={out}/", "+quiet", "+trace=16"] + extra
    t0 = time.time()
    p = subprocess.run(cmd, capture_output=True, text=True, cwd=out)
    (out / "sim.log").write_text(p.stdout + p.stderr)
    summary = next((l for l in p.stderr.splitlines() if l.startswith("cx1_tb: ") and "cycles" in l), "")
    return name, p.returncode == 0, summary.replace("cx1_tb: ", ""), time.time() - t0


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
