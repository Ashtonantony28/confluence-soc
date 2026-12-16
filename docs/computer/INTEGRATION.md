# CX-1 integration (as built)

Top level: `rtl/chip/cx1_chip.sv` (decisions: ADR 0010, 0011; memory hierarchy ADR 0007;
peripherals ADR 0008). Upstream: `third_party/vortex-v` at a5f235f (PRIV=1 FPU=1),
`third_party/nanoxl-accelerator` as pinned.

## Block diagram

```
 hart 0  vortex_core PRIV=1 FPU=1 (RV64GC, M/S/U, Sv39) -+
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

## Interrupts (PLIC sources, SPEC v0.5)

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
make test-chip PJ=2                 # sw/tests/*.c on the chip model (hello timer plic l2 march display npu hart1 gpu fpu)
make boot-os PJ=2                   # VortexOS nommu + mmu to the shell (~25 min each; skipped without images)
python3 tb/chip/run_tests.py --only timer,plic
build/chip/Vcx1_tb +image=X.bin +max_cycles=N +log=console.log [+uart_in=FILE +uart_in_after='vortex:/# ']
    [+trace=32] [+boot=3] [+fb=prefix] [+quiet] [+commit_log=F [+commit_log_from=CYCLE]]
    # exit 0 pass, code on fail, 124 timeout, 3 SDRAM violations; SIGINT ends a run with its summary
python3 tb/chip/trace_diff.py rtl.trace emu.trace [--start-pc 0x1000]   # RTL vs cx1-emu commit logs
tb/chip/build.sh build/chip-dbg -GNPU=0 --trace   # debug model; +wave=f.vcd +wave_from=C +wave_to=C
```

Software prints `@@FB name@@` to dump the next complete frame as a PNG, and `@@GPIO hex@@` to
drive the GPIO input pins. Speed (hart 0 with FPU, shared host): about 30-50 k cycles/s with
NanoXL in the model, roughly twice that with `-GNPU=0`; the build takes 3-5 min. The console
(115200 baud) costs about 2240 cycles per character.

## Booting the OS (ADR 0011)

`make boot-os` (or `python3 tb/chip/boot_os.py --only mmu --script 'uname -a\npoweroff\n'`)
loads `$(OS_IMAGES)/vortexos-cx1-<profile>.bin` at 0x8000_0000, boots through the real boot ROM
(mode 3), waits for `vortex:/# `, types the script on UART0 RX and expects `poweroff`. Bounds:
`BOOT_CYCLES` (120 M) and `BOOT_WALL` (1800 s, then SIGINT). Results: PASS (clean poweroff),
PROMPT (shell reached, bound hit first), FAIL. Output in `build/chip/boot-os/`; reference logs,
cycle counts and the RTL-vs-emulator console diff in `docs/computer/boot-logs/README.md`.
Both profiles reach the shell: mmu at ~27.0 M cycles and powers off at 33.6 M; nommu at
~34.9 M and powers off at ~45.5 M.

Manual run, with the emulator alongside:

```
build/chip/Vcx1_tb +image=vortexos-cx1-mmu.bin +max_cycles=60000000 +log=mmu.log \
    +uart_in=script.txt '+uart_in_after=vortex:/# ' +commit_log=mmu.rtl.trace
cx1-emu --bootrom build/sw/bootrom.bin --bin vortexos-cx1-mmu.bin --no-stdin \
    --uart-in script.txt --uart-in-delay 17000000 --uart-log mmu.emu.log --trace mmu.emu.trace
python3 tb/chip/trace_diff.py mmu.rtl.trace mmu.emu.trace --start-pc 0x1000
```

A full OS commit log is large (about 60 bytes per instruction; hundreds of MB to the prompt):
use `+commit_log_from=CYCLE` to start near the point of interest.

## Commit log format

One line per retired instruction, identical to `cx1-emu --trace` (and Spike's commit log):

```
core   0: 3 0x0000000080000000 (0x00000297) x5  0x0000000080000000
core   0: 1 0xffffffff8019d074 (0x00223823) mem 0xffffffd600876910 0xffffffd6008878a0
core   0: 3 0x00000000800000a2 (0x6111) x2  0x000000000800fdd0
core   0: exception cause 0x2 tval 0x000000000000b920 epc 0x0000000000010524
core   0: interrupt cause 0x8000000000000009 epc 0xffffffff8014bb3c
```

hart, privilege the instruction ran at (0 U, 1 S, 3 M), pc, instruction bits (16-bit form for
compressed), destination `xN`/`fN` and value (x0 omitted), `mem VA` for loads, `mem VA DATA` for
stores and successful SC (data at access width), both for AMOs; trapping instructions appear only
as the exception line. Hart 1 (`core   1`) lines have privilege 3, pc, the word last fetched at
that pc and rd/value from both commit slots, no memory fields (ADR 0011).
`trace_diff.py` excuses what a timed and an untimed model must disagree on (poll-loop counts,
time/counter CSRs, `misa.X`, M-mode MMIO loads and values derived from them) and stops at the
first other divergence; `python3 tb/chip/run_tests.py --only fpu` runs it against cx1-emu.

## Linux on the RTL (estimate)

The cx1-emu payload (OpenSBI v1.6 `fw_jump` + Linux 6.12.10 + BusyBox) needs about 730 M
instructions to a scripted shell on the emulator; OpenSBI alone prints its banner after ~5 M
and finishes after ~15 M instructions (its console output is most of that). Hart 0 averages
3-4.5 cycles per instruction on OS code with this memory system (hello: 95,869 commits in
422,921 cycles), so a Linux shell is about 2-3.5 G cycles: roughly 1 day of wall time at
25-35 k cycles/s (half that with `-GNPU=0`). The chip's DTB has no `bootargs`/initrd, so Linux
is silent until its 8250 driver binds. A bounded run of `fw_jump.bin` at 0x8000_0000 + `Image`
at 0x8020_0000 is in `docs/computer/boot-logs/linux-opensbi.*`.
