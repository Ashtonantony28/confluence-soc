#!/usr/bin/env python3
"""Boot the OS thread's VortexOS images on the CX-1 chip model (ADR 0011).

    python3 tb/chip/boot_os.py [--model build/chip/Vcx1_tb] [--images DIR] [--only nommu,mmu]
                               [--max-cycles N] [--wall S] [--out DIR] [-j 2] [--commit-log]

For each profile the flat image (`vortexos-cx1-<profile>.bin`) is preloaded at 0x8000_0000 and
entered through the real boot ROM (sim fast boot, mode 3), exactly like the chip tests. Once the
shell prompt `vortex:/# ` appears, the bench types the commands in --script on UART0 RX; the
script ends with `poweroff`, which writes sifive_test 0x5555 and ends the run. PASS: every
expected console milestone, the shell prompt included, and a clean poweroff. PROMPT: every
milestone, but the cycle/wall bound ended the run before poweroff (not a failure: a slow host).
FAIL: a milestone is missing (hang, trap, panic) or the run failed.

Missing images skip the run (exit 0, "SKIP"): CI has no OS images. Console logs, the bench
summary (cycles, wall time, cycles/s) and, with --commit-log, the commit log land in --out.
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import signal
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IMAGES = Path("/mnt/project-files/computer/os-images")
PROFILES = ("nommu", "mmu")
PROMPT = "vortex:/# "
SCRIPT = "uname -a\nls /bin\npoweroff\n"
MILESTONES = ("CX-1 bootrom", "VortexOS 0.1 (cx1", "initramfs:", "init: VortexOS starting", PROMPT)


def boot(model: Path, img: Path, out: Path, prof: str, a) -> tuple[str, str]:
    out.mkdir(parents=True, exist_ok=True)
    script = out / f"{prof}.uart_in.txt"
    script.write_text(a.script.replace("\\n", "\n"))
    console = out / f"{prof}.console.log"
    cmd = [str(model.resolve()), f"+image={img}", f"+max_cycles={a.max_cycles}", f"+log={console}",
           f"+uart_in={script}", f"+uart_in_after={PROMPT}", f"+uart_in_gap={a.uart_gap}",
           "+quiet", "+trace=64", f"+fb={out}/{prof}-"]
    if a.commit_log:
        cmd.append(f"+commit_log={out / (prof + '.commit.trace')}")
    t0 = time.time()
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, cwd=out)
    try:
        _, err = p.communicate(timeout=a.wall)
    except subprocess.TimeoutExpired:            # SIGINT: the bench ends cleanly with its summary
        p.send_signal(signal.SIGINT)
        _, err = p.communicate()
        err += f"boot_os: stopped after {a.wall} s wall\n"
    rc = p.returncode
    (out / f"{prof}.sim.log").write_text(err)
    text = console.read_text(errors="replace") if console.exists() else ""
    missing = [m for m in MILESTONES if m not in text]
    summary = next((l for l in err.splitlines() if l.startswith("cx1_tb: ") and "cycles" in l),
                   err.strip().splitlines()[-1] if err.strip() else "no summary")
    prompt = next((l.replace("cx1_tb: ", "") for l in err.splitlines() if "seen at cycle" in l), "")
    detail = summary.replace("cx1_tb: ", "") + (f"; prompt {prompt}" if prompt else "")
    if missing:
        detail += f"; missing: {', '.join(repr(m) for m in missing)}"
        res = "FAIL"
    elif rc == 0:
        res = "PASS"                             # shell reached, script ran, clean poweroff
    elif rc in (124, -signal.SIGINT) or "stopped by signal" in err:
        res = "PROMPT"                           # shell reached; the bound ended the script
    else:
        res = "FAIL"
    return res, f"{detail} ({time.time() - t0:.0f} s)"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", type=Path, default=ROOT / "build/chip/Vcx1_tb")
    ap.add_argument("--images", type=Path, default=IMAGES)
    ap.add_argument("--only", default=",".join(PROFILES))
    ap.add_argument("--max-cycles", type=int, default=120_000_000)
    ap.add_argument("--wall", type=int, default=1800, help="wall-clock bound per run, seconds")
    ap.add_argument("--uart-gap", type=int, default=3000, help="clocks between typed characters")
    ap.add_argument("--script", default=SCRIPT)
    ap.add_argument("--out", type=Path, default=ROOT / "build/chip/boot-os")
    ap.add_argument("--commit-log", action="store_true")
    ap.add_argument("-j", type=int, default=2)
    a = ap.parse_args()
    runs = []
    for prof in a.only.split(","):
        img = a.images / f"vortexos-cx1-{prof}.bin"
        if not img.exists():
            print(f"SKIP  {prof:6s} {img} not found")
            continue
        runs.append((prof, img))
    if not runs:
        return 0
    if not a.model.exists():
        print(f"boot-os: no chip model at {a.model} (make chip-build)")
        return 2
    fails = 0
    with cf.ThreadPoolExecutor(a.j) as ex:
        for prof, (res, detail) in zip([r[0] for r in runs],
                                       ex.map(lambda r: boot(a.model, r[1], a.out, r[0], a), runs)):
            fails += res not in ("PASS", "PROMPT")
            print(f"{res:5s} {prof:6s} {detail}", flush=True)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
