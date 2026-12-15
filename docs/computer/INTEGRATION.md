# CX-1 integration (as built)

Top level: `rtl/chip/cx1_chip.sv` (decisions: ADR 0010; memory hierarchy ADR 0007; peripherals
ADR 0008). Upstream: `third_party/vortex-v` at 85dde46, `third_party/nanoxl-accelerator` as pinned.

## Block diagram

```
 hart 0  vortex_core PRIV=1 (RV64IMAC, M/S/U, Sv39) --stall--+
 hart 1  vortex_ooo_core WIDTH=2 + Xmlacc (gated clock) -----+-- cx_mem_subsys: L1I/L1D x2, L2 64 KiB
                                                                     | M0 (64-bit AXI4)
 Prism GPU (rtl/gpu/cx_prism.sv) ---------------------- M1 ---------+
 NanoXL mf / md0 / md1 (128-bit -> cx_axi_dnsize) ----- M2/M3/M4 ---+--- confluence_xbar 6x8
 display DMA (in cx_periph_subsystem) ----------------- M5 ---------+
   S0 DTB ROM 8 KiB      S1 boot ROM 16 KiB    S2 SRAM 64 KiB     S3 L2 CSRs (axi2axil)
   S4 GPU CSRs (axi2axil) S5 NPU CSRs (axi2axil) S6 SDRAM ctrl     S7 cx_periph_subsystem (APB)
```

## Address decode (crossbar, first match wins, `rtl/pkg/cx_chip_pkg.sv`)

| Slave | Base | Mask | Size | Notes |
|---|---|---|---|---|
| DTB ROM | `0x0000_8000` | `0xFFFF_E000` | 8 KiB | `sw/dts/cx1.dtb`, uncached |
| boot ROM | `0x0000_0000` | `0xFFFF_8000` | 16 KiB | aliases up to `0x7FFF`; hart 0 reset PC `0x1000`, hart 1 `0x1040` |
| SRAM | `0x0800_0000` | | 64 KiB | |
| L2 control | `0x1006_0000` | | 4 KiB | AXI-Lite |
| GPU | `0x1100_0000` | `0xFFFF_0000` | 64 KiB | DECERR when `GPU=0` |
| NPU | `0x1200_0000` | `0xFFFF_F000` | 4 KiB | NanoXL CSRs; DECERR when `NPU=0` |
| SDRAM | `0x8000_0000` | `0xF800_0000` | 128 MiB | |
| peripherals | `0x0000_0000` | `0xE000_0000` | catch-all | CLINT, PLIC, UARTs, SPI, I2C, GPIO, sys_ctrl, display, hart1 ctl, I2S (PERIPHERALS.md); APB holes answer SLVERR |

The C view is generated: `sw/include/cx1_map.h`, `cx1_regs.h` (`make sw-gen`, checked by
`make sw-gen-check`).

## Interrupts (PLIC sources, SPEC v0.4)

| Src | Block | Src | Block |
|---|---|---|---|
| 1 | UART0 | 9 | GPU |
| 2 | UART1 | 10 | NPU (NanoXL `irq`) |
| 3-5 | SPI0-2 | 11 | hart 1 mailbox |
| 6 | I2C | 12, 13 | USB, ETH (active-low pins `usb_int_n`/`eth_int_n`, synchronised) |
| 7 | GPIO pin 0 | 14 | I2S FIFO below half |
| 8 | display vsync | 15 | DMA bus error (`sys_ctrl.DMA_ERR`) |
| | | 16-30 | GPIO pins 1-15 |

Hart 0: CLINT `msip[0]`/`mtip[0]`, PLIC M context (`meip`) and S context (`seip`). Hart 1:
`mtip[1]` and (PLIC hart 1 context OR mailbox) on its single external input.

## Clock and reset

One clock, `clk25` (25 MHz; timebase 25 MHz, no prescaler). `lcd_pclk = clk25` (640x480 at 25 MHz
pixel clock). Reset `rst_n_pad`: asynchronous assert, synchronous deassert via `cx_reset_sync`;
a `0x7777` write to sifive_test stretches a soft reset. Hart 1 stays in reset until
`hart1_ctl.CTRL.run`; its clock is gated by the L1 port's `core_clk_en` (ADR 0006).

## How to run

```
make lint-chip                      # Verilator -Wall on cx1_chip and the new chip modules
make sw-gen-check                   # generated headers / DTB up to date
make chip-build                     # build/chip/Vcx1_tb (~75 s, 2 jobs); CHIP_ARGS=-GNPU=0 for a faster model
make test-chip PJ=2                 # sw/tests/*.c on the chip model (hello timer plic l2 march display npu hart1 gpu)
python3 tb/chip/run_tests.py --only timer,plic
build/chip/Vcx1_tb +image=X.bin +max_cycles=N +log=console.log [+uart_in=FILE +uart_in_after='vortex:/# ']
    [+trace=32] [+boot=3] [+fb=prefix] [+quiet]  # exit 0 pass, code on fail, 124 timeout, 3 SDRAM violations
tb/chip/build.sh build/chip-dbg -GNPU=0 --trace   # debug model; +wave=f.vcd +wave_from=C +wave_to=C
```

Software prints `@@FB name@@` to dump the next complete frame as a PNG, and `@@GPIO hex@@` to
drive the GPIO input pins. Speed: about 85-95 k cycles/s with NanoXL in the model, about 200 k
cycles/s with `-GNPU=0`. The console (115200 baud) costs about 2240 cycles per character.
OS boot logs: `docs/computer/boot-logs/`.
