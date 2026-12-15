# CX-1: the computer's main chip

CX-1 turns Confluence from a verification SoC into the main chip of a complete computer: a CPU
cluster that can run an operating system, a cache hierarchy, a SIMT GPU with shaders and a display
engine, the NanoXL neural accelerator, memory and I/O controllers, all on one AXI4 fabric, verified
in simulation and laid out on SkyWater sky130. It is the chip that the motherboard thread puts on a
board and that the OS thread boots. Everything here is **modelled, not measured** (no silicon).

## 1. Block diagram

```
          hart 0: Vortex-V in-order           hart 1: Vortex-V OoO (2-wide)
          RV64GC (IMAFDC), M/S/U,      RV64IM + Xmlacc, M-mode compute core
          Sv39 MMU, runs the OS               (CPU-heavy jobs dispatched by the OS)
             |  L1 I$ 8K  |  L1 D$ 8K            |  L1 I$ 8K  |  L1 D$ 8K
             +------+-----+                      +------+-----+   write-through L1s,
                    |                                   |          L2 sends invalidates
               +----+-----------------------------------+----+
               |        L2 cache 64 KiB, 4-way, write-back  |  maintenance CSRs
               +---------------------+----------------------+  (clean/inval range)
                                     |
   +-----------+   +--------+   +----+---------------- AXI4 crossbar (confluence_xbar) ----+
   | GPU "Prism"|  | NanoXL |   |                                                          |
   | SIMT int32 |  | NPU    |   +-> SDRAM ctrl (0x8000_0000, 128 MiB, SDR 32-bit)          |
   | 4 cores x  |  | 8x8 int8|  +-> on-chip SRAM 64 KiB (0x0800_0000)                     |
   | 8 threads  |  | array  |   +-> boot ROM 16 KiB (0x0000_1000)                         |
   +-----+------+  +---+----+   +-> AXI-Lite: CLINT, PLIC, sys_ctrl, L2 ctl, hart1 ctl,    |
         | AXI master  | AXI masters    GPU, NPU, display, DMA CSRs                        |
         +-------------+------------>+-> APB: 16550 UART x2, SPI x3, I2C, GPIO             |
   display engine (framebuffer scan-out, RGB565 -> parallel RGB pins) is an AXI master too
```

## 2. Design rules

- Reuse first: Vortex-V (both cores, Xmlacc), NanoXL, tiny-gpu-extended's SIMT GPU
  (`WORD_BITS=32` build, ADR-010 there), Confluence's crossbar, bridges and VIP. Upstream IPs stay
  pinned submodules; changes to them go to their own repos (Confluence CLAUDE.md rule 4).
- **Software compatibility by register compatibility.** Every peripheral copies the register map of a
  block that Linux and other OSes already have drivers for, so a standard RISC-V kernel can drive the
  chip with a device tree and no new drivers:

  | Block | Compatible with | Linux driver / DT compatible |
  |---|---|---|
  | CLINT | SiFive CLINT layout | `riscv,clint0` |
  | PLIC | SiFive PLIC layout | `sifive,plic-1.0.0` |
  | UART x2 | NS16550A | `ns16550a` |
  | SPI x3 | SiFive SPI | `sifive,spi0` |
  | I2C | OpenCores I2C master | `opencores,i2c-ocores` |
  | GPIO | SiFive GPIO | `sifive,gpio0` |
  | Display | fixed framebuffer | `simple-framebuffer` |
  | USB host | MAX3421E on SPI2 (board) | `maxim,max3421` |
  | Ethernet | WIZnet W5500 on SPI2 (board) | `wiznet,w5500` |
  | SD card | SPI0 | `mmc-spi-slot` |

- One clock domain, **25 MHz** system clock (sky130 timing of Vortex-V closes near 18-25 MHz;
  25.175 MHz is also the VGA 640x480 pixel clock, so the display needs no second clock).
- Features beyond the known-good configuration sit behind parameters that default off.

## 3. Memory map (physical, 32-bit)

| Base | Size | Block | Notes |
|---|---|---|---|
| 0x0000_1000 | 16 KiB | boot ROM | reset vector of both harts (hart 1 parks until released) |
| 0x0000_8000 | 4 KiB | DTB ROM | flattened device tree (`a1` at kernel entry) |
| 0x0200_0000 | 64 KiB | CLINT | msip[h] +0x0, mtimecmp[h] +0x4000, mtime +0xBFF8 |
| 0x0800_0000 | 64 KiB | on-chip SRAM | boot stage stack, GPU/NPU staging |
| 0x0C00_0000 | 64 MiB | PLIC | 31 sources, 2 contexts (hart 0 M, hart 0 S) + hart 1 M |
| 0x1000_0000 | 4 KiB | UART0 (16550) | console |
| 0x1000_1000 | 4 KiB | UART1 (16550) | spare / debug |
| 0x1001_0000 | 4 KiB | SPI0 | SD card slot |
| 0x1001_1000 | 4 KiB | SPI1 | boot SPI NOR flash |
| 0x1001_2000 | 4 KiB | SPI2 | CS0 MAX3421E USB host, CS1 W5500 Ethernet |
| 0x1002_0000 | 4 KiB | I2C0 | board EEPROM, RTC, power monitor |
| 0x1003_0000 | 4 KiB | GPIO | 16 pins (LEDs, buttons, boot mode) |
| 0x1004_0000 | 4 KiB | sys_ctrl | +0x0 sifive_test exit (0x5555 pass, 0x3333\|code<<16 fail), chip ID, scratch |
| 0x1005_0000 | 4 KiB | display engine | framebuffer base, mode, vsync irq |
| 0x1006_0000 | 4 KiB | L2 control | clean/invalidate by range, stats |
| 0x1007_0000 | 4 KiB | hart 1 control | release, reset PC, mailbox |
| 0x1008_0000 | 4 KiB | I2S audio out | 16-bit stereo, 256-entry FIFO, PLIC 14 |
| 0x1100_0000 | 64 KiB | GPU CSRs | launch, status, program base |
| 0x1200_0000 | 4 KiB | NPU (NanoXL) CSRs | NanoXL's own `csr_axil` map |
| 0x8000_0000 | 128 MiB | SDRAM | cacheable main memory |

Everything below 0x8000_0000 is uncached device memory except the boot ROM and on-chip SRAM
(cacheable). Unmapped addresses return DECERR (access fault).

PLIC sources: 1 UART0, 2 UART1, 3 SPI0, 4 SPI1, 5 SPI2, 6 I2C0, 7 GPIO, 8 display vsync, 9 GPU
done, 10 NPU done, 11 hart 1 mailbox, 12 USB (MAX3421E INT pin), 13 Ethernet (W5500 INT pin),
14 I2S FIFO low, 15 DMA master bus error. GPIO pins 1-15 use sources 16-30 (gpio-sifive needs
one interrupt per pin; ADR 0008, renumbered by Ferrite SPEC v0.4 / ADR 0010). Block
register maps, device tree and pins: [PERIPHERALS.md](PERIPHERALS.md).

Boot convention: both harts reset to the boot ROM. Hart 0 jumps to 0x8000_0000 in M-mode with
a0 = hartid and a1 = address of a device tree blob held in the boot ROM; hart 1 parks in the ROM
until the OS writes its start address and release bit in the hart 1 control block. mtime and the
`time` CSR tick at the 25 MHz system clock. No PMP (pmp CSRs read 0, writes ignored), no Sstc.

## 4. Memory hierarchy

- L1 I$ and D$ per hart, 8 KiB each, 2-way, 32-byte lines. D$ is write-through, no write-allocate,
  so the L2 always holds the newest data; the L2 sends an invalidate to the other hart's L1 D$ on
  every write, which keeps the two harts coherent without a snoop protocol.
- L2 64 KiB, 4-way, 32-byte lines, write-back, one AXI4 master (burst refill / write-back).
- GPU, NPU and display masters bypass the caches (they are DMA-style). Software cleans or
  invalidates the L2 by address range through the L2 control block before handing a buffer over
  (the same contract Linux uses for non-coherent DMA).
- Atomics (A extension) are executed inside hart 0 as an uninterruptible read-modify-write; only
  hart 0 runs the OS, and hart 1 talks to it through the mailbox, so no bus-level atomics are needed.
  This is a stated limitation for any future SMP configuration.

## 5. CPU

- **hart 0**, Vortex-V in-order core extended (in the Vortex-V repo, behind `PRIV=1`): S and U
  modes, `medeleg/mideleg`, `sstatus/sie/sip/stvec/sepc/scause/stval/satp`, `sret`, `wfi`,
  `sfence.vma`, `fence.i`, Sv39 MMU (I and D TLBs, hardware page-table walker, A/D bits),
  A extension (LR/SC, AMOs), F and D (IEEE-754 FPU with FMA, divide, sqrt, all rounding modes),
  C (compressed instructions), `time` CSR from the CLINT's mtime, MSIP/MTIP/MEIP/SEIP inputs, and a
  `stall` input so caches can hold the core. That is RV64GC with Sv39, the profile standard RISC-V
  Linux distributions are built for (and that x86 translators such as Box64/felix86 run on).
- **hart 1**, Vortex-V out-of-order 2-wide core with Xmlacc, M-mode only, released by the OS to run
  CPU-heavy or int8-ML jobs from a mailbox.

## 6. Accelerators

- **GPU "Prism"**: tiny-gpu-extended SIMT cores at `WORD_BITS=32`, warps, SIMT divergence stack,
  I-cache and D-cache, wrapped with AXI-Lite CSRs and an AXI4 master so kernels and data live in
  SDRAM. Shaders are GPU kernels: a vertex transform, a triangle rasteriser and fragment shader
  (fixed-point), and compute kernels; they write RGB565 into the framebuffer that the display
  engine scans out. RTL: `rtl/gpu/cx_prism.sv` (Prism ISA v1, 32-bit instructions), see
  [GPU.md](GPU.md) and ADR 0009.
- **Display engine**: reads a framebuffer from SDRAM, 640x480@60 (or 320x240 pixel-doubled),
  RGB565 on 16 parallel pins + HSYNC/VSYNC/DE/PCLK for a DVI transmitter or resistor-DAC VGA.
- **NPU**: NanoXL (8x8 int8 systolic array, SFU, command processor), as in Confluence M4.

## 7. Pins (about 120 signal pads)

SDRAM (32-bit SDR: DQ[31:0], A[12:0], BA[1:0], DQM[3:0], CS#, RAS#, CAS#, WE#, CKE, CLK),
display (R5 G6 B5, HS, VS, DE, PCLK), UART0/1 (TX, RX), SPI0..2 (SCK, MOSI, MISO, CS; SPI2 has two
CS), I2C (SCL, SDA), GPIO[15:0], USB_INT#, ETH_INT#, CLK25, RST#, BOOT[1:0].

## 8. Verification

- Block level: every new block has a unit test against a Python reference model (cocotb on
  Verilator) and Verilator `-Wall` lint.
- CPU: hart 0's privileged and MMU behaviour is co-simulated in lockstep with Vortex-V's ISS,
  extended with the same features (the ISS is the golden model, Vortex-V ADR 0005).
- Chip level: C firmware on the full chip (boot ROM -> SDRAM, UART hello, CLINT and PLIC
  interrupts, S-mode with paging on, GPU shader render to the framebuffer dumped as a PNG, NPU
  layer bit-exact vs NanoXL funcsim, hart 1 job via mailbox).

## 9. Physical design (sky130)

Hierarchical: harden hart 0 + caches, hart 1, the GPU, NanoXL (MacroMind already has a 40-macro
NanoXL floorplan) and the uncore as separate blocks with OpenROAD (ORFS), then place the blocks and
SRAM macros at the top with MacroMind and route the top level. SRAMs are OpenRAM sky130 macros
today; Engram macros replace them when Engram reaches its macro milestones.
