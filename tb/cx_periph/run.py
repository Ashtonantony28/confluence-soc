#!/usr/bin/env python3
"""Build and run the CX-1 peripheral cocotb tests (cocotb 2.1 + Verilator 5.054).

    python3 tb/cx_periph/run.py [-j 2] [--only clint,plic] [--define MUTANT_X] [--seed N]

Each bench builds into build/cx_periph/<bench>[_<define>]; exit status is non-zero on any failure.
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
PKG = [ROOT / "rtl/pkg/cx_periph_pkg.sv"]
P = ROOT / "rtl/periph"
G = ROOT / "regs/gen/rtl"
VLT = [ROOT / "sim/lint/cx_periph.vlt", ROOT / "sim/lint/peakrdl.vlt"]
UART = [P / "cx_fifo.sv", P / "cx_uart_tx.sv", P / "cx_uart_rx.sv", P / "cx_uart16550.sv"]
SPI = [P / "cx_fifo.sv", P / "cx_spi.sv"]
I2C = [P / "cx_i2c_bit.sv", P / "cx_i2c.sv"]
SYS = [G / "cx_sys_ctrl_regs_pkg.sv", G / "cx_sys_ctrl_regs.sv", P / "cx_sys_ctrl.sv",
       G / "cx_hart1_ctl_regs_pkg.sv", G / "cx_hart1_ctl_regs.sv", P / "cx_hart1_ctl.sv"]
DISP = [G / "cx_display_regs_pkg.sv", G / "cx_display_regs.sv", P / "cx_fifo.sv",
        P / "cx_vga_timing.sv", P / "cx_display.sv"]
BRIDGE = [ROOT / "rtl/lib/cf_fifo.sv", ROOT / "rtl/bridge/axi2axil.sv", ROOT / "rtl/bridge/axil2apb.sv"]

# bench name -> (toplevel, sources, test module); PARAMS overrides module parameters
BENCHES = {
    "clint":   ("cx_clint", [P / "cx_clint.sv"], "test_cx_clint"),
    "plic":    ("cx_plic", [P / "cx_plic.sv"], "test_cx_plic"),
    "uart":    ("cx_uart16550", UART, "test_cx_uart"),
    "sysctl":  ("tb_cx_sys", SYS + [TB / "tb_cx_sys.sv"], "test_cx_sys"),
    "display": ("cx_display", DISP, "test_cx_display"),
    "spi":     ("cx_spi", SPI, "test_cx_spi"),
    "i2c":     ("cx_i2c", I2C, "test_cx_i2c"),
    "gpio":    ("cx_gpio", [P / "cx_gpio.sv"], "test_cx_gpio"),
    "i2s":     ("cx_i2s", [G / "cx_i2s_regs_pkg.sv", G / "cx_i2s_regs.sv", P / "cx_fifo.sv",
                           P / "cx_i2s.sv"], "test_cx_i2s"),
    "subsys":  ("cx_periph_subsystem",
                [ROOT / l.strip() for l in (ROOT / "rtl/periph/files.f").read_text().splitlines()
                 if l.strip() and not l.startswith("#")], "test_cx_subsystem"),
}


PARAMS = {"spi": {"NCS": 2}}


def uniq(xs):
    out = []
    for x in xs:
        if x not in out:
            out.append(x)
    return out


def run_bench(name, defines, seed):
    top, srcs, mod = BENCHES[name]
    tag = name + "".join("_" + d.lower() for d in defines)
    bdir = ROOT / "build/cx_periph" / tag
    r = get_runner("verilator")
    t0 = time.time()
    log = bdir / "run.log"
    bdir.mkdir(parents=True, exist_ok=True)
    try:
        r.build(sources=uniq(PKG + srcs), hdl_toplevel=top, build_dir=bdir,
                defines={d: 1 for d in defines}, parameters=PARAMS.get(name, {}), build_args=[str(v) for v in VLT] + ["-Wno-fatal", "-j", "2"],
                timescale=("1ns", "1ps"), log_file=bdir / "build.log")
        xml = r.test(test_module=mod, hdl_toplevel=top, build_dir=bdir, test_dir=bdir,
                     extra_env={"PYTHONPATH": str(TB) + os.pathsep + os.environ.get("PYTHONPATH", "")},
                     seed=seed, log_file=log, results_xml=str(bdir / "results.xml"))
    except Exception as e:  # build failure
        return name, defines, False, time.time() - t0, f"build/run error: {e}"
    tree = ET.parse(xml)
    cases = tree.findall(".//testcase")
    fails = [c.get("name") for c in cases if c.find("failure") is not None or c.find("error") is not None]
    ok = bool(cases) and not fails
    return name, defines, ok, time.time() - t0, f"{len(cases)} tests, failed: {fails}" if fails else f"{len(cases)} tests"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", type=int, default=2)
    ap.add_argument("--only", default="")
    ap.add_argument("--define", action="append", default=[])
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--expect-fail", action="store_true", help="mutation run: pass iff the bench fails")
    a = ap.parse_args()
    names = [n for n in BENCHES if not a.only or n in a.only.split(",")]
    allok = True
    with cf.ThreadPoolExecutor(max_workers=a.j) as ex:
        for name, d, ok, dt, msg in ex.map(lambda n: run_bench(n, a.define, a.seed), names):
            good = (not ok) if a.expect_fail else ok
            allok &= good
            tag = ("KILLED" if not ok else "SURVIVED") if a.expect_fail else ("PASS" if ok else "FAIL")
            print(f"{tag:8s} {name:8s} {' '.join(d):28s} {dt:6.1f}s  {msg}", flush=True)
    sys.exit(0 if allok else 1)


if __name__ == "__main__":
    main()
