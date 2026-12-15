# CX-1 peripherals

The I/O blocks of CX-1 (ARCHITECTURE.md sec. 2-3, 7) and the subsystem that wraps them. Every
block copies the register map of hardware that Linux already drives, so a standard RISC-V kernel
needs only [`cx1-periph.dtsi`](cx1-periph.dtsi). Decisions: [ADR 0008](../adr/0008-cx1-peripherals.md).
RTL: `rtl/periph/`, constants: `rtl/pkg/cx_periph_pkg.sv`, tests: `tb/cx_periph/`.
Everything is **RTL simulation (Verilator 5.054 + cocotb 2.1.0), not silicon**.

Verify: `make lint && make regs-check && make test-periph && make mutate-periph`

## 1. Subsystem (`cx_periph_subsystem`)

```
AXI4 slave --axi2axil--> AXI-Lite --axil2apb--> APB --cx_apb_decoder--+-- cx_clint      0x0200_0000
(DW=64 default, full                                                   +-- cx_plic       0x0C00_0000
 32-bit addresses)                                                     +-- cx_uart16550 x2, cx_spi x3,
                                                                       |   cx_i2c, cx_gpio, cx_sys_ctrl,
cx_display ----- AXI4 read master (m_disp_*) -----> SDRAM              +-- cx_display CSRs, cx_hart1_ctl
```

Crossbar entry: last slave port, `S_BASE 0x0000_0000`, `S_MASK 0xE000_0000` (confluence_xbar
decodes first match first, so the ROM, SRAM, L2-control, GPU and NPU ports must come earlier).
Addresses in that window that no block owns (e.g. 0x1006_0000) answer SLVERR.

| Port group | Signals |
|---|---|
| Clock/reset | `clk` (25 MHz), `rst_n` (synchronous, active low) |
| AXI4 slave | `s_aw*/s_w*/s_b*/s_ar*/s_r*`, params `DW` (64), `IDW` (6); single beats and bursts |
| Display master | `m_disp_ar*`, `m_disp_r*` (read only; tie the crossbar's write channels idle), params `DISP_DW` (64), `DISP_IDW` (4) |
| To harts | `msip[1:0]`, `mtip[1:0]`, `mtime[63:0]` (for the `time` CSR), `hart0_meip`, `hart0_seip`, `hart1_meip`, `hart1_mbox_irq`, `hart1_run`, `hart1_start_pc[63:0]` |
| On-chip IRQ in | `irq_gpu` (source 9), `irq_npu` (10): level, synchronous; `dma_err[1:0]` (GPU, NPU bus-error pulses -> sys_ctrl DMA_ERR -> source 15) |
| Config | `hw_cfg[15:0]`: value of sys_ctrl HW_CFG (tied by the chip top) |
| Observation | `irq_src[31:0]` (PLIC source vector, bit s = source s) |
| Finisher | `test_pass`, `test_fail`, `test_code[15:0]`, `test_reset` (one-cycle pulses) |
| Pins | see sec. 4 |

PLIC sources: 1 UART0, 2 UART1, 3 SPI0, 4 SPI1, 5 SPI2, 6 I2C0, 7 GPIO pin 0, 8 display vsync,
9 GPU, 10 NPU, 11 hart 1 mailbox, 12 USB INT#, 13 Ethernet INT#, 14 I2S FIFO low, 15 DMA master
bus error (sys_ctrl DMA_ERR), **16-30 GPIO pins 1-15** (Ferrite SPEC v0.4; ADR 0008, 0010), 31 free. PLIC contexts: 0 hart 0 M, 1 hart 0 S, 2 hart 1 M.

## 2. Blocks

Side-effecting reads are marked **(pop)** / **(claim)**: never read these speculatively, from a
debugger, or with a read-modify-write.

### CLINT (`cx_clint`, 0x0200_0000, 64 KiB) - `riscv,clint0` / `sifive,clint0`
Source: SiFive FU540-C000 Manual v1p4 ch. 9; Linux `drivers/clocksource/timer-clint.c`.
| Offset | Register |
|---|---|
| 0x0000 + 4h | msip[h] (bit 0), h = 0, 1 |
| 0x4000 + 8h | mtimecmp[h], 64 bit (reset all ones) |
| 0xBFF8 | mtime, 64 bit, +1 per 25 MHz clock, writable |

A 64-bit access is split into two 32-bit words (low first); reading the low word of mtime
snapshots the high word for the read that follows, so 64-bit reads are never torn.
DT: `interrupts-extended = <&cpu0_intc 3 &cpu0_intc 7 &cpu1_intc 3 &cpu1_intc 7>`.

### PLIC (`cx_plic`, 0x0C00_0000, 64 MiB) - `sifive,plic-1.0.0`
Source: FU540-C000 Manual ch. 10; RISC-V PLIC spec v1.0.0; Linux `drivers/irqchip/irq-sifive-plic.c`.
| Offset | Register |
|---|---|
| 0x000000 + 4s | priority[s], s = 1..31, 3 bits (0 = never) |
| 0x001000 | pending[31:0] (read only) |
| 0x002000 + 0x80c | enable[c][31:0], c = 0..2 |
| 0x200000 + 0x1000c | threshold[c] |
| 0x200004 + 0x1000c | claim (read, **claim**) / complete (write source ID) |

Level-triggered gateways: a source pends once and re-pends only after its completion. Claim
picks the highest priority (lowest ID on ties) among pending and enabled sources with priority
> 0; the threshold masks only eip. A completion of a source not enabled in that context is
ignored. DT: `riscv,ndev = <31>`, `interrupts-extended = <&cpu0_intc 11 &cpu0_intc 9 &cpu1_intc 11>`.

### UART x2 (`cx_uart16550`, 0x1000_0000 / 0x1000_1000) - `ns16550a`
Source: TI PC16550D datasheet (SNLS378C); Linux `include/uapi/linux/serial_reg.h`.
**reg-shift = 2, reg-io-width = 4** (byte accesses at those offsets also work).
| Offset | DLAB=0 read | DLAB=0 write | DLAB=1 |
|---|---|---|---|
| 0x00 | RBR **(pop)** | THR | DLL |
| 0x04 | IER | IER | DLM |
| 0x08 | IIR (**acks THRE**) | FCR | IIR / FCR |
| 0x0C | LCR | LCR | |
| 0x10 | MCR (loopback bit 4) | | |
| 0x14 | LSR (**clears OE/PE/FE/BI**) | | |
| 0x18 | MSR (**clears deltas**) | | |
| 0x1C | SCR | | |

16-byte TX and RX FIFOs (FCR[0]), RX trigger 1/4/8/14, character timeout (IIR 0x0C) after 4
character times, THRE, RDA, RLS and modem-status interrupts, loopback, 5-8 data bits, none/odd/
even/stick parity, 1/1.5/2 stop bits, break. Baud = 25 MHz / (16 x divisor): 115200 Bd is divisor
14 = 111 607 Bd (-3.1 %, inside the ~4 % 8N1 budget; 57600 Bd is -3.1 % too, 38400 is +1.7 %).
DT: `clock-frequency = <25000000>`, `interrupts = <1>` / `<2>`.

### SPI x3 (`cx_spi`, 0x1001_0000 / 0x1001_1000 / 0x1001_2000) - `sifive,spi0`
Source: FU540-C000 Manual ch. 19; Linux `drivers/spi/spi-sifive.c`.
| Offset | Register | Offset | Register |
|---|---|---|---|
| 0x00 | sckdiv[11:0] (reset 3), f_sck = 25 MHz / (2(div+1)) | 0x40 | fmt: proto[1:0] (reads 0), endian 2, dir 3, len[19:16] (reset 8) |
| 0x04 | sckmode: pha 0, pol 1 | 0x48 | txdata (write pushes; read: full bit 31) |
| 0x10 | csid | 0x4C | rxdata **(pop)**: empty bit 31, data[7:0] |
| 0x14 | csdef (NCS bits, reset ones) | 0x50 / 0x54 | txmark / rxmark [2:0] |
| 0x18 | csmode: 0 AUTO, 2 HOLD, 3 OFF | 0x60 / 0x64 | fctrl (stored, no XIP) / ffmt (reads 0) |
| 0x28 | delay0: cssck[7:0], sckcs[23:16] | 0x70 | ie: txwm 0, rxwm 1 |
| 0x2C | delay1: intercs[7:0], interxfr[23:16] | 0x74 | ip: txwm = tx count < txmark, rxwm = rx count > rxmark |

8-entry FIFOs, single-lane SPI modes 0-3, MSB/LSB first, 1-8 bit frames. SPI0 and SPI1 have one
chip select, SPI2 two (CS0 MAX3421E, CS1 W5500). DT: `sifive,fifo-depth = <8>`,
`sifive,max-bits-per-word = <8>`, `clocks = <&sysclk>`, max SCK 12.5 MHz.

### I2C (`cx_i2c`, 0x1002_0000) - `opencores,i2c-ocores`
Source: OpenCores "I2C-Master Core Specification" rev 0.9; Linux `drivers/i2c/busses/i2c-ocores.c`.
**reg-shift = 2, reg-io-width = 4.**
| Offset | Read | Write |
|---|---|---|
| 0x00 / 0x04 | PRERlo / PRERhi (reset 0xFFFF) | same |
| 0x08 | CTR: EN 7, IEN 6 | same |
| 0x0C | RXR | TXR |
| 0x10 | SR: RxACK 7, Busy 6, AL 5, TIP 1, IF 0 | CR: STA 7, STO 6, RD 5, WR 4, ACK 3, IACK 0 |

prescale = 25 MHz / (5 f_SCL) - 1; the SCL period is 5(prescale+1) + 2 clocks (two-clock
command hand-off, so SCL is up to 1 % slower than asked, never faster). Clock stretching and
arbitration loss are handled. Open-drain pins: `i2c_scl_o`/`i2c_sda_o` are 0, `*_oe = 1` pulls
low. DT: `clocks = <&sysclk>`, `clock-frequency = <400000>`, `interrupts = <6>`.

### GPIO (`cx_gpio`, 0x1003_0000) - `sifive,gpio0`
Source: FU540-C000 Manual ch. 17; Linux `drivers/gpio/gpio-sifive.c`. 16 pins.
0x00 input_val, 0x04 input_en, 0x08 output_en, 0x0C output_val, 0x10 pue, 0x14 ds, 0x18/0x1C
rise_ie/ip, 0x20/0x24 fall_ie/ip, 0x28/0x2C high_ie/ip, 0x30/0x34 low_ie/ip, 0x38 iof_en (0),
0x3C iof_sel (0), 0x40 out_xor. `*_ip` are write-1-to-clear and latch regardless of `*_ie`.
Inputs pass a two-flop synchroniser. DT: 16 `interrupts` (7, 16..30): gpio-sifive sets ngpio
from that count.

### sys_ctrl (`cx_sys_ctrl`, 0x1004_0000) - `sifive,test0` + `syscon` (from `regs/cx_sys_ctrl_regs.rdl`)
| Offset | Register |
|---|---|
| 0x00 | TEST (write only): 0x5555 pass/power-off, 0x3333 \| code<<16 fail, 0x7777 reset (QEMU `hw/misc/sifive_test.c`) |
| 0x04 | CHIP_ID = 0x4358_0001 ("CX", part 1) |
| 0x08 | VERSION = 0x0001_0000 |
| 0x0C | BOOT_MODE: BOOT[1:0] pins (synchronised) |
| 0x10-0x1C | SCRATCH[0..3] |
| 0x20 | DMA_ERR: gpu 0, npu 1, disp 2 (sticky, W1C); any bit raises PLIC source 15 |
| 0x24 | HW_CFG: gpu 0, npu 1, fpu 2, mmu 3, rvv 4, harts[11:8] (RO, tied by the chip top) |

Linux: `syscon-poweroff` (value 0x5555) and `syscon-reboot` (0x7777) on the `test` node.

### Display (`cx_display`, CSRs 0x1005_0000) - `simple-framebuffer` (from `regs/cx_display_regs.rdl`)
| Offset | Register |
|---|---|
| 0x00 | CTRL: enable 0, mode 1 (0: 640x480, 1: 320x240 doubled), vsync_ie 2 |
| 0x04 | FB_BASE (64-byte aligned) |
| 0x08 | STRIDE bytes (64-byte aligned, reset 1280) |
| 0x0C | STATUS: vsync 0 (W1C, irq), underflow 1 (W1C), vblank 2 (RO) |
| 0x10 | UNDERFLOW pixel count (write to set) |
| 0x14 | RESOLUTION: width[15:0], height[31:16] |
| 0x18 | FRAME counter |

Timing (VESA DMT 640x480): H 640 + 16 FP + 96 sync + 48 BP = 800, V 480 + 10 + 2 + 33 = 525,
both syncs active low, pixel clock = the **25.000 MHz** system clock, so **59.52 Hz** (25.175 MHz
would give 59.94 Hz; monitors accept both). RGB565, pixel 0 in bits [15:0] of the lowest
address. 8-beat INCR bursts into a 64-word line FIFO; CTRL/FB_BASE/STRIDE take effect at the
next vertical blank. An empty FIFO during active video shows black and counts in UNDERFLOW.
Firmware sets FB_BASE = 0x8780_0000, STRIDE = 1280, CTRL = 1 before Linux; the kernel then uses
the `simple-framebuffer` node (`format = "r5g6b5"`). Test output (captured at the pins, equal
to the source bit for bit): `media/cx1-display-640x480.png`, `media/cx1-display-320x240-doubled.png`.

### I2S audio out (`cx_i2s`, 0x1008_0000) (from `regs/cx_i2s_regs.rdl`, Ferrite SPEC 6.4)
| Offset | Register |
|---|---|
| 0x00 | CTRL: enable 0, irq_en 1, flush 2 (single pulse) |
| 0x04 | CLK_DIV: div[7:0] (reset 3): BCLK = 25 MHz / (2(div+1)); 3 -> 3.125 MHz, fs = 48.83 kHz |
| 0x08 | FIFO (write): {right[15:0], left[15:0]}; 256 entries; dropped when full |
| 0x0C | STATUS: full 0, below_half 1, empty 2, underrun 3 (W1C), fill[24:16] |

Philips I2S master, 64 fs (two 32-bit slots), LRCLK low = left, MSB one BCLK after the LRCLK edge,
data changes on the BCLK falling edge. An empty FIFO at a frame start plays zeros and sets
underrun. irq (PLIC 14) = irq_en && FIFO below half. Pins `i2s_bclk`, `i2s_lrclk`, `i2s_sd`. No
upstream Linux driver (`cx1,i2s`); the CX-1 OS drives it.

### Hart 1 control (`cx_hart1_ctl`, 0x1007_0000) (from `regs/cx_hart1_ctl_regs.rdl`)
| Offset | Register |
|---|---|
| 0x00 | CTRL.run (bit 0): releases hart 1 from its boot-ROM park loop |
| 0x08 / 0x0C | START_PC low / high |
| 0x10-0x1C | TO_H1 messages 0, 1 (64 bit each, lo/hi) |
| 0x20-0x2C | TO_H0 messages 0, 1 |
| 0x30 / 0x34 | DB_TO_H1 (write 1 rings, reads pending) / DB_TO_H1_ACK (write 1 clears) |
| 0x38 / 0x3C | DB_TO_H0 / DB_TO_H0_ACK |
| 0x40 | IE: to_h0 0 (PLIC source 11), to_h1 1 (`hart1_mbox_irq`) |

## 3. Device tree

[`cx1-periph.dtsi`](cx1-periph.dtsi) holds every node above; `tb/cx_periph/check_dts.py` (run by
`make test-periph`) checks each `reg` and `interrupts` against `cx_periph_pkg`. The including
board file must define `cpu0_intc` and `cpu1_intc`. `display` and `mailbox` carry `cx1,*`
compatibles without Linux bindings (for the CX-1 OS); Linux uses `simple-framebuffer`.

## 4. Pins

| Pin | Dir | Block |
|---|---|---|
| UART0_TX, UART0_RX, UART1_TX, UART1_RX | O, I | `uart_tx[1:0]`, `uart_rx[1:0]` |
| SPI0_SCK, SPI0_MOSI, SPI0_MISO, SPI0_CS# | O, O, I, O | SD card |
| SPI1_SCK, SPI1_MOSI, SPI1_MISO, SPI1_CS# | O, O, I, O | boot SPI NOR |
| SPI2_SCK, SPI2_MOSI, SPI2_MISO, SPI2_CS0#, SPI2_CS1# | O, O, I, O, O | MAX3421E, W5500 |
| I2C_SCL, I2C_SDA | open drain (`*_i`, `*_o`=0, `*_oe`) | EEPROM, RTC, power monitor |
| GPIO[15:0] | I/O (`gpio_i`, `gpio_o`, `gpio_oe`; `gpio_pue`, `gpio_ds` to the pads) | LEDs, buttons |
| VID_R[4:0], VID_G[5:0], VID_B[4:0], VID_HS, VID_VS, VID_DE | O | display (`vid_pclk_en` = 1: PCLK pad = CLK25) |
| USB_INT#, ETH_INT# | I, active low | PLIC 12, 13 |
| BOOT[1:0] | I | sys_ctrl BOOT_MODE |
| I2S_BCLK, I2S_LRCLK, I2S_SD | O | I2S audio out (PCM5102A) |

## 5. Tests (`make test-periph`)

| Bench | What it checks |
|---|---|
| clint | layout, msip, mtip timing against mtime, writable mtime, untorn 64-bit read |
| plic | layout, priorities/ties/threshold, gateway and completion rules, 400 random steps vs a Python model |
| uart | reset values, DLAB, loopback, 12 LCR formats TX and RX at the pins, 115200 divisor, trigger levels, char timeout, THRE, PE/FE/BI/overrun |
| sysctl | finisher pulses and code, ID, boot pins, scratch, DMA_ERR/HW_CFG, hart 1 run/PC, mailbox doorbells |
| display | 640x480 and 320x240 frames captured at the pins equal the source, VESA timing, vsync irq, frame counter, underflow |
| spi | spi-sifive probe and transfer flow, JEDEC ID + READ from a flash model in modes 0-3 at 3 divisors, SCK rate, AUTO/HOLD/OFF CS, CS1, LSB-first and 5/7-bit frames, TX-only |
| i2c | EEPROM write + sequential read with repeated START, SCL rate, NACK + irq, clock stretching, arbitration loss |
| gpio | outputs, out_xor, byte strobes, input enable, edge/level pending and per-pin irq |
| i2s | register map, FIFO flags/level, I2S frames decoded at the pins at 3 dividers, underrun zeros, FIFO-low irq, flush |
| subsys | memory map and SLVERR holes through AXI4, 64-bit CLINT, every PLIC source 1-30 end to end, display vsync source, finisher |

`make mutate-periph` builds three mutants (PLIC completion check removed, UART timeout removed,
SPI rx watermark off by one); each must make its bench fail.

## 6. Limitations

- Simulation only; no timing closure at 25 MHz has been run on these blocks yet.
- SPI: single-lane only, no memory-mapped flash (XIP); MISO is sampled without a synchroniser.
- 16550: no modem pins (CTS/DSR/DCD read 1); PE/FE/BI are flagged on reception rather than
  when the character reaches the FIFO head; the irq is not gated by MCR.OUT2.
- I2C: SCL is 2 clocks per bit slower than the OpenCores formula.
- GPIO: no IOFs; pue/ds are only exported.
- Display: pixel clock fixed at 25.000 MHz (59.52 Hz); 64-byte alignment; underflow shifts the
  rest of the frame until the next frame; AXI read errors are not reported.
- Hand-written maps (ADR 0008) have no UVM RAL model.
