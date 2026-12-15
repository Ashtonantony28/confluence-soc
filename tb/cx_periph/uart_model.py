"""Pin-level serial line model for the 16550 tests: a reference frame encoder/decoder.

Frame format follows the PC16550D LCR definition: 5..8 data bits LSB first, optional parity
(odd, even, stick), 1 / 1.5 / 2 stop bits. Times are in system clocks; one bit = 16 * divisor.
"""
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge


def parity_bit(data, bits, eps, stick):
    ones = bin(data & ((1 << bits) - 1)).count("1")
    if stick:
        return 0 if eps else 1
    return ones & 1 if eps else 1 - (ones & 1)


def frame(data, lcr, brk=False):
    """List of (level, half_bits) for one character. half_bits lets 1.5 stop bits be exact."""
    bits = 5 + (lcr & 3)
    pen, eps, stick, stb = (lcr >> 3) & 1, (lcr >> 4) & 1, (lcr >> 5) & 1, (lcr >> 2) & 1
    out = [(0, 2)]
    out += [((data >> i) & 1 if not brk else 0, 2) for i in range(bits)]
    if pen:
        out.append((parity_bit(data, bits, eps, stick) if not brk else 0, 2))
    stop = 2 if not stb else (3 if bits == 5 else 4)
    out.append((0 if brk else 1, stop))
    return out


class SerialLine:
    def __init__(self, dut, clk, rx_pin, tx_pin, divisor):
        self.dut, self.clk, self.rx, self.tx, self.div = dut, clk, rx_pin, tx_pin, divisor
        self.rx.value = 1

    @property
    def bit_clocks(self):
        return 16 * self.div

    async def send(self, data, lcr, brk=False, bad_parity=False, bad_stop=False, idle_bits=1):
        f = frame(data, lcr, brk)
        if bad_parity and (lcr >> 3) & 1:
            lvl, hb = f[-2]
            f[-2] = (1 - lvl, hb)
        if bad_stop:
            f[-1] = (0, f[-1][1])
        for lvl, hb in f:
            self.rx.value = lvl
            await ClockCycles(self.clk, hb * self.bit_clocks // 2)
        self.rx.value = 1
        await ClockCycles(self.clk, idle_bits * self.bit_clocks)

    async def recv(self, lcr, timeout_bits=200):
        """Decode one character from the tx pin: returns (data, parity_ok, stop_ok)."""
        bits = 5 + (lcr & 3)
        pen, eps, stick = (lcr >> 3) & 1, (lcr >> 4) & 1, (lcr >> 5) & 1
        n = 0
        while True:
            await RisingEdge(self.clk)
            await ReadOnly()
            if int(self.tx.value) == 0:
                break
            n += 1
            assert n < timeout_bits * self.bit_clocks, "no start bit on TX"
        await ClockCycles(self.clk, self.bit_clocks // 2)
        await ReadOnly()
        assert int(self.tx.value) == 0, "start bit not low at its middle"
        vals = []
        for _ in range(bits + pen + 1):
            await ClockCycles(self.clk, self.bit_clocks)
            await ReadOnly()
            vals.append(int(self.tx.value))
        await RisingEdge(self.clk)          # leave the ReadOnly phase before returning
        data = sum(v << i for i, v in enumerate(vals[:bits]))
        par_ok = (not pen) or vals[bits] == parity_bit(data, bits, eps, stick)
        return data, par_ok, vals[-1] == 1
