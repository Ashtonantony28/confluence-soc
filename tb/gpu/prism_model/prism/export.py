"""Export golden-model launches as RTL test vectors (for the chip thread's cocotb Prism tests).

A vector is one JSON file:
    {"cfg": Config fields, "launch": Launch fields,
     "init": [{"base": addr, "hex": "..."}],      # every non-zero 256-byte chunk of memory before the launch
     "final": [{"base": addr, "hex": "..."}],     # every chunk that differs after it (new contents)
     "trace": [[block, warp, pc], ...]           # issue order of run_ref, optional, for lockstep debug
     "stats": {...}}
The RTL test loads `init`, runs the launch (direct launch or a LAUNCH command) and compares `final`.
Warp issue order can differ in the RTL; results must not (kernels are race-free).
"""
import json
from dataclasses import asdict

import numpy as np

from .sim import run_ref

CHUNK = 256


def _chunks(mem, ref=None):
    out = []
    for i, (base, arr) in enumerate(mem.regions):
        a = arr.reshape(-1, CHUNK) if len(arr) % CHUNK == 0 else arr
        if ref is None:
            idx = np.nonzero(a.any(axis=1))[0]
        else:
            idx = np.nonzero((a != ref.regions[i][1].reshape(-1, CHUNK)).any(axis=1))[0]
        for j in idx:
            out.append({"base": base + int(j) * CHUNK, "hex": a[j].tobytes().hex()})
    return out


def export_launch(path, mem, launch, cfg, trace=True):
    before = mem.copy()
    tr = [] if trace else None
    st = run_ref(mem, launch, cfg, trace=tr)
    doc = {"cfg": asdict(cfg), "launch": asdict(launch), "init": _chunks(before), "final": _chunks(mem, before),
           "stats": {"warp_instructions": st.warp_instructions, "thread_instructions": st.thread_instructions},
           "trace": tr or []}
    with open(path, "w") as f:
        json.dump(doc, f, separators=(",", ":"))
    return st


def load_vector(path, regions=None):
    """-> (Memory with init applied, Launch, Config, doc)"""
    from .memory import Memory
    from .sim import Config, Launch
    doc = json.load(open(path))
    cfg, L = Config(**doc["cfg"]), Launch(**doc["launch"])
    mem = Memory(regions)
    for c in doc["init"]:
        mem.write_bytes(c["base"], bytes.fromhex(c["hex"]))
    return mem, L, cfg, doc


def check_final(mem, doc):
    """compare memory after a run with the vector's expected chunks; -> list of mismatching chunk bases"""
    return [c["base"] for c in doc["final"] if mem.read_bytes(c["base"], CHUNK) != bytes.fromhex(c["hex"])]
