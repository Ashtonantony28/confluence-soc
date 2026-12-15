"""(b) Every golden-model vector of the shader-toolchain thread (tb/gpu/vectors, from rtl-vectors.tgz)
through the CSR / command-ring path of cx_prism with the Python AXI memory: final memory must be
bit-exact (prism/export.py check_final), and where the vector carries the model's issue trace, every
block's RTL issue sequence must equal the model's (warps are LRR inside a core in both; blocks run
concurrently on different cores in the RTL, so only the per-block order is comparable).

PRISM_VECTORS selects vectors (comma-separated stems, default: all)."""
import json
import os
from pathlib import Path

import cocotb

from prismtb import AxiMem, Gpu, TraceReader, cfg_from_env, model_trace_by_block, start
from prism.export import check_final, load_vector
from prism.memory import Memory

VDIR = Path(__file__).resolve().parent / "vectors"


def vectors():
    sel = os.environ.get("PRISM_VECTORS", "")
    names = sorted(p.stem for p in VDIR.glob("*.json"))
    return [n for n in names if not sel or n in sel.split(",")]


@cocotb.test()
async def golden_vectors(dut):
    await start(dut)
    cfg = cfg_from_env()
    mem = AxiMem(dut)
    gpu = Gpu(dut, mem)
    tr = TraceReader(cfg.num_cores)
    report = []
    for name in vectors():
        model_mem, L, vcfg, doc = load_vector(VDIR / f"{name}.json", regions={0x8000_0000: 8 << 20, 0x0800_0000: 64 << 10})
        # results do not depend on the core count (blocks are independent; the vectors use no coreid)
        vcfg.num_cores = cfg.num_cores
        assert vcfg == cfg, f"{name}: vector config {vcfg} != RTL build {cfg}"
        mem.load_model(Memory({0x8000_0000: 8 << 20, 0x0800_0000: 64 << 10}))
        mem.load_model(model_mem)
        await gpu.init()
        tr.take()
        status, fault, cycles, instret = await gpu.launch(L)
        assert fault is None, f"{name}: RTL fault {fault}"
        bad = check_final(mem.to_model(), doc)
        assert not bad, f"{name}: {len(bad)} final chunks differ, first {bad[0]:#x}"
        assert instret == doc["stats"]["warp_instructions"], f"{name}: INSTRET {instret} != model {doc['stats']}"
        msg = ""
        if doc["trace"]:
            rtl = tr.take()
            ref = model_trace_by_block(doc["trace"])
            assert sorted(rtl) == sorted(ref), f"{name}: blocks run differ"
            for b in ref:
                assert rtl[b] == ref[b], f"{name}: block {b} issue order differs at " \
                    f"{next(i for i, (x, y) in enumerate(zip(rtl[b], ref[b])) if x != y)}"
            msg = f", issue trace equal for {len(ref)} blocks"
        dut._log.info(f"{name}: final memory bit-exact, {instret} warp instr, {cycles} cycles "
                      f"(CPI/core {cycles * cfg.num_cores / max(1, instret):.2f}){msg}")
        report.append(dict(vector=name, cycles=cycles, warp_instructions=instret, grid=[L.grid_x, L.grid_y]))
    out = os.environ.get("PRISM_REPORT")
    if out:
        Path(out).write_text(json.dumps(report, indent=1))
