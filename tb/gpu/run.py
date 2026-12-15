#!/usr/bin/env python3
"""Build and run the Prism GPU cocotb tests (cocotb 2.1 + Verilator 5.054), ADR 0009.

    python3 tb/gpu/run.py [-j 2] [--only vectors,isa] [--define MUTANT_X] [--expect-fail] [--pipelined]

One Verilator build of cx_prism per (parameters, defines) in build/gpu/<tag>/; each test module runs
in its own directory. Exit status is non-zero on any failure (or, with --expect-fail, on any pass).
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import os
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[2]
TB = Path(__file__).resolve().parent
SRCS = [ROOT / l.strip() for l in (ROOT / "rtl/gpu/files.f").read_text().splitlines() if l.strip()]
VLT = [ROOT / "sim/lint/prism.vlt", ROOT / "sim/lint/peakrdl.vlt"]

# test name -> (module, extra env)
TESTS = {
    "isa":     ("test_prism_isa", {}),
    "vectors": ("test_prism_vectors", {}),
    "frame":   ("test_prism_frame", {}),
    "random":  ("test_prism_random", {}),
}


def build(tag, params, defines):
    bdir = ROOT / "build/gpu" / tag
    r = get_runner("verilator")
    r.build(sources=SRCS, hdl_toplevel="cx_prism", build_dir=bdir, parameters=params,
            defines={d: 1 for d in defines + ["PRISM_TRACE"]},
            build_args=[str(v) for v in VLT] + ["-Wno-fatal", "-j", "2", "-O3", "--x-assign", "fast"],
            timescale=("1ns", "1ps"), log_file=bdir / "build.log")
    return r, bdir


def run_test(tag, params, defines, name, env, seed):
    r, bdir = build(tag, params, defines)   # up to date: a no-op that gives this thread its own runner
    mod, extra = TESTS[name]
    tdir = bdir / name
    tdir.mkdir(parents=True, exist_ok=True)
    for f in tdir.glob("prism_trace_core*.txt"):
        f.unlink()
    t0 = time.time()
    try:
        xml = r.test(test_module=mod, hdl_toplevel="cx_prism", build_dir=bdir, test_dir=tdir,
                     extra_env={"PYTHONPATH": str(TB) + os.pathsep + os.environ.get("PYTHONPATH", ""),
                                **env, **extra},
                     seed=seed, log_file=tdir / "run.log", results_xml=str(tdir / "results.xml"))
    except Exception as e:  # noqa: BLE001
        return name, False, time.time() - t0, f"run error: {e}"
    cases = ET.parse(xml).findall(".//testcase")
    fails = [c.get("name") for c in cases if c.find("failure") is not None or c.find("error") is not None]
    ok = bool(cases) and not fails
    return name, ok, time.time() - t0, f"{len(cases)} tests" + (f", failed: {fails}" if fails else "")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", type=int, default=2)
    ap.add_argument("--only", default="isa,vectors,frame,random")
    ap.add_argument("--define", action="append", default=[])
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--pipelined", action="store_true")
    ap.add_argument("--cores", type=int, default=4)
    ap.add_argument("--stack", type=int, default=16, help="STACK_DEPTH (4 for the overflow test)")
    ap.add_argument("--env", action="append", default=[], help="KEY=VALUE passed to the tests")
    ap.add_argument("--expect-fail", action="store_true", help="mutation run: pass iff some test fails")
    a = ap.parse_args()
    params = {"NUM_CORES": a.cores, "PIPELINED": int(a.pipelined), "STACK_DEPTH": a.stack}
    tag = f"c{a.cores}" + ("_p" if a.pipelined else "") + (f"_s{a.stack}" if a.stack != 16 else "") + "".join("_" + d.lower() for d in a.define)
    env = {"PRISM_CORES": str(a.cores), "PRISM_STACK": str(a.stack), "PRISM_SEED": str(a.seed),
           "PRISM_PIPELINED": str(int(a.pipelined)), **dict(kv.split("=", 1) for kv in a.env)}
    t0 = time.time()
    try:
        build(tag, params, a.define)
    except Exception as e:  # noqa: BLE001
        print(f"BUILD FAIL {tag}: {e}")
        sys.exit(0 if a.expect_fail else 1)
    print(f"built {tag} in {time.time() - t0:.0f}s", flush=True)
    names = [n for n in a.only.split(",") if n]
    allok = True
    anyfail = False
    with cf.ThreadPoolExecutor(max_workers=a.j) as ex:
        for name, ok, dt, msg in ex.map(lambda n: run_test(tag, params, a.define, n, env, a.seed), names):
            anyfail |= not ok
            allok &= ok
            tag2 = ("SURVIVED" if ok else "KILLED") if a.expect_fail else ("PASS" if ok else "FAIL")
            print(f"{tag2:8s} {name:8s} {' '.join(a.define):24s} {dt:7.1f}s  {msg}", flush=True)
    if a.expect_fail:
        sys.exit(0 if anyfail else 1)
    sys.exit(0 if allok else 1)


if __name__ == "__main__":
    main()
