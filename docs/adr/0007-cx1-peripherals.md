# 0007. CX-1 peripherals: register-compatible blocks behind one APB subsystem

- **Status:** Accepted
- **Date:** 2026-12-15

## Context

CX-1 must boot standard RISC-V Linux (and OpenSBI) with a device tree and no new drivers, and
also a custom OS (docs/computer/ARCHITECTURE.md sec. 2). That only works if each peripheral
copies a register map an upstream driver already handles, closely enough that the driver's probe
and data paths behave: SiFive CLINT and PLIC, NS16550A, SiFive SPI and GPIO, OpenCores I2C, a
sifive_test finisher, and a framebuffer usable as `simple-framebuffer`. ADR 0004 says CSR blocks
are generated from SystemRDL, but these maps have semantics that PeakRDL regblock cannot express:
DLAB-multiplexed 16550 registers, read-to-pop RBR / SPI rxdata, PLIC claim-on-read, a 64 MiB PLIC
window and 64-bit CLINT registers with an untorn read. Three upstream-driver details also force
choices: gpio-sifive derives the pin count from the number of interrupts in the device tree (one
PLIC source per pin), the 16550 and OpenCores maps need a stated `reg-shift`, and the chip
crossbar decodes one base/mask per slave port.

## Decision

1. The register-compatible blocks (`cx_clint`, `cx_plic`, `cx_uart16550`, `cx_spi`, `cx_i2c`,
   `cx_gpio`) are hand-written RTL under `rtl/periph/`, each citing its register-map source in
   the header comment and in `docs/computer/PERIPHERALS.md`. They are an exception to ADR 0004
   limited to maps copied from external hardware. CX-1's own CSR blocks (sys_ctrl, hart 1
   control, display) stay generated: `regs/cx_*_regs.rdl` -> PeakRDL regblock (APB4), with thin
   wrappers for behaviour; `regs/cx1_periph.rdl` produces the firmware C header.
2. Every block is an APB completer. `cx_periph_subsystem` puts them behind one AXI4 slave port:
   `axi2axil` -> `axil2apb` -> `cx_apb_decoder`, decoding full physical addresses from
   `rtl/pkg/cx_periph_pkg.sv`, the single source for the map, the PLIC source numbers and the
   display timing. Unowned addresses answer SLVERR. The crossbar routes 0x0000_0000-0x1FFF_FFFF
   (base 0, mask 0xE000_0000) to the subsystem as its last, lowest-priority slave port.
3. Byte-register blocks (16550, OpenCores I2C) use `reg-shift = <2>`, `reg-io-width = <4>`.
4. GPIO pin 0 keeps PLIC source 7 (ARCHITECTURE.md); pins 1..15 take the free sources 14..28 so
   gpio-sifive sees 16 pins. Sources 29..31 stay free.
5. Scope cuts, stated in PERIPHERALS.md: SPI is single-lane only (fmt.proto reads 0), no SPI
   flash XIP mode, no GPIO IOFs, no 16550 modem pins, the PLIC has 3 priority bits and claims
   ignore the threshold (it masks only the notification), the display takes 64-byte aligned
   FB_BASE / STRIDE and uses the 25.000 MHz system clock as pixel clock (59.52 Hz).

## Consequences

- Linux runs with `docs/computer/cx1-periph.dtsi` and upstream drivers; `tb/cx_periph/` tests
  each block the way its driver drives it, against pin-level models, and the subsystem test
  proves every PLIC source number end to end.
- Hand-written maps carry no RAL model; register tests are the cocotb benches. If a UVM RAL is
  needed later, describe these maps in SystemRDL as audit-only descriptions (like `nanoxl_csr`).
- APB access costs a few cycles per register; fine for control traffic. The CLINT's 64-bit
  mtime read is assembled from two 32-bit APB reads with a high-word snapshot.
- The OS and board threads depend on decision 4 (GPIO sources) and on the INT# pins of the USB
  and Ethernet chips being active-low. Changing either is a new ADR.
