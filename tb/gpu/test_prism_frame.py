"""(c) The whole 24x16 demo frame of the shader-toolchain thread (examples/scene.py: clear, then
vertex / setup / bin / raster+fragment for a cube, a sphere and a floor = 13 launches) rendered by
cx_prism back to back through the command ring, with no memory reload between launches: only the
host's own uploads (bytes the vector's `init` has that the previous launch's golden result does not)
are written. After every launch the whole SDRAM must equal the golden chain, and at the end the
RGB565 colour buffer is saved as docs/computer/media/prism-frame-24x16.png (plus an 8x nearest-
neighbour enlargement) and must equal the golden model's image pixel for pixel."""
import json
import os
from pathlib import Path

import cocotb
import numpy as np
from PIL import Image

from prismtb import SDRAM, SDRAM_BYTES, AxiMem, Gpu, cfg_from_env, start
from prism.export import load_vector

ROOT = Path(__file__).resolve().parents[2]
VDIR = Path(__file__).resolve().parent / "vectors"
MEDIA = ROOT / "docs/computer/media"
W, H = 24, 16
COLOR = 0x8000_2000      # fgl Context(24, 16): first allocation of the runtime heap (colour buffer)


def to_rgb888(img565):
    """fgl/host.py to_rgb888 of the toolchain (the golden model's PNG conversion), copied verbatim"""
    r = ((img565 >> 11) & 31).astype(np.uint32)
    g = ((img565 >> 5) & 63).astype(np.uint32)
    b = (img565 & 31).astype(np.uint32)
    return np.stack([(r * 255 + 15) // 31, (g * 255 + 31) // 63, (b * 255 + 15) // 31], -1).astype(np.uint8)


@cocotb.test()
async def demo_frame(dut):
    await start(dut)
    cfg = cfg_from_env()
    mem = AxiMem(dut)
    gpu = Gpu(dut, mem)
    await gpu.init()
    sd = mem.regions[[b for b, _ in mem.regions].index(SDRAM)][1]
    gold = np.zeros(SDRAM_BYTES, np.uint8)                 # golden chain
    total_cycles = total_instr = 0
    rows = []
    for p in sorted(VDIR.glob("scene24x16_*.json")):
        _, L, vcfg, doc = load_vector(p, regions={SDRAM: SDRAM_BYTES})
        assert vcfg == cfg
        init = np.zeros(SDRAM_BYTES, np.uint8)
        for c in doc["init"]:
            init[c["base"] - SDRAM:c["base"] - SDRAM + 256] = np.frombuffer(bytes.fromhex(c["hex"]), np.uint8)
        up = np.nonzero(init != gold)[0]                    # host uploads before this launch
        for i in up:
            sd[i] = int(init[i])
        gold[up] = init[up]
        status, fault, cycles, instr = await gpu.launch(L)
        assert fault is None, f"{p.stem}: fault {fault}"
        for c in doc["final"]:
            gold[c["base"] - SDRAM:c["base"] - SDRAM + 256] = np.frombuffer(bytes.fromhex(c["hex"]), np.uint8)
        rtl = np.frombuffer(bytes(sd), np.uint8)
        diff = np.nonzero(rtl != gold)[0]
        assert len(diff) == 0, f"{p.stem}: {len(diff)} bytes differ from the golden chain, first {SDRAM + diff[0]:#x}"
        total_cycles += cycles
        total_instr += instr
        rows.append(dict(launch=p.stem, grid=[L.grid_x, L.grid_y], uploads=int(len(up)), cycles=cycles,
                         warp_instructions=instr))
        dut._log.info(f"{p.stem}: grid {L.grid_x}x{L.grid_y}, {len(up)} uploaded bytes, {cycles} cycles, "
                      f"{instr} warp instr; SDRAM == golden chain")
    fb = np.frombuffer(bytes(sd[COLOR - SDRAM:COLOR - SDRAM + 2 * W * H]), "<u2").reshape(H, W)
    gfb = gold[COLOR - SDRAM:COLOR - SDRAM + 2 * W * H].view("<u2").reshape(H, W)
    img, gimg = to_rgb888(fb), to_rgb888(gfb)
    assert np.array_equal(img, gimg)
    MEDIA.mkdir(parents=True, exist_ok=True)
    out = MEDIA / "prism-frame-24x16.png"
    Image.fromarray(img).save(out)
    Image.fromarray(img).resize((W * 8, H * 8), Image.NEAREST).save(MEDIA / "prism-frame-24x16-x8.png")
    back = np.asarray(Image.open(out).convert("RGB"))
    assert np.array_equal(back, gimg), "saved PNG differs from the golden image"
    dut._log.info(f"frame: {len(rows)} launches, {total_cycles} cycles = {total_cycles * 40e-6:.2f} ms at 25 MHz, "
                  f"{total_instr} warp instr; PNG {out.name} equals the golden model's image")
    rep = os.environ.get("PRISM_REPORT")
    if rep:
        Path(rep).write_text(json.dumps(dict(launches=rows, cycles=total_cycles, warp_instructions=total_instr),
                                        indent=1))
