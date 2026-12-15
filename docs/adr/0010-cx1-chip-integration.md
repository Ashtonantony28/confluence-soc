# 0010. CX-1 chip integration: one crossbar, stall-contract fixes, simulation boot path

- **Status:** Accepted
- **Date:** 2026-12-15

## Context

Ferrite I1 needs CX-1 assembled into one top level (`rtl/chip/cx1_chip.sv`) that boots software
in Verilator: hart 0 (Vortex-V priv core, RV64IMAC M/S/U Sv39), hart 1 (`vortex_ooo_core`), the
L1/L2 hierarchy (ADR 0007), the APB peripheral subsystem (ADR 0008), NanoXL, the Prism GPU slot,
SDRAM, SRAM, boot ROM and DTB ROM, all on the AXI4 fabric of ADR 0001, with the SPEC v0.4 memory
map. Several choices had to be made where the IPs, the SPEC and the simulation flow meet. Upstream
IPs stay pinned and unedited (vortex-v at 85dde46), so every adaptation lives on this side.

Integration also exposed an interface mismatch: the Vortex-V priv core takes an interrupt only
in a cycle whose predecessor was not stalled, and lowers `imem_req` in that cycle. `cx_l1_port`
looked up whatever address it was shown and stalled at least one cycle per core cycle, so the
trap cycle was always stalled and hart 0 could never take an interrupt.

## Decision

We will build CX-1 as follows.

1. **One `confluence_xbar`, 6 masters x 8 slaves** (`cx_chip_pkg`): masters L2, GPU, NanoXL
   fetch, NanoXL data 0/1, display DMA; slaves DTB ROM, boot ROM, SRAM, L2 control, GPU, NPU,
   SDRAM and a catch-all peripheral window (`0x0000_0000/0xE000_0000`, first-match after the
   specific windows). The boot ROM window `0x0/0xFFFF_8000` aliases 16 KiB up to `0x7FFF`; the
   DTB ROM is 8 KiB at `0x8000` (SPEC sec. 3). I2S, sys_ctrl and all APB blocks sit inside the
   peripheral subsystem, not on their own crossbar slaves.
2. **Width adaptation on our side:** NanoXL's 128-bit AXI masters go through `cx_axi_dnsize`
   (128 -> 64, one read and one write in flight, bursts split at 128 beats); AXI-Lite slaves
   (L2 control, GPU, NPU CSRs) through `axi2axil`. Bus errors (SLVERR/DECERR) seen by the GPU,
   NPU and display masters set `sys_ctrl.DMA_ERR` and raise PLIC source 15.
3. **Optional blocks are parameters:** `GPU` and `NPU` default to 1. When 0, `cx_axil_decerr`
   answers the window (software probes see a bus error) and the masters are tied idle;
   `sys_ctrl.HW_CFG` reports what is fitted. Until `rtl/gpu` exists, `rtl/chip/stub/cx_prism.sv`
   answers the GPU window with ID `PRSM` and zero cores.
4. **Hart 0 fetch request reaches the L1:** `cx_l1_port` gets an `imem_req` input for fetch
   port 0. With it low, no lookup is made, `imem_addr` is ignored (it may be a stale translation),
   and a cycle with no fetch, data request or fence.i releases with `stall` low. Hart 1 ties it high.
5. **Hart 1 boot:** held in reset (registered from `hart1_ctl.CTRL.run`) and released to a
   boot ROM stub at `0x1040` that jumps to `START_PC` with `a0 = 1`, `a1 = DTB`; its gated clock
   is enabled during reset so reset is synchronous. Its dmem request is gated by its reset.
6. **No tohost:** hart 0's `TOHOST_ADDR` is `0x0000_4000_0000_0000` (non-canonical, never
   produced); tests end through `sifive_test` in sys_ctrl, as on hardware.
7. **Software contract is generated:** `scripts/gen_cx1_sw.py` derives `sw/include/cx1_map.h`,
   `cx1_regs.h`, `cx1_rdl.h` and `sw/dts/cx1.dts/.dtb` from `rtl/pkg` and `regs/cx1_soc.rdl`;
   `make sw-gen-check` fails on drift. The DTB is loaded into the DTB ROM from `cx1-dtb.hex64`.
8. **Simulation boot path:** boot mode 3 (`+boot=3`, sim) makes the boot ROM enter a raw image
   preloaded at `0x8000_0000` by the Verilator bench (`tb/chip/cx1_tb.sv`, DPI backdoor into the
   SDRAM model). Modes 0-2 (NOR, SD, UART) use the FRRT header of SPEC sec. 6.1.
9. **Lint waivers:** Verilator reports UNOPTFLAT through the crossbar's combinational decode
   for slaves whose AWREADY depends on ARVALID (`cx_axi_mem`, `cx_sdram_ctrl`, `axi2axil`);
   these are false loops and are waived per file in `sim/lint/cx_chip.vlt`; third-party
   warnings are waived by path. `make lint-chip` is otherwise `-Wall` clean.

## Consequences

- Hart 0 takes timer, software and external interrupts; the chip tests `timer` and `plic`
  prove it. The core's rule (no interrupt after a stalled cycle) is now an explicit part of the
  L1 port's contract; any other memory front end for the priv core must honour it.
- The peripheral window is a catch-all, so an unmapped address below `0x2000_0000` reaches the
  APB decoder, which answers SLVERR; holes above it answer DECERR from the crossbar.
- NanoXL bandwidth is halved by the downsizer; acceptable for I1, revisit with a 128-bit SDRAM
  path or an L2 port for accelerators.
- The GPU stub must be replaced when `rtl/gpu` lands; the chip and tests already probe through
  the real ID register.
- The display, GPU and NPU are non-coherent DMA masters: software cleans/invalidates the L2
  (`l2_op`) around shared buffers.
- Follow-on: the OS header `cx1_regs_os.h` from the OS thread does not match the generated
  `cx1_regs.h` (display ID, sys_ctrl/L2/hart1 offsets); the OS should consume the generated headers.
