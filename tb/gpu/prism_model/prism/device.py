"""Prism device model: the CSR block and command ring of docs/COMMANDS-proposal.md over a Memory.

    dev = PrismDevice(mem); dev.write(RING_BASE, ...); dev.write(RING_TAIL, n); dev.process()

`process()` runs every command between HEAD and TAIL to completion (the model is functional: there is no
cycle timing, CYCLES counts warp steps). The OS emulator (cx1-emu) and the RTL testbench drive the same
offsets; tests/test_device.py pins the behaviour.
"""
import struct

from .memory import GpuFault
from .sim import Config, Launch, run_fast, run_ref

ID, VERSION, CAPS0, CAPS1, CTRL, STATUS, IRQ_EN, IRQ_STATUS = range(0, 0x20, 4)
RING_BASE, RING_SIZE, RING_HEAD, RING_TAIL, FENCE, FAULT_ADDR, FAULT_INFO, FAULT_CTX = range(0x20, 0x40, 4)
CYCLES, INSTRET = 0x40, 0x44

PRSM_ID = 0x5052534D
ISA_VERSION = 0x0001_0000
CMD_NOP, CMD_LAUNCH, CMD_FENCE = 0, 1, 2
CMD_BYTES = 32
IRQ_FENCE, IRQ_FAULT = 1, 2
ST_BUSY, ST_FAULT, ST_EMPTY = 1, 2, 4


def pack_launch(prog_base, entry_pc, grid_x, grid_y, block_dim, arg_base):
    return struct.pack("<8I", CMD_LAUNCH, prog_base, entry_pc, grid_x, grid_y, block_dim, arg_base, 0)


def pack_fence(value, write_addr=0, irq=True):
    return struct.pack("<8I", CMD_FENCE | (0x100 if irq else 0), value, write_addr, 0, 0, 0, 0, 0)


class PrismDevice:
    def __init__(self, mem, cfg=Config(), engine="fast"):
        self.mem, self.cfg = mem, cfg
        self.engine = run_fast if engine == "fast" else run_ref
        self.r = dict.fromkeys(range(0, 0x48, 4), 0)
        self.r[ID], self.r[VERSION] = PRSM_ID, ISA_VERSION
        self.r[CAPS0] = cfg.num_cores | cfg.threads_per_core << 8 | cfg.warps_per_core << 16 | cfg.num_regs << 24
        self.r[CAPS1] = cfg.smem_bytes | int(cfg.atomics) << 16 | (cfg.stack_depth.bit_length() - 1) << 24
        self.r[STATUS] = ST_EMPTY
        self.launches = []   # (Launch, Stats) log for tests/tools

    @property
    def irq(self):
        return bool(self.r[IRQ_STATUS] & self.r[IRQ_EN])

    def read(self, off):
        if off not in self.r:
            return 0
        return self.r[off]

    def write(self, off, value):
        value &= 0xFFFFFFFF
        if off == CTRL:
            if value & 2:
                self.r.update({STATUS: ST_EMPTY, RING_HEAD: 0, RING_TAIL: 0, FAULT_ADDR: 0, FAULT_INFO: 0,
                               FAULT_CTX: 0, IRQ_STATUS: 0})
            self.r[CTRL] = value & 1
        elif off == IRQ_STATUS:
            self.r[IRQ_STATUS] &= ~value
        elif off in (IRQ_EN, RING_BASE, RING_SIZE):
            self.r[off] = value
        elif off == RING_TAIL:
            self.r[RING_TAIL] = value
            self._update_empty()
            if self.r[CTRL] & 1:
                self.process()

    def _update_empty(self):
        e = self.r[RING_HEAD] == self.r[RING_TAIL]
        self.r[STATUS] = (self.r[STATUS] & ~ST_EMPTY) | (ST_EMPTY if e else 0)

    def process(self):
        while self.r[RING_HEAD] != self.r[RING_TAIL] and not self.r[STATUS] & ST_FAULT:
            size = self.r[RING_SIZE]
            addr = self.r[RING_BASE] + self.r[RING_HEAD] % size
            w = struct.unpack("<8I", self.mem.read_bytes(addr, CMD_BYTES))
            self.r[STATUS] |= ST_BUSY
            try:
                self._exec(w)
            except GpuFault as f:
                self.r[STATUS] |= ST_FAULT
                self.r[FAULT_ADDR] = f.addr & 0xFFFFFFFF
                self.r[FAULT_INFO] = f.cause | (f.pc & 0xFFFF) << 16
                self.r[FAULT_CTX] = f.core | f.warp << 8 | (f.block & 0xFFFF) << 16
                self.r[IRQ_STATUS] |= IRQ_FAULT
            self.r[RING_HEAD] = (self.r[RING_HEAD] + CMD_BYTES) % size
            self.r[STATUS] &= ~ST_BUSY
            self._update_empty()

    def _exec(self, w):
        op = w[0] & 0xFF
        if op == CMD_NOP:
            return
        if op == CMD_LAUNCH:
            L = Launch(prog_base=w[1], entry_pc=w[2], grid_x=w[3], grid_y=w[4], block_dim=w[5], arg_base=w[6])
            st = self.engine(self.mem, L, self.cfg)
            self.r[CYCLES] = (self.r[CYCLES] + st.steps) & 0xFFFFFFFF
            self.r[INSTRET] = (self.r[INSTRET] + st.warp_instructions) & 0xFFFFFFFF
            self.launches.append((L, st))
            return
        if op == CMD_FENCE:
            if w[2]:
                self.mem.write(w[2], 4, w[1])
            self.r[FENCE] = w[1]
            if w[0] & 0x100:
                self.r[IRQ_STATUS] |= IRQ_FENCE
            return
        raise GpuFault(7, msg=f"unknown command {op}")
