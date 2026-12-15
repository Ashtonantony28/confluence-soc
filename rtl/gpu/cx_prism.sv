// cx_prism.sv: Prism, the CX-1 GPU (docs/computer/GPU.md, ADR 0009). Top level for the chip
// integrator: an AXI4-Lite CSR slave (COMMANDS.md, low 16 address bits decoded, unmapped offsets
// answer SLVERR), one AXI4 master (64-bit data, INCR bursts, one transaction in flight) and an
// interrupt (PLIC source 9 on CX-1).
//
//   cx_prism_regs (PeakRDL, regs/cx_prism_regs.rdl) -- prism_cmdproc (ring, dispatch, faults)
//        |                                                  | start/inv/halt, faults
//        |                               NUM_CORES x prism_core (warps, SIMT stacks, I$, D$, SMEM)
//        |                                                  | memory ports (+1 for the CP)
//        +----------------------------------------- prism_mem_arb --> m_axi_*
//
// The microarchitecture keeps tiny-gpu-extended's structure (the user's GPU: dispatcher, cores,
// warp scheduler, SIMT stack, LSU, caches; ADR 0009 credits it) for the 32-bit Prism ISA v1.
// Parameters default to CX-1 S (SPEC sec. 7.1): 4 cores x 8 threads, 2 warps of 4 lanes.
`default_nettype none
module cx_prism
  import prism_pkg::*;
#(
  parameter int NUM_CORES        = 4,
  parameter int THREADS_PER_CORE = 8,
  parameter int WARPS_PER_CORE   = 2,
  parameter int NUM_REGS         = 32,
  parameter int SMEM_BYTES       = 1024,
  parameter int STACK_DEPTH      = 16,
  parameter int ICACHE_LINES     = 64,     // 32-byte lines: 2 KiB per core
  parameter int DCACHE_LINES     = 64,     // 32-byte lines: 2 KiB per core
  parameter bit PIPELINED        = 1'b0,   // decode in the fetch cycle (CPI 3 instead of 4)
  parameter bit ATOMICS          = 1'b1,   // ATOMADD (CAPS1.ATOM)
  parameter int AXI_ID_W         = 4
) (
  input  logic                  clk,
  input  logic                  rst_n,
  // AXI4-Lite CSR slave
  input  logic                  s_axil_awvalid,
  output logic                  s_axil_awready,
  input  logic [31:0]           s_axil_awaddr,
  input  logic [2:0]            s_axil_awprot,
  input  logic                  s_axil_wvalid,
  output logic                  s_axil_wready,
  input  logic [31:0]           s_axil_wdata,
  input  logic [3:0]            s_axil_wstrb,
  output logic                  s_axil_bvalid,
  input  logic                  s_axil_bready,
  output logic [1:0]            s_axil_bresp,
  input  logic                  s_axil_arvalid,
  output logic                  s_axil_arready,
  input  logic [31:0]           s_axil_araddr,
  input  logic [2:0]            s_axil_arprot,
  output logic                  s_axil_rvalid,
  input  logic                  s_axil_rready,
  output logic [31:0]           s_axil_rdata,
  output logic [1:0]            s_axil_rresp,
  // AXI4 master
  output logic [AXI_ID_W-1:0]   m_axi_awid,
  output logic [31:0]           m_axi_awaddr,
  output logic [7:0]            m_axi_awlen,
  output logic [2:0]            m_axi_awsize,
  output logic [1:0]            m_axi_awburst,
  output logic                  m_axi_awlock,
  output logic [3:0]            m_axi_awcache,
  output logic [2:0]            m_axi_awprot,
  output logic [3:0]            m_axi_awqos,
  output logic                  m_axi_awvalid,
  input  logic                  m_axi_awready,
  output logic [63:0]           m_axi_wdata,
  output logic [7:0]            m_axi_wstrb,
  output logic                  m_axi_wlast,
  output logic                  m_axi_wvalid,
  input  logic                  m_axi_wready,
  input  logic [AXI_ID_W-1:0]   m_axi_bid,
  input  logic [1:0]            m_axi_bresp,
  input  logic                  m_axi_bvalid,
  output logic                  m_axi_bready,
  output logic [AXI_ID_W-1:0]   m_axi_arid,
  output logic [31:0]           m_axi_araddr,
  output logic [7:0]            m_axi_arlen,
  output logic [2:0]            m_axi_arsize,
  output logic [1:0]            m_axi_arburst,
  output logic                  m_axi_arlock,
  output logic [3:0]            m_axi_arcache,
  output logic [2:0]            m_axi_arprot,
  output logic [3:0]            m_axi_arqos,
  output logic                  m_axi_arvalid,
  input  logic                  m_axi_arready,
  input  logic [AXI_ID_W-1:0]   m_axi_rid,
  input  logic [63:0]           m_axi_rdata,
  input  logic [1:0]            m_axi_rresp,
  input  logic                  m_axi_rlast,
  input  logic                  m_axi_rvalid,
  output logic                  m_axi_rready,
  // interrupt (level)
  output logic                  irq
);
  localparam int NREQ      = NUM_CORES + 1;      // cores + command processor
  localparam int CP        = NUM_CORES;
  localparam int CSR_AW    = 16;                 // decoded CSR address bits (64 KiB window)

  // ---------------------------------------------------------------- CSRs
  cx_prism_regs_pkg::cx_prism_regs__in_t  hwif_in;
  cx_prism_regs_pkg::cx_prism_regs__out_t hwif_out;

  cx_prism_regs u_regs (
    .clk(clk), .rst_n(rst_n),
    .s_axil_awready(s_axil_awready), .s_axil_awvalid(s_axil_awvalid),
    .s_axil_awaddr(s_axil_awaddr[CSR_AW-1:0]), .s_axil_awprot(s_axil_awprot),
    .s_axil_wready(s_axil_wready), .s_axil_wvalid(s_axil_wvalid), .s_axil_wdata(s_axil_wdata),
    .s_axil_wstrb(s_axil_wstrb), .s_axil_bready(s_axil_bready), .s_axil_bvalid(s_axil_bvalid),
    .s_axil_bresp(s_axil_bresp), .s_axil_arready(s_axil_arready), .s_axil_arvalid(s_axil_arvalid),
    .s_axil_araddr(s_axil_araddr[CSR_AW-1:0]), .s_axil_arprot(s_axil_arprot),
    .s_axil_rready(s_axil_rready), .s_axil_rvalid(s_axil_rvalid), .s_axil_rdata(s_axil_rdata),
    .s_axil_rresp(s_axil_rresp),
    .hwif_in(hwif_in), .hwif_out(hwif_out)
  );

  // ---------------------------------------------------------------- memory ports
  logic [NREQ-1:0]       req_valid, req_ready, req_write, req_lock, resp_valid;
  logic [ADDR_W-1:0]     req_addr  [NREQ];
  logic [LEN_W-1:0]      req_len   [NREQ];
  logic [BEAT_W-1:0]     req_wdata [NREQ];
  logic [BEAT_BYTES-1:0] req_wstrb [NREQ];
  logic [BEAT_W-1:0]     resp_data;
  logic                  resp_last, resp_err, arb_idle;

  // ---------------------------------------------------------------- command processor
  logic [NUM_CORES-1:0] core_start, core_busy, core_issue, flt_valid;
  logic [7:0]           flt_cause [NUM_CORES];
  logic [15:0]          flt_pc    [NUM_CORES];
  logic [ADDR_W-1:0]    flt_addr  [NUM_CORES];
  logic [7:0]           flt_warp  [NUM_CORES];
  logic [WORD_W-1:0]    flt_block [NUM_CORES];
  logic [WORD_W-1:0]    blk_x, blk_y, blk_lin, grid_x, grid_y, block_dim;
  logic [ADDR_W-1:0]    prog_base, arg_base;
  logic [15:0]          entry_pc;
  logic                 core_inv, core_halt;

  prism_cmdproc #(
    .NUM_CORES(NUM_CORES), .THREADS(THREADS_PER_CORE), .WARPS(WARPS_PER_CORE), .NUM_REGS(NUM_REGS),
    .SMEM_BYTES(SMEM_BYTES), .STACK_DEPTH(STACK_DEPTH), .ATOMICS(ATOMICS)
  ) u_cp (
    .clk(clk), .rst_n(rst_n), .hwif_out(hwif_out), .hwif_in(hwif_in), .irq(irq),
    .core_start(core_start), .blk_x(blk_x), .blk_y(blk_y), .blk_lin(blk_lin),
    .prog_base(prog_base), .entry_pc(entry_pc), .grid_x(grid_x), .grid_y(grid_y),
    .block_dim(block_dim), .arg_base(arg_base), .core_inv(core_inv), .core_halt(core_halt),
    .core_busy(core_busy), .core_issue(core_issue), .flt_valid(flt_valid), .flt_cause(flt_cause),
    .flt_pc(flt_pc), .flt_addr(flt_addr), .flt_warp(flt_warp), .flt_block(flt_block),
    .m_req_valid(req_valid[CP]), .m_req_ready(req_ready[CP]), .m_req_write(req_write[CP]),
    .m_req_addr(req_addr[CP]), .m_req_len(req_len[CP]), .m_req_wdata(req_wdata[CP]),
    .m_req_wstrb(req_wstrb[CP]), .m_resp_valid(resp_valid[CP]), .m_resp_data(resp_data),
    .m_resp_last(resp_last), .m_resp_err(resp_err), .arb_idle(arb_idle)
  );
  assign req_lock[CP] = 1'b0;

  // ---------------------------------------------------------------- cores
  for (genvar c = 0; c < NUM_CORES; c++) begin : g_core
    prism_core #(
      .CORE_ID(c), .THREADS(THREADS_PER_CORE), .WARPS(WARPS_PER_CORE), .NUM_REGS(NUM_REGS),
      .SMEM_BYTES(SMEM_BYTES), .STACK_DEPTH(STACK_DEPTH), .ICACHE_LINES(ICACHE_LINES),
      .DCACHE_LINES(DCACHE_LINES), .PIPELINED(PIPELINED), .ATOMICS(ATOMICS)
    ) u_core (
      .clk(clk), .rst_n(rst_n), .inv(core_inv), .start(core_start[c]),
      .blk_x(blk_x), .blk_y(blk_y), .blk_lin(blk_lin), .prog_base(prog_base), .entry_pc(entry_pc),
      .grid_x(grid_x), .grid_y(grid_y), .block_dim(block_dim), .arg_base(arg_base),
      .halt(core_halt), .busy(core_busy[c]),
      .flt_valid(flt_valid[c]), .flt_cause(flt_cause[c]), .flt_pc(flt_pc[c]), .flt_addr(flt_addr[c]),
      .flt_warp(flt_warp[c]), .flt_block(flt_block[c]), .issue(core_issue[c]),
      .m_req_valid(req_valid[c]), .m_req_ready(req_ready[c]), .m_req_write(req_write[c]),
      .m_req_lock(req_lock[c]), .m_req_addr(req_addr[c]), .m_req_len(req_len[c]),
      .m_req_wdata(req_wdata[c]), .m_req_wstrb(req_wstrb[c]), .m_resp_valid(resp_valid[c]),
      .m_resp_data(resp_data), .m_resp_last(resp_last), .m_resp_err(resp_err)
    );
  end

  // ---------------------------------------------------------------- AXI master
  prism_mem_arb #(.N(NREQ), .ID_W(AXI_ID_W)) u_arb (
    .clk(clk), .rst_n(rst_n),
    .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write), .req_lock(req_lock),
    .req_addr(req_addr), .req_len(req_len), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
    .resp_valid(resp_valid), .resp_data(resp_data), .resp_last(resp_last), .resp_err(resp_err),
    .idle(arb_idle),
    .m_axi_awid(m_axi_awid), .m_axi_awaddr(m_axi_awaddr), .m_axi_awlen(m_axi_awlen),
    .m_axi_awsize(m_axi_awsize), .m_axi_awburst(m_axi_awburst), .m_axi_awlock(m_axi_awlock),
    .m_axi_awcache(m_axi_awcache), .m_axi_awprot(m_axi_awprot), .m_axi_awqos(m_axi_awqos),
    .m_axi_awvalid(m_axi_awvalid), .m_axi_awready(m_axi_awready),
    .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb), .m_axi_wlast(m_axi_wlast),
    .m_axi_wvalid(m_axi_wvalid), .m_axi_wready(m_axi_wready),
    .m_axi_bid(m_axi_bid), .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid),
    .m_axi_bready(m_axi_bready),
    .m_axi_arid(m_axi_arid), .m_axi_araddr(m_axi_araddr), .m_axi_arlen(m_axi_arlen),
    .m_axi_arsize(m_axi_arsize), .m_axi_arburst(m_axi_arburst), .m_axi_arlock(m_axi_arlock),
    .m_axi_arcache(m_axi_arcache), .m_axi_arprot(m_axi_arprot), .m_axi_arqos(m_axi_arqos),
    .m_axi_arvalid(m_axi_arvalid), .m_axi_arready(m_axi_arready),
    .m_axi_rid(m_axi_rid), .m_axi_rdata(m_axi_rdata), .m_axi_rresp(m_axi_rresp),
    .m_axi_rlast(m_axi_rlast), .m_axi_rvalid(m_axi_rvalid), .m_axi_rready(m_axi_rready)
  );

  logic unused_csr_hi;
  assign unused_csr_hi = ^{s_axil_awaddr[31:CSR_AW], s_axil_araddr[31:CSR_AW]};
endmodule
`default_nettype wire
