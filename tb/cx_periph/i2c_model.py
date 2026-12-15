"""Open-drain I2C bus and a 24C02-style EEPROM model for the cx_i2c tests.

I2cBus resolves the wired-AND of the DUT (scl_oe/sda_oe pull low) and the devices, and feeds the
result to scl_i/sda_i in the same time step. Eeprom24 answers at a 7-bit address: a write is
[addr+W][word][data...], a read is [addr+W][word] Sr [addr+R] data... (sequential), with ACK on
its own address only. `stretch` holds SCL low for that many clocks after each ACK bit.
"""
import cocotb
from cocotb.triggers import ClockCycles, First


class I2cBus:
    def __init__(self, dut):
        self.dut = dut
        self.pull_scl, self.pull_sda = set(), set()
        self.devices = []
        self.update()
        cocotb.start_soon(self._run())

    def update(self):
        scl = int(not (int(self.dut.scl_oe.value) or self.pull_scl))
        sda = int(not (int(self.dut.sda_oe.value) or self.pull_sda))
        changed = (scl, sda) != (getattr(self, "scl", 1), getattr(self, "sda", 1))
        self.scl, self.sda = scl, sda
        self.dut.scl_i.value = scl
        self.dut.sda_i.value = sda
        if changed:
            for d in self.devices:
                d.on_lines(scl, sda)

    def drive(self, who, scl_low=None, sda_low=None):
        for s, v in ((self.pull_scl, scl_low), (self.pull_sda, sda_low)):
            if v is True:
                s.add(who)
            elif v is False:
                s.discard(who)
        self.update()

    async def _run(self):
        while True:
            await First(self.dut.scl_oe.value_change, self.dut.sda_oe.value_change)
            self.update()


class Eeprom24:
    def __init__(self, bus, addr7=0x50, size=256, stretch=0):
        self.bus, self.addr7, self.mem = bus, addr7, bytearray(size)
        self.stretch = stretch
        self.state = "idle"
        self.prev = (1, 1)
        self.ptr = 0
        self.log = []
        bus.devices.append(self)

    def on_lines(self, scl, sda):
        pscl, psda = self.prev
        self.prev = (scl, sda)
        if scl and pscl and psda and not sda:          # START / repeated START
            self.state, self.bits, self.sh, self.nbyte = "addr", 0, 0, 0
            self.bus.drive(self, sda_low=False)
            self.log.append("S")
            return
        if scl and pscl and not psda and sda:          # STOP
            self.state = "idle"
            self.bus.drive(self, sda_low=False)
            self.log.append("P")
            return
        if self.state == "idle":
            return
        if scl and not pscl:                            # rising: sample
            if self.state in ("addr", "wdata"):
                self.sh = (self.sh << 1) | sda
                self.bits += 1
            elif self.state == "mack":                  # master ACK/NACK after a read byte
                self.state = "rdata" if sda == 0 else "wait"
        elif not scl and pscl:                          # falling: drive
            if self.state in ("addr", "wdata") and self.bits == 8:
                self._byte(self.sh)
            elif self.state == "ack":
                self.bus.drive(self, sda_low=False)
                if self.stretch:
                    self.bus.drive(self, scl_low=True)
                    cocotb.start_soon(self._release_scl())
                self.state, self.bits, self.sh = self.next_state, 0, 0
                if self.state == "rdata":
                    self._send_bit()
            elif self.state == "nack":
                self.state = "wait"
            elif self.state == "rdata":
                self._send_bit()
            elif self.state == "wait":
                self.bus.drive(self, sda_low=False)

    async def _release_scl(self):
        await ClockCycles(self.bus.dut.clk, self.stretch)
        self.bus.drive(self, scl_low=False)

    def _byte(self, b):
        if self.state == "addr":
            if b >> 1 != self.addr7:
                self.state = "nack"
                return
            self.next_state = "rdata" if b & 1 else "wdata"
            self.nbyte = 0
            self.log.append(f"A{b:02x}")
        else:
            if self.nbyte == 0:
                self.ptr = b
            else:
                self.mem[self.ptr % len(self.mem)] = b
                self.ptr += 1
            self.nbyte += 1
            self.next_state = "wdata"
            self.log.append(f"W{b:02x}")
        self.bus.drive(self, sda_low=True)              # ACK
        self.state = "ack"

    def _send_bit(self):
        if self.bits == 0:
            self.cur = self.mem[self.ptr % len(self.mem)]
        if self.bits == 8:                              # release for the master's ACK
            self.bus.drive(self, sda_low=False)
            self.ptr += 1
            self.bits = 0
            self.state = "mack"
            return
        self.bus.drive(self, sda_low=not ((self.cur >> (7 - self.bits)) & 1))
        self.bits += 1
