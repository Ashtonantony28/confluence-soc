"""Shared cocotb helpers for the CX-1 peripheral tests (tb/cx_periph).

APB and AXI4 bus functional models written for these tests (the repo's SV VIP is UVM-only), plus
clock/reset. Everything is deterministic: tests seed `random` from the cocotb seed.
"""
from __future__ import annotations

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import Lock, ReadOnly, ReadWrite, RisingEdge

CLK_NS = 40  # 25 MHz system clock (ARCHITECTURE.md sec. 2)


async def start(dut, rst="rst_n"):
    """Start the 25 MHz clock and apply a synchronous active-low reset."""
    Clock(dut.clk, CLK_NS, unit="ns").start()
    getattr(dut, rst).value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    getattr(dut, rst).value = 1
    await RisingEdge(dut.clk)


class Apb:
    """APB4 requester. Zero-wait or waited completers; returns (data, pslverr)."""

    def __init__(self, dut, prefix=""):
        self.dut, self.p = dut, prefix
        self.lock = Lock()
        for n in ("psel", "penable", "pwrite", "paddr", "pwdata", "pstrb"):
            self.s(n).value = 0

    def s(self, n):
        return getattr(self.dut, self.p + n)

    async def _xfer(self, addr, write, data=0, strb=0xF):
        async with self.lock:
            self.s("psel").value = 1
            self.s("penable").value = 0
            self.s("pwrite").value = int(write)
            self.s("paddr").value = addr
            self.s("pwdata").value = data if write else 0
            self.s("pstrb").value = strb if write else 0
            await RisingEdge(self.dut.clk)
            self.s("penable").value = 1
            while True:
                await ReadOnly()
                if int(self.s("pready").value):
                    rdata = int(self.s("prdata").value)
                    err = int(self.s("pslverr").value)
                    break
                await RisingEdge(self.dut.clk)
            await RisingEdge(self.dut.clk)
            self.s("psel").value = 0
            self.s("penable").value = 0
            await ReadWrite()          # let the access's register updates settle before returning
            return rdata, err

    async def write(self, addr, data, strb=0xF):
        _, err = await self._xfer(addr, True, data, strb)
        assert not err, f"APB write {addr:#x} PSLVERR"

    async def read(self, addr):
        d, err = await self._xfer(addr, False)
        assert not err, f"APB read {addr:#x} PSLVERR"
        return d

    async def read_err(self, addr):
        return await self._xfer(addr, False)


class Axi4Master:
    """Single-beat AXI4 requester (what a CPU's uncached load/store issues), any DATA width."""

    def __init__(self, dut, prefix="s_", dw=64):
        self.dut, self.p, self.dw = dut, prefix, dw
        self.nb = dw // 8
        self.lock = Lock()
        for n in ("awvalid", "wvalid", "arvalid", "awid", "awaddr", "awlen", "awsize",
                  "awburst", "awprot", "wdata", "wstrb", "wlast", "arid", "araddr", "arlen",
                  "arsize", "arburst", "arprot"):
            self.s(n).value = 0
        self.s("bready").value = 1
        self.s("rready").value = 1

    def s(self, n):
        return getattr(self.dut, self.p + n)

    async def _handshake(self, valid, ready):
        self.s(valid).value = 1
        while True:
            await RisingEdge(self.dut.clk)
            if int(self.s(ready).value):
                break
        self.s(valid).value = 0

    async def write(self, addr, data, size=2):
        """Write `1 << size` bytes at addr (naturally aligned)."""
        async with self.lock:
            nbytes = 1 << size
            lane = addr % self.nb
            strb = ((1 << nbytes) - 1) << lane
            self.s("awaddr").value = addr
            self.s("awlen").value = 0
            self.s("awsize").value = size
            self.s("awburst").value = 1
            self.s("wdata").value = (data & ((1 << (8 * nbytes)) - 1)) << (8 * lane)
            self.s("wstrb").value = strb
            self.s("wlast").value = 1
            await cocotb.triggers.gather(self._handshake("awvalid", "awready"),
                                         self._handshake("wvalid", "wready"))
            while True:
                await ReadOnly()
                if int(self.s("bvalid").value):
                    resp = int(self.s("bresp").value)
                    break
                await RisingEdge(self.dut.clk)
            await RisingEdge(self.dut.clk)
            await ReadWrite()
            return resp

    async def read(self, addr, size=2):
        async with self.lock:
            nbytes = 1 << size
            lane = addr % self.nb
            self.s("araddr").value = addr
            self.s("arlen").value = 0
            self.s("arsize").value = size
            self.s("arburst").value = 1
            await self._handshake("arvalid", "arready")
            while True:
                await ReadOnly()
                if int(self.s("rvalid").value):
                    d = int(self.s("rdata").value)
                    resp = int(self.s("rresp").value)
                    break
                await RisingEdge(self.dut.clk)
            await RisingEdge(self.dut.clk)
            await ReadWrite()
            return (d >> (8 * lane)) & ((1 << (8 * nbytes)) - 1), resp


class AxiReadMemory:
    """AXI4 read-only completer backed by a bytearray (the display engine's framebuffer).

    INCR bursts only (what the display issues); returns SLVERR outside the array. `latency` is
    the AR-to-first-R delay in cycles; `stall_every` inserts one idle cycle every N beats.
    """

    def __init__(self, dut, mem: bytearray, base: int, prefix="m_", dw=64, latency=4, stall_every=0):
        self.dut, self.p, self.dw, self.mem, self.base = dut, prefix, dw, mem, base
        self.nb = dw // 8
        self.latency, self.stall_every = latency, stall_every
        self.s("arready").value = 0
        self.s("rvalid").value = 0
        self.bursts = 0
        cocotb.start_soon(self._run())

    def s(self, n):
        return getattr(self.dut, self.p + n)

    async def _run(self):
        clk = self.dut.clk
        while True:
            self.s("arready").value = 1
            await RisingEdge(clk)
            if not int(self.s("arvalid").value):
                continue
            addr = int(self.s("araddr").value)
            ln = int(self.s("arlen").value) + 1
            arid = int(self.s("arid").value)
            assert (addr // 4096) == ((addr + ln * self.nb - 1) // 4096), "burst crosses 4 KiB"
            self.bursts += 1
            self.s("arready").value = 0
            for _ in range(self.latency):
                await RisingEdge(clk)
            for beat in range(ln):
                a = addr + beat * self.nb - self.base
                ok = 0 <= a and a + self.nb <= len(self.mem)
                self.s("rdata").value = int.from_bytes(self.mem[a:a + self.nb], "little") if ok else 0
                self.s("rresp").value = 0 if ok else 2
                self.s("rid").value = arid
                self.s("rlast").value = int(beat == ln - 1)
                self.s("rvalid").value = 1
                while True:
                    await RisingEdge(clk)
                    if int(self.s("rready").value):
                        break
                self.s("rvalid").value = 0
                if self.stall_every and (beat + 1) % self.stall_every == 0:
                    await RisingEdge(clk)
