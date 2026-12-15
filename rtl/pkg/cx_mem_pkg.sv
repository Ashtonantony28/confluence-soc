// cx_mem_pkg.sv: CX-1 memory-hierarchy constants (docs/computer/ARCHITECTURE.md sec. 3-4,
// ADR 0007). The physical address map's cacheable windows and the L1 <-> L2 request encoding
// live here so the L1s, the L2 and the testbenches agree on one definition.
`default_nettype none
package cx_mem_pkg;
  /* verilator lint_off UNUSEDPARAM */   // shared constants: each user takes a subset
  localparam int unsigned PA_W = 32;                 // physical address width

  // Cacheable windows (everything else below DRAM_BASE is uncached device memory).
  localparam logic [PA_W-1:0] BOOTROM_BASE = 32'h0000_1000;
  localparam logic [PA_W-1:0] BOOTROM_SIZE = 32'h0000_4000;   // 16 KiB
  localparam logic [PA_W-1:0] SRAM_BASE    = 32'h0800_0000;
  localparam logic [PA_W-1:0] SRAM_SIZE    = 32'h0001_0000;   // 64 KiB
  localparam logic [PA_W-1:0] DRAM_BASE    = 32'h8000_0000;   // SDRAM, up to the top of 4 GiB
  localparam logic [PA_W-1:0] L2CTL_BASE   = 32'h1006_0000;   // L2 maintenance CSRs

  function automatic logic is_cacheable(input logic [PA_W-1:0] a);
    return (a >= DRAM_BASE)
        || (a >= BOOTROM_BASE && a < BOOTROM_BASE + BOOTROM_SIZE)
        || (a >= SRAM_BASE    && a < SRAM_BASE + SRAM_SIZE);
  endfunction

  // L1 -> L2 request opcodes (one request outstanding per upstream port).
  typedef enum logic [1:0] {
    L2_RD_LINE = 2'd0,   // cacheable line refill (whole line returned)
    L2_RD      = 2'd1,   // uncached single read, size from req_size, one AXI beat
    L2_WR      = 2'd2    // single write (cacheable: merged into the L2; uncached: one AXI beat)
  } l2_op_e;

  // AXI4 encodings used by the hierarchy.
  localparam logic [1:0] AXI_BURST_INCR = 2'b01;
  localparam logic [1:0] AXI_RESP_OKAY  = 2'b00;
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;
  /* verilator lint_on UNUSEDPARAM */
endpackage
`default_nettype wire
