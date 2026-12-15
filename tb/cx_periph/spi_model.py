"""Pin-level SPI device models for the cx_spi tests.

SpiDevice is event-driven on SCK/CS edges (it reacts in the same time step, so it keeps up with
the fastest divisor). `responder(rx_byte_list) -> next tx byte` decides full-duplex output.
SpiFlash answers like a 25-series NOR flash: 0x9F JEDEC ID, 0x03 READ with a 24-bit address,
0x05 status; SD-card-style idle bytes (0xFF) otherwise.
"""
import cocotb
from cocotb.triggers import Edge, First


class SpiDevice:
    def __init__(self, dut, cs_index=0, mode=0, bits=8, lsb_first=False, responder=None):
        self.dut, self.cs, self.bits, self.lsb = dut, cs_index, bits, lsb_first
        self.cpol, self.cpha = (mode >> 1) & 1, mode & 1
        self.responder = responder or (lambda rx: 0xFF)
        self.frames = []        # list of transactions (CS low periods), each a list of bytes
        self.cs_falls = 0
        dut.miso.value = 0
        self.active = True
        cocotb.start_soon(self._run())

    def stop(self):
        self.active = False

    def _bit(self, byte, k):
        return (byte >> (k if self.lsb else self.bits - 1 - k)) & 1

    def _selected(self):
        return ((int(self.dut.cs_n.value) >> self.cs) & 1) == 0

    async def _run(self):
        dut = self.dut
        sel = False
        sck_prev = int(dut.sck.value)
        while True:
            await First(dut.sck.value_change, dut.cs_n.value_change)
            if not self.active:
                return
            now_sel = self._selected()
            sck = int(dut.sck.value)
            if now_sel and not sel:                       # CS asserted
                self.cs_falls += 1
                self.cur, self.rx, self.k = [], 0, 0
                self.frames.append(self.cur)
                self.out = self.responder(self.cur)
                if not self.cpha:
                    dut.miso.value = self._bit(self.out, 0)
            sel = now_sel
            if sel and sck != sck_prev:
                leading = sck != self.cpol
                sample = leading != bool(self.cpha)
                if sample:
                    self.rx |= int(dut.mosi.value) << (self.k if self.lsb else self.bits - 1 - self.k)
                    if self.cpha:                      # mode 1/3: the bit ends here
                        self._advance()
                else:
                    if self.cpha:
                        dut.miso.value = self._bit(self.out, self.k)
                    else:
                        self._advance()
                        dut.miso.value = self._bit(self.out, self.k)
            sck_prev = sck

    def _advance(self):
        self.k += 1
        if self.k == self.bits:
            self.cur.append(self.rx)
            self.rx, self.k = 0, 0
            self.out = self.responder(self.cur)


class SpiFlash:
    JEDEC = [0xEF, 0x40, 0x18]

    def __init__(self, mem: bytes):
        self.mem = mem

    def __call__(self, rx):
        if not rx:
            return 0xFF
        cmd, n = rx[0], len(rx)
        if cmd == 0x9F and 1 <= n <= 3:
            return self.JEDEC[n - 1]
        if cmd == 0x05:
            return 0x00
        if cmd == 0x03 and n >= 4:
            addr = (rx[1] << 16) | (rx[2] << 8) | rx[3]
            return self.mem[(addr + n - 4) % len(self.mem)]
        return 0xFF
