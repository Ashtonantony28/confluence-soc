"""Byte-addressed little-endian memory made of RAM regions (SDRAM, on-chip SRAM). Shared by both models."""
import numpy as np

from .isa import FAULT_BUS, FAULT_MISALIGNED

SDRAM_BASE = 0x8000_0000
SRAM_BASE = 0x0800_0000


class GpuFault(Exception):
    def __init__(self, cause, pc=0, addr=0, core=0, warp=0, block=0, msg=""):
        super().__init__(f"GPU fault cause={cause} pc={pc} addr=0x{addr:08x} {msg}")
        self.cause, self.pc, self.addr, self.core, self.warp, self.block = cause, pc, addr, core, warp, block


class Memory:
    def __init__(self, regions=None):
        """regions: {base: size}. Default: 16 MiB of SDRAM at 0x8000_0000 and 64 KiB SRAM (sim may be smaller
        than the 128 MiB contract; SPEC sec. 4 allows larger or smaller simulation memories for tests)."""
        regions = regions or {SDRAM_BASE: 16 << 20, SRAM_BASE: 64 << 10}
        self.regions = sorted((b, np.zeros(s, dtype=np.uint8)) for b, s in regions.items())

    def _find(self, addr, size):
        for base, arr in self.regions:
            if base <= addr and addr + size <= base + len(arr):
                return arr, addr - base
        return None, 0

    def check(self, addr, size, pc=0):
        if addr % size:
            raise GpuFault(FAULT_MISALIGNED, pc, addr)
        arr, off = self._find(addr, size)
        if arr is None:
            raise GpuFault(FAULT_BUS, pc, addr)
        return arr, off

    def read(self, addr, size, pc=0):
        arr, off = self.check(addr, size, pc)
        return int.from_bytes(arr[off:off + size].tobytes(), "little")

    def write(self, addr, size, value, pc=0):
        arr, off = self.check(addr, size, pc)
        arr[off:off + size] = np.frombuffer((value & ((1 << 8 * size) - 1)).to_bytes(size, "little"), np.uint8)

    # bulk helpers for hosts and tests
    def write_bytes(self, addr, data):
        arr, off = self._find(addr, max(1, len(data)))
        if arr is None:
            raise GpuFault(FAULT_BUS, 0, addr)
        arr[off:off + len(data)] = np.frombuffer(bytes(data), np.uint8)

    def read_bytes(self, addr, n):
        arr, off = self._find(addr, max(1, n))
        if arr is None:
            raise GpuFault(FAULT_BUS, 0, addr)
        return arr[off:off + n].tobytes()

    def write_words(self, addr, words):
        self.write_bytes(addr, np.asarray(words, dtype=np.int64).astype(np.uint32).astype("<u4").tobytes())

    def read_words(self, addr, n, dtype="<u4"):
        return np.frombuffer(self.read_bytes(addr, 4 * n), dtype=dtype).copy()

    def copy(self):
        m = Memory.__new__(Memory)
        m.regions = [(b, a.copy()) for b, a in self.regions]
        return m

    def equal(self, other):
        return all(b1 == b2 and np.array_equal(a1, a2) for (b1, a1), (b2, a2) in zip(self.regions, other.regions))

    # vector access for the fast model: addrs is an int64 array; returns (region index per lane, offsets)
    def locate(self, addrs, size):
        idx = np.full(len(addrs), -1, dtype=np.int64)
        off = np.zeros(len(addrs), dtype=np.int64)
        for i, (base, arr) in enumerate(self.regions):
            hit = (addrs >= base) & (addrs + size <= base + len(arr))
            idx[hit] = i
            off[hit] = addrs[hit] - base
        return idx, off
