"""(d) Random programs (tb/gpu/prism_randgen.py) on random grids / block sizes, RTL vs the golden model:
SDRAM after the launch (per-thread output slots, block counters) and INSTRET must be identical.
PRISM_RANDOM_N programs (default 100) from PRISM_SEED (run.py --seed)."""
import os
import random

import cocotb

from prismtb import ARGS, DATA, PROG, Bench, start
from prism.sim import Launch
from prism_randgen import SLOT_BYTES, TABLE_BYTES, Gen

OUT, TAB, CNT = DATA, DATA + 0x8_0000, DATA + 0x9_0000


@cocotb.test()
async def random_programs(dut):
    await start(dut)
    b = Bench(dut)
    await b.init()
    seed = int(os.environ.get("PRISM_SEED", 1))
    rng = random.Random(seed)
    n = int(os.environ.get("PRISM_RANDOM_N", 100))
    tot = 0
    for i in range(n):
        gx, gy = rng.randint(1, 4), rng.randint(1, 2)
        bd = rng.randint(1, b.cfg.threads_per_core)
        ps = seed * 1000 + i
        src = Gen(ps, coreid_ok=gx * gy <= b.cfg.num_cores).program(nregions=rng.randint(3, 8))
        tab = [rng.getrandbits(32) for _ in range(TABLE_BYTES // 4)]
        assert gx * gy * bd * SLOT_BYTES <= TAB - OUT

        def setup(m, tab=tab):
            m.write_words(ARGS, [OUT, TAB, CNT])
            m.write_words(TAB, tab)
        fault, cycles, instr = await b.check(src, Launch(PROG, 0, gx, gy, bd, ARGS), setup, name=f"random #{i} seed {ps}")
        assert fault is None
        tot += instr
        dut._log.info(f"random #{i} (seed {ps}): grid {gx}x{gy} x {bd} threads, {instr} warp instr, "
                      f"{cycles} cycles: equal to the model")
    dut._log.info(f"{n} random programs, {tot} warp instructions, all equal to the golden model")
