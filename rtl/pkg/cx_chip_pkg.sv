// cx_chip_pkg.sv: CX-1 chip-top constants (ADR 0010, docs/computer/INTEGRATION.md): crossbar
// master/slave indices and the slave decode, the DTB ROM, hart reset vectors and HW_CFG. The
// peripheral windows inside the subsystem slave live in cx_periph_pkg; cacheability in cx_mem_pkg.
`default_nettype none
package cx_chip_pkg;
  /* verilator lint_off UNUSEDPARAM */   // shared constants: each user takes a subset
  localparam int AW   = 32;
  localparam int DW   = 64;              // crossbar data width = L2 line-fill width
  localparam int MIDW = 4;               // master ID width (L2, Prism, NanoXL, display)

  // ---- crossbar masters
  localparam int NM = 6;
  localparam int M_L2 = 0, M_GPU = 1, M_NXF = 2, M_NXD0 = 3, M_NXD1 = 4, M_DISP = 5;
  localparam int MW   = $clog2(NM);
  localparam int SIDW = MIDW + MW;       // slave-side ID width (confluence_xbar widens IDs)

  // ---- crossbar slaves; confluence_xbar decodes first match first, so the catch-all
  //      peripheral window (0x0000_0000 / 0xE000_0000) is last
  localparam int NS = 8;
  localparam int S_DTB = 0, S_ROM = 1, S_SRAM = 2, S_L2C = 3, S_GPU = 4, S_NPU = 5, S_SDRAM = 6,
                 S_PERIPH = 7;
  localparam logic [AW-1:0] DTB_BASE   = 32'h0000_8000, DTB_MASK   = 32'hFFFF_E000; // 8 KiB
  localparam logic [AW-1:0] ROM_WIN    = 32'h0000_0000, ROM_MASK   = 32'hFFFF_8000; // 0..0x7FFF
  localparam logic [AW-1:0] SRAM_BASE  = 32'h0800_0000, SRAM_MASK  = 32'hFFFF_0000;
  localparam logic [AW-1:0] L2C_BASE   = 32'h1006_0000, L2C_MASK   = 32'hFFFF_F000;
  localparam logic [AW-1:0] GPU_BASE   = 32'h1100_0000, GPU_MASK   = 32'hFFFF_0000;
  localparam logic [AW-1:0] NPU_BASE   = 32'h1200_0000, NPU_MASK   = 32'hFFFF_F000;
  localparam logic [AW-1:0] SDRAM_BASE = 32'h8000_0000, SDRAM_MASK = 32'hF800_0000; // 128 MiB
  localparam logic [AW-1:0] PERIPH_WIN = 32'h0000_0000, PERIPH_MASK = 32'hE000_0000;
  localparam logic [NS-1:0][AW-1:0] S_BASE = {
    PERIPH_WIN, SDRAM_BASE, NPU_BASE, GPU_BASE, L2C_BASE, SRAM_BASE, ROM_WIN, DTB_BASE };
  localparam logic [NS-1:0][AW-1:0] S_MASK = {
    PERIPH_MASK, SDRAM_MASK, NPU_MASK, GPU_MASK, L2C_MASK, SRAM_MASK, ROM_MASK, DTB_MASK };

  localparam logic [AW-1:0] BOOTROM_BASE = 32'h0000_1000;
  localparam int            BOOTROM_BYTES = 16384;
  localparam int            DTB_BYTES     = 8192;   // SPEC v0.4 says 4 KiB: too small for the full tree (ADR 0010)
  localparam int            SRAM_BYTES    = 65536;

  // ---- harts: both reset into the boot ROM; hart 1 has its own entry (its M-mode CSR file has
  //      no mhartid) and is held in reset until hart1_ctl CTRL.run
  localparam logic [63:0] H0_RESET_PC = 64'h0000_1000;
  localparam logic [63:0] H1_RESET_PC = 64'h0000_1040;
  // Vortex-V's ISA-test "tohost" halt: moved above the 32-bit physical space so that no
  // reachable store can halt a hart (a store there faults in every mode on CX-1).
  localparam logic [63:0] TOHOST_NONE = 64'h0000_4000_0000_0000;   // non-canonical in Sv39
  /* verilator lint_on UNUSEDPARAM */
endpackage
`default_nettype wire
