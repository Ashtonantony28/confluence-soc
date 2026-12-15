"""cocotb helpers for the Prism GPU tests (tb/gpu, ADR 0009).

* `AxiMem`     AXI4 slave memory model in Python (the RTL's only memory): byte regions like the golden
               model's `Memory` (SDRAM 0x8000_0000, SRAM 0x0800_0000), DECERR outside them, INCR bursts,
               configurable read/write latency. Idle periods cost no Python work (it sleeps on AR/AW valid).
* `AxiLite`    AXI4-Lite requester for the CSRs.
* `Gpu`        driver: soft reset, ring setup, LAUNCH / FENCE commands through the ring (COMMANDS.md),
               wait for the fence IRQ, read the fault registers.
* `model_run`  the pinned golden model (tb/gpu/prism_model, prism/sim.py run_ref) on a copy of memory.

Ring and fence word live in the on-chip SRAM window so they never collide with kernel data in SDRAM.
"""
from __future__ import annotations

import os
import struct
import sys
from pathlib import Path

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import First, ReadOnly, RisingEdge, Timer, with_timeout

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "prism_model"))
from prism.memory import Memory, GpuFault  # noqa: E402
from prism.sim import Config, Launch, run_ref  # noqa: E402

CLK_NS = 40                                   # 25 MHz (ARCHITECTURE.md sec. 2)
SDRAM, SDRAM_BYTES = 0x8000_0000, 8 << 20
SRAM, SRAM_BYTES = 0x0800_0000, 64 << 10
REGIONS = {SDRAM: SDRAM_BYTES, SRAM: SRAM_BYTES}
RING, RING_SIZE = SRAM, 4096
FENCE_ADDR = SRAM + 0x8000

# CSR offsets (COMMANDS.md)
ID, VERSION, CAPS0, CAPS1, CTRL, STATUS, IRQ_EN, IRQ_STATUS = range(0, 0x20, 4)
RING_BASE, RING_SIZE_R, RING_HEAD, RING_TAIL, FENCE, FAULT_ADDR, FAULT_INFO, FAULT_CTX = range(0x20, 0x40, 4)
CYCLES, INSTRET = 0x40, 0x44
OKAY, SLVERR, DECERR = 0, 2, 3


def cfg_from_env() -> Config:
    """The RTL build's parameters (run.py passes them in the environment)."""
    e = os.environ
    return Config(num_cores=int(e.get("PRISM_CORES", 4)), threads_per_core=int(e.get("PRISM_THREADS", 8)),
                  warps_per_core=int(e.get("PRISM_WARPS", 2)), num_regs=32,
                  smem_bytes=int(e.get("PRISM_SMEM", 1024)), stack_depth=int(e.get("PRISM_STACK", 16)),
                  atomics=True)


async def start(dut):
    Clock(dut.clk, CLK_NS, unit="ns").start()
    dut.rst_n.value = 0
    for n in ("s_axil_awvalid", "s_axil_wvalid", "s_axil_bready", "s_axil_arvalid", "s_axil_rready"):
        getattr(dut, n).value = 0
    dut.s_axil_awprot.value = 0
    dut.s_axil_arprot.value = 0
    dut.s_axil_wstrb.value = 0xF
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


class AxiMem:
    def __init__(self, dut, regions=None, rlat=6, wlat=4, prefix="m_axi_"):
        self.dut, self.p = dut, prefix
        self.regions = sorted((b, bytearray(s)) for b, s in (regions or REGIONS).items())
        self.rlat, self.wlat = rlat, wlat
        self.reads = self.writes = 0
        self.beats_r = 0
        for n, v in (("arready", 0), ("rvalid", 0), ("awready", 0), ("wready", 0), ("bvalid", 0),
                     ("rlast", 0), ("rresp", 0), ("bresp", 0), ("rid", 0), ("bid", 0), ("rdata", 0)):
            self.s(n).value = v
        cocotb.start_soon(self._run())

    def s(self, n):
        return getattr(self.dut, self.p + n)

    # ---- backdoor
    def _find(self, addr, n):
        for base, arr in self.regions:
            if base <= addr and addr + n <= base + len(arr):
                return arr, addr - base
        return None, 0

    def write_bytes(self, addr, data):
        arr, off = self._find(addr, len(data))
        assert arr is not None, f"backdoor write outside memory {addr:#x}"
        arr[off:off + len(data)] = data

    def read_bytes(self, addr, n):
        arr, off = self._find(addr, n)
        assert arr is not None, f"backdoor read outside memory {addr:#x}"
        return bytes(arr[off:off + n])

    def to_model(self) -> Memory:
        m = Memory(dict((b, len(a)) for b, a in self.regions))
        for (b, a), (b2, arr) in zip(self.regions, m.regions):
            arr[:] = np.frombuffer(bytes(a), np.uint8)
        return m

    def load_model(self, m: Memory):
        for (b, a), (b2, arr) in zip(self.regions, m.regions):
            assert b == b2 and len(a) == len(arr)
            a[:] = arr.tobytes()

    # ---- AXI slave
    async def _run(self):
        clk = self.dut.clk
        rd = None          # [addr, beats_left, wait, beat_index]
        aw = w = None
        bwait = None       # cycles until bvalid, then 'B' while waiting for bready
        bresp = OKAY
        while True:
            # outputs for this cycle
            self.s("arready").value = int(rd is None)
            self.s("awready").value = int(aw is None and bwait is None)
            self.s("wready").value = int(w is None and bwait is None)
            rv = rd is not None and rd[2] == 0
            if rv:
                a = rd[0] + 8 * rd[3]
                arr, off = self._find(a, 8)
                self.s("rdata").value = int.from_bytes(arr[off:off + 8], "little") if arr is not None else 0
                self.s("rresp").value = OKAY if arr is not None else DECERR
                self.s("rlast").value = int(rd[1] == 1)
            self.s("rvalid").value = int(rv)
            bv = bwait == 0
            self.s("bvalid").value = int(bv)
            self.s("bresp").value = bresp
            await ReadOnly()
            arv, awv, wv = int(self.s("arvalid").value), int(self.s("awvalid").value), int(self.s("wvalid").value)
            if rd is None and arv:
                addr, ln = int(self.s("araddr").value), int(self.s("arlen").value) + 1
                assert int(self.s("arburst").value) == 1 and int(self.s("arsize").value) == 3
                assert addr % 8 == 0 and (addr // 4096) == ((addr + 8 * ln - 1) // 4096), f"bad AR {addr:#x}"
                rd = [addr, ln, self.rlat, 0]
                self.reads += 1
            elif rd is not None:
                if rd[2] > 0:
                    rd[2] -= 1
                elif int(self.s("rready").value):
                    self.beats_r += 1
                    rd[3] += 1
                    rd[1] -= 1
                    if rd[1] == 0:
                        rd = None
            if aw is None and bwait is None and awv:
                aw = (int(self.s("awaddr").value), int(self.s("awlen").value))
                assert aw[1] == 0 and int(self.s("awsize").value) == 3
            if w is None and bwait is None and wv:
                w = (int(self.s("wdata").value), int(self.s("wstrb").value), int(self.s("wlast").value))
                assert w[2] == 1
            if bwait is None and aw is not None and w is not None:
                arr, off = self._find(aw[0], 8)
                if arr is not None:
                    for k in range(8):
                        if w[1] >> k & 1:
                            arr[off + k] = (w[0] >> (8 * k)) & 0xFF
                bresp = OKAY if arr is not None else DECERR
                self.writes += 1
                bwait, aw, w = self.wlat, None, None
            elif bwait is not None:
                if bwait > 0:
                    bwait -= 1
                elif int(self.s("bready").value):
                    bwait = None
            idle = rd is None and bwait is None and aw is None and w is None
            if idle and not arv and not awv and not wv:
                await First(RisingEdge(self.s("arvalid")), RisingEdge(self.s("awvalid")))
            else:
                await RisingEdge(clk)


class AxiLite:
    def __init__(self, dut):
        self.dut = dut

    async def write(self, addr, data, expect=OKAY):
        d = self.dut
        await RisingEdge(d.clk)
        d.s_axil_awaddr.value = addr
        d.s_axil_wdata.value = data & 0xFFFFFFFF
        d.s_axil_wstrb.value = 0xF
        d.s_axil_awvalid.value = 1
        d.s_axil_wvalid.value = 1
        d.s_axil_bready.value = 1
        aw = wv = False
        while True:
            await ReadOnly()
            aw = aw or int(d.s_axil_awready.value)
            wv = wv or int(d.s_axil_wready.value)
            b = int(d.s_axil_bvalid.value)
            resp = int(d.s_axil_bresp.value)
            await RisingEdge(d.clk)
            if aw:
                d.s_axil_awvalid.value = 0
            if wv:
                d.s_axil_wvalid.value = 0
            if b:
                break
        d.s_axil_bready.value = 0
        assert resp == expect, f"CSR write {addr:#x}: resp {resp}"

    async def read(self, addr, expect=OKAY):
        d = self.dut
        await RisingEdge(d.clk)
        d.s_axil_araddr.value = addr
        d.s_axil_arvalid.value = 1
        d.s_axil_rready.value = 1
        ar = False
        while True:
            await ReadOnly()
            ar = ar or int(d.s_axil_arready.value)
            r = int(d.s_axil_rvalid.value)
            data, resp = int(d.s_axil_rdata.value), int(d.s_axil_rresp.value)
            await RisingEdge(d.clk)
            if ar:
                d.s_axil_arvalid.value = 0
            if r:
                break
        d.s_axil_rready.value = 0
        assert resp == expect, f"CSR read {addr:#x}: resp {resp}"
        return data


def pack_launch(L: Launch):
    return struct.pack("<8I", 1, L.prog_base, L.entry_pc, L.grid_x, L.grid_y, L.block_dim, L.arg_base, 0)


def pack_fence(value, write_addr=0, irq=True):
    return struct.pack("<8I", 2 | (0x100 if irq else 0), value, write_addr, 0, 0, 0, 0, 0)


class Gpu:
    """Drives cx_prism through its CSRs and ring exactly as a driver would (COMMANDS.md)."""

    def __init__(self, dut, mem: AxiMem):
        self.dut, self.mem, self.csr = dut, mem, AxiLite(dut)
        self.tail = 0
        self.fence_no = 0

    async def init(self):
        assert await self.csr.read(ID) == 0x5052534D
        await self.csr.write(CTRL, 2)                     # soft reset
        await self.csr.write(RING_BASE, RING)
        await self.csr.write(RING_SIZE_R, RING_SIZE)
        await self.csr.write(IRQ_EN, 3)
        await self.csr.write(CTRL, 1)
        self.tail = 0

    async def submit(self, *cmds):
        for c in cmds:
            self.mem.write_bytes(RING + self.tail, c)
            self.tail = (self.tail + 32) % RING_SIZE
        await self.csr.write(RING_TAIL, self.tail)

    async def wait_irq(self, timeout_us):
        if not int(self.dut.irq.value):
            await with_timeout(RisingEdge(self.dut.irq), timeout_us, "us")
        st = await self.csr.read(IRQ_STATUS)
        await self.csr.write(IRQ_STATUS, st)
        return st

    async def launch(self, L: Launch, timeout_us=2_000_000):
        """LAUNCH + FENCE(irq): returns (status, fault dict or None, cycles, instret)."""
        self.fence_no += 1
        c0, i0 = await self.csr.read(CYCLES), await self.csr.read(INSTRET)
        await self.submit(pack_launch(L), pack_fence(self.fence_no, FENCE_ADDR, irq=True))
        st = await self.wait_irq(timeout_us)
        status = await self.csr.read(STATUS)
        c1, i1 = await self.csr.read(CYCLES), await self.csr.read(INSTRET)
        fault = None
        if status & 2:
            info = await self.csr.read(FAULT_INFO)
            ctx = await self.csr.read(FAULT_CTX)
            fault = dict(cause=info & 0xFF, pc=info >> 16, addr=await self.csr.read(FAULT_ADDR),
                         core=ctx & 0xFF, warp=(ctx >> 8) & 0xFF, block=ctx >> 16, irq=st)
            await Timer(1, "us")
        else:
            assert st & 1, f"no fence IRQ (IRQ_STATUS={st:#x})"
            assert await self.csr.read(FENCE) == self.fence_no
            assert int.from_bytes(self.mem.read_bytes(FENCE_ADDR, 4), "little") == self.fence_no
        return status, fault, c1 - c0, i1 - i0

    async def recover(self):
        """after a fault: soft reset and re-arm the ring"""
        await self.init()


def model_run(mem: Memory, L: Launch, cfg: Config, trace=None):
    """golden model on `mem` (modified in place); -> (fault dict or None, stats)"""
    try:
        st = run_ref(mem, L, cfg, trace=trace)
        return None, st
    except GpuFault as f:
        return dict(cause=f.cause, pc=f.pc & 0xFFFF, addr=f.addr & 0xFFFFFFFF, core=f.core, warp=f.warp,
                    block=f.block & 0xFFFF), None


class TraceReader:
    """per-block issue sequences recorded by the RTL (PRISM_TRACE builds): new lines since the last call"""

    def __init__(self, cores, path="."):
        self.files = [Path(path) / f"prism_trace_core{c}.txt" for c in range(cores)]
        self.pos = [0] * cores

    def take(self):
        out = {}
        for i, p in enumerate(self.files):
            if not p.exists():
                continue
            lines = p.read_text().split("\n")[:-1]
            for line in lines[self.pos[i]:]:
                b, w, pc = map(int, line.split())
                out.setdefault(b, []).append((w, pc))
            self.pos[i] = len(lines)
        return out


def model_trace_by_block(trace):
    out = {}
    for b, w, pc in trace:
        out.setdefault(b, []).append((w, pc))
    return out


PROG = SDRAM                       # program at the start of SDRAM
ARGS = SDRAM + 0x1_0000            # argument buffer
DATA = SDRAM + 0x2_0000            # data buffers


class Bench:
    """One cx_prism + Python memory + driver; `check` runs a launch on the RTL and on the golden model
    from the same memory image and requires identical SDRAM and identical fault reports."""

    def __init__(self, dut):
        self.dut = dut
        self.cfg = cfg_from_env()
        self.mem = AxiMem(dut)
        self.gpu = Gpu(dut, self.mem)
        self.cases = 0
        self.timeout_us = 40_000          # 1 M cycles per launch

    async def init(self):
        await self.gpu.init()

    async def check(self, words, L: Launch, setup=None, name="", compare_mem=True, fault_fields=None,
                    expect_cause=None, sdram_cmp=None):
        from prism.asm import assemble
        if isinstance(words, str):
            words = assemble(words)
        m = Memory(dict(REGIONS))
        m.write_words(L.prog_base, words)
        if setup:
            setup(m)
        self.mem.load_model(m)
        tag = name or f"case{self.cases}"
        self.dut._log.debug(f"case {tag}")
        status, rfault, cycles, instr = await self.gpu.launch(L, timeout_us=self.timeout_us)
        mfault, mst = model_run(m, L, self.cfg)
        self.cases += 1
        if mfault or rfault:
            assert mfault and rfault, f"{tag}: model fault {mfault} vs RTL fault {rfault}"
            keys = fault_fields or ("cause", "pc", "addr", "warp", "block", "core")
            for k in keys:
                assert mfault[k] == rfault[k], f"{tag}: fault {k}: model {mfault} RTL {rfault}"
            if expect_cause is not None:
                assert rfault["cause"] == expect_cause, f"{tag}: expected cause {expect_cause}, {rfault}"
            await self.gpu.recover()
        else:
            assert expect_cause is None, f"{tag}: expected fault {expect_cause}, none"
            assert instr == mst.warp_instructions, f"{tag}: INSTRET {instr} != model {mst.warp_instructions}"
        if compare_mem:
            rtl = self.mem.to_model()
            (b, a_r), (b2, a_m) = rtl.regions[1], m.regions[1]
            assert b == SDRAM and b2 == SDRAM
            if sdram_cmp is not None:
                a_r, a_m = sdram_cmp(a_r), sdram_cmp(a_m)
            d = np.nonzero(a_r != a_m)[0]
            assert len(d) == 0, f"{tag}: {len(d)} SDRAM bytes differ from the model, first {SDRAM + int(d[0]):#x} " \
                f"rtl {int(a_r[d[0]]):#x} model {int(a_m[d[0]]):#x}"
        return rfault, cycles, instr
