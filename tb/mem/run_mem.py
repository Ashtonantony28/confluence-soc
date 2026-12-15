#!/usr/bin/env python3
"""Build and run the CX-1 memory-hierarchy cocotb benches on Verilator (ADR 0007).

    python3 tb/mem/run_mem.py stack [--seeds 1 2 3] [--blocks 60] [-j 2]
    python3 tb/mem/run_mem.py sdram [--seeds 1 2]
    python3 tb/mem/run_mem.py stack --define MUTANT_CX_NO_INV --expect-fail

Each bench is built once per define set under build/mem/. Exit status is non-zero if any run
fails (or, with --expect-fail, if any run passes: a mutant that survives is a test gap).
"""
import argparse
import concurrent.futures as cf
import os
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
TB = ROOT / "tb" / "mem"
sys.path.insert(0, str(TB))
import cx_mem_model as M  # noqa: E402

from cocotb_tools.runner import VerilatorControlFile, get_results, get_runner  # noqa: E402


def flist(path):
    out = []
    for line in (ROOT / path).read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("-f"):
            out.append(ROOT / line)
    return out


BENCHES = {
    "stack": dict(top="cx_mem_tb_top", module="test_cx_mem", test="stack_random",
                  sources=lambda: [VerilatorControlFile(ROOT / "sim/lint/peakrdl.vlt")] + flist("rtl/mem/files.f")
                  + flist("tb/mem/files.f")),
    "sdram": dict(top="cx_sdram_tb_top", module="test_cx_sdram", test="sdram_random", clk_ps=40_000,
                  sources=lambda: [ROOT / "rtl/lib/cf_fifo.sv", ROOT / "rtl/mem/cx_sdram_ctrl.sv",
                                   TB / "cx_sdram_model.sv", TB / "cx_sdram_tb_top.sv"]),
}
# the part's CL2 limit (IS42S16320D-7: 133 MHz): tRCD/tRP/tRC/tRAS/tDPL span several clocks
BENCHES["sdram133"] = dict(BENCHES["sdram"], clk_ps=7_500)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("bench", choices=BENCHES)
    ap.add_argument("--seeds", type=int, nargs="+", default=[1])
    ap.add_argument("--blocks", type=int, default=60)
    ap.add_argument("--define", action="append", default=[])
    ap.add_argument("--expect-fail", action="store_true")
    ap.add_argument("-j", type=int, default=1)
    ap.add_argument("--test", help="cocotb test function (default: the bench's random test)")
    a = ap.parse_args()
    b = BENCHES[a.bench]
    tag = a.bench + "".join("-" + d.lower() for d in a.define)
    bdir = ROOT / "build" / "mem" / tag
    bdir.mkdir(parents=True, exist_ok=True)
    rom = bdir / "rom.hex"
    rom.write_text("\n".join(M.rom_hex_lines()) + "\n")
    params = {"ROM_FILE": f'"{rom}"'} if a.bench == "stack" else {"CLK_PS": b["clk_ps"]}
    r = get_runner("verilator")
    r.build(sources=b["sources"](), hdl_toplevel=b["top"], build_dir=bdir,
            defines={d: 1 for d in a.define}, parameters=params,
            build_args=["--x-assign", "0", "--x-initial", "0", "-Wno-fatal", "-Wno-lint",
                        "-Wno-style", "--build-jobs", "2"],
            timescale=("1ns", "1ps"), log_file=bdir / "build.log")

    test = a.test or b["test"]
    jobs = [(a.bench, str(bdir), seed, a.blocks, test) for seed in a.seeds]
    bad = 0
    with cf.ProcessPoolExecutor(max(1, min(a.j, 2))) as ex:   # 4 shared CPUs: at most 2 sims
        for seed, total, fails, log in ex.map(one, jobs):
            ok = (fails == 0) != a.expect_fail
            word = "PASS" if fails == 0 else "FAIL"
            print(f"{tag} seed {seed}: {word} ({total - fails}/{total})"
                  f"{'' if ok else '  <-- unexpected'}  {log}", flush=True)
            bad += not ok
    sys.exit(1 if bad else 0)


def one(job):
    """One seed in its own process (the cocotb runner object is not thread safe)."""
    bench, bdir, seed, blocks, test = job
    b, bdir = BENCHES[bench], pathlib.Path(bdir)
    r = get_runner("verilator")
    # test() alone, on the image main() built (it only consults these source lists)
    r._sources, r._verilog_sources, r._vhdl_sources = [], [], []
    tdir = bdir / f"{test}-seed{seed}"
    tdir.mkdir(exist_ok=True)
    for stale in ("results.xml", "sim.log"):
        (tdir / stale).unlink(missing_ok=True)
    env = {"CXMEM_SEED": str(seed), "CXMEM_BLOCKS": str(blocks),
           "CXMEM_CLK_PS": str(b.get("clk_ps", 40_000)),
           "PYTHONPATH": str(TB) + os.pathsep + os.environ.get("PYTHONPATH", "")}
    try:
        xml = r.test(hdl_toplevel=b["top"], test_module=b["module"], build_dir=bdir,
                     hdl_toplevel_lang="verilog", testcase=test,
                     test_dir=tdir, extra_env=env, seed=seed, log_file=tdir / "sim.log",
                     results_xml=str(tdir / "results.xml"))
        total, fails = get_results(xml)
    except RuntimeError:                  # simulator died: count as a failure
        total, fails = 1, 1
    return seed, total, fails, tdir / "sim.log"


if __name__ == "__main__":
    main()
