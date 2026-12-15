// cx_mem_subsys.sv: the CX-1 memory hierarchy as one block (ADR 0007, docs/computer/MEMORY.md):
// hart 0's and hart 1's cx_l1_port (L1 I$ + L1 D$ each) and the shared cx_l2 with its
// maintenance CSRs. Hart 0 (in-order, M2 interface) is held with h0_stall; hart 1
// (vortex_ooo_core, no stall input) runs on a gated clock: the integrator feeds h1_core_clk_en
// into rtl/lib/cf_clk_gate.sv (ADR 0006). One AXI4 master leaves towards the crossbar; the
// CSR AXI4-Lite slave (0x1006_0000) comes back from it through axi2axil.
`default_nettype none
module cx_mem_subsys
  import cx_mem_pkg::*;
#(
  parameter int XLEN         = 64,
  parameter int L1I_BYTES    = 8192,
  parameter int L1D_BYTES    = 8192,
  parameter int L1_WAYS      = 2,
  parameter int LINE_BYTES   = 32,
  parameter int WB_DEPTH     = 4,
  parameter int INV_TAG_BITS = 4,
  parameter int L2_BYTES     = 65536,
  parameter int L2_WAYS      = 4,
  parameter int IDW          = 4
) (
  input  logic                   clk,
  input  logic                   rst_n,
  // ---- hart 0 (stall)
  input  logic                   h0_imem_req,
  input  logic [XLEN-1:0]        h0_imem_addr,
  output logic [31:0]            h0_imem_rdata,
  output logic                   h0_imem_err,
  input  logic                   h0_dmem_req,
  input  logic                   h0_dmem_we,
  input  logic [XLEN-1:0]        h0_dmem_addr,
  input  logic [1:0]             h0_dmem_size,
  input  logic [XLEN-1:0]        h0_dmem_wdata,
  output logic [XLEN-1:0]        h0_dmem_rdata,
  output logic                   h0_dmem_err,
  input  logic                   h0_fencei,
  output logic                   h0_stall,
  output logic                   h0_wb_err,
  // ---- hart 1 (clock enable, two fetch ports)
  input  logic [XLEN-1:0]        h1_imem_addr,
  output logic [31:0]            h1_imem_rdata,
  output logic                   h1_imem_err,
  input  logic [XLEN-1:0]        h1_imem_addr1,
  output logic [31:0]            h1_imem_rdata1,
  output logic                   h1_imem_err1,
  input  logic                   h1_dmem_req,
  input  logic                   h1_dmem_we,
  input  logic [XLEN-1:0]        h1_dmem_addr,
  input  logic [1:0]             h1_dmem_size,
  input  logic [XLEN-1:0]        h1_dmem_wdata,
  output logic [XLEN-1:0]        h1_dmem_rdata,
  output logic                   h1_dmem_err,
  input  logic                   h1_fencei,
  output logic                   h1_core_clk_en,
  output logic                   h1_wb_err,
  // ---- statistics (one-cycle pulses, index = hart)
  output logic [1:0]             stat_ihit,
  output logic [1:0]             stat_imiss,
  output logic [1:0]             stat_dhit,
  output logic [1:0]             stat_dmiss,
  input  logic                     s_axil_awvalid,
  output logic                     s_axil_awready,
  input  logic [11:0]              s_axil_awaddr,
  input  logic [2:0]               s_axil_awprot,
  input  logic                     s_axil_wvalid,
  output logic                     s_axil_wready,
  input  logic [31:0]              s_axil_wdata,
  input  logic [3:0]               s_axil_wstrb,
  output logic                     s_axil_bvalid,
  input  logic                     s_axil_bready,
  output logic [1:0]               s_axil_bresp,
  input  logic                     s_axil_arvalid,
  output logic                     s_axil_arready,
  input  logic [11:0]              s_axil_araddr,
  input  logic [2:0]               s_axil_arprot,
  output logic                     s_axil_rvalid,
  input  logic                     s_axil_rready,
  output logic [31:0]              s_axil_rdata,
  output logic [1:0]               s_axil_rresp,
  output logic [IDW-1:0]           m_awid,
  output logic [PA_W-1:0]          m_awaddr,
  output logic [7:0]               m_awlen,
  output logic [2:0]               m_awsize,
  output logic [1:0]               m_awburst,
  output logic                     m_awlock,
  output logic [3:0]               m_awcache,
  output logic [2:0]               m_awprot,
  output logic [3:0]               m_awqos,
  output logic                     m_awvalid,
  input  logic                     m_awready,
  output logic [XLEN-1:0]            m_wdata,
  output logic [XLEN/8-1:0]          m_wstrb,
  output logic                     m_wlast,
  output logic                     m_wvalid,
  input  logic                     m_wready,
  input  logic [IDW-1:0]           m_bid,
  input  logic [1:0]               m_bresp,
  input  logic                     m_bvalid,
  output logic                     m_bready,
  output logic [IDW-1:0]           m_arid,
  output logic [PA_W-1:0]          m_araddr,
  output logic [7:0]               m_arlen,
  output logic [2:0]               m_arsize,
  output logic [1:0]               m_arburst,
  output logic                     m_arlock,
  output logic [3:0]               m_arcache,
  output logic [2:0]               m_arprot,
  output logic [3:0]               m_arqos,
  output logic                     m_arvalid,
  input  logic                     m_arready,
  input  logic [IDW-1:0]           m_rid,
  input  logic [XLEN-1:0]            m_rdata,
  input  logic [1:0]               m_rresp,
  input  logic                     m_rlast,
  input  logic                     m_rvalid,
  output logic                     m_rready
);
  localparam int DW = XLEN;
  localparam int NP = 2;
  logic [NP-1:0]                 up_req_valid, up_req_ready, up_req_inst, up_resp_valid, up_inv_valid;
  logic [NP-1:0][1:0]            up_req_op;
  logic [NP-1:0][PA_W-1:0]       up_req_addr;
  logic [NP-1:0][2:0]            up_req_size;
  logic [NP-1:0][DW-1:0]         up_req_wdata;
  logic [NP-1:0][DW/8-1:0]       up_req_wstrb;
  logic [LINE_BYTES*8-1:0]       up_resp_data;
  logic                          up_resp_err;
  logic [PA_W-1:0]               up_inv_addr;
  logic                          up_inv_all;
  l2_op_e                        op0, op1;
  logic [31:0]                   unused_rdata1;
  logic                          unused_err1, unused_stall1, unused_ce0;

  cx_l1_port #(.XLEN(XLEN), .FETCH_PORTS(1), .L1I_BYTES(L1I_BYTES), .L1D_BYTES(L1D_BYTES),
               .L1_WAYS(L1_WAYS), .LINE_BYTES(LINE_BYTES), .WB_DEPTH(WB_DEPTH),
               .INV_TAG_BITS(INV_TAG_BITS)) u_port0 (
    .clk(clk), .rst_n(rst_n),
    .imem_req(h0_imem_req), .imem_addr(h0_imem_addr), .imem_rdata(h0_imem_rdata),
    .imem_err(h0_imem_err),
    .imem_addr1('0), .imem_rdata1(unused_rdata1), .imem_err1(unused_err1),
    .dmem_req(h0_dmem_req), .dmem_we(h0_dmem_we), .dmem_addr(h0_dmem_addr),
    .dmem_size(h0_dmem_size), .dmem_wdata(h0_dmem_wdata), .dmem_rdata(h0_dmem_rdata),
    .dmem_err(h0_dmem_err), .fencei(h0_fencei),
    .stall(h0_stall), .core_clk_en(unused_ce0), .wb_err(h0_wb_err),
    .inv_valid(up_inv_valid[0]), .inv_addr(up_inv_addr), .inv_all(up_inv_all),
    .l2_req_valid(up_req_valid[0]), .l2_req_ready(up_req_ready[0]), .l2_req_op(op0),
    .l2_req_addr(up_req_addr[0]), .l2_req_size(up_req_size[0]), .l2_req_wdata(up_req_wdata[0]),
    .l2_req_wstrb(up_req_wstrb[0]), .l2_req_inst(up_req_inst[0]),
    .l2_resp_valid(up_resp_valid[0]), .l2_resp_data(up_resp_data), .l2_resp_err(up_resp_err),
    .stat_ihit(stat_ihit[0]), .stat_imiss(stat_imiss[0]), .stat_dhit(stat_dhit[0]), .stat_dmiss(stat_dmiss[0]));
  assign up_req_op[0] = op0;

  cx_l1_port #(.XLEN(XLEN), .FETCH_PORTS(2), .L1I_BYTES(L1I_BYTES), .L1D_BYTES(L1D_BYTES),
               .L1_WAYS(L1_WAYS), .LINE_BYTES(LINE_BYTES), .WB_DEPTH(WB_DEPTH),
               .INV_TAG_BITS(INV_TAG_BITS)) u_port1 (
    .clk(clk), .rst_n(rst_n),
    .imem_req(1'b1), .imem_addr(h1_imem_addr), .imem_rdata(h1_imem_rdata), .imem_err(h1_imem_err),
    .imem_addr1(h1_imem_addr1), .imem_rdata1(h1_imem_rdata1), .imem_err1(h1_imem_err1),
    .dmem_req(h1_dmem_req), .dmem_we(h1_dmem_we), .dmem_addr(h1_dmem_addr),
    .dmem_size(h1_dmem_size), .dmem_wdata(h1_dmem_wdata), .dmem_rdata(h1_dmem_rdata),
    .dmem_err(h1_dmem_err), .fencei(h1_fencei),
    .stall(unused_stall1), .core_clk_en(h1_core_clk_en), .wb_err(h1_wb_err),
    .inv_valid(up_inv_valid[1]), .inv_addr(up_inv_addr), .inv_all(up_inv_all),
    .l2_req_valid(up_req_valid[1]), .l2_req_ready(up_req_ready[1]), .l2_req_op(op1),
    .l2_req_addr(up_req_addr[1]), .l2_req_size(up_req_size[1]), .l2_req_wdata(up_req_wdata[1]),
    .l2_req_wstrb(up_req_wstrb[1]), .l2_req_inst(up_req_inst[1]),
    .l2_resp_valid(up_resp_valid[1]), .l2_resp_data(up_resp_data), .l2_resp_err(up_resp_err),
    .stat_ihit(stat_ihit[1]), .stat_imiss(stat_imiss[1]), .stat_dhit(stat_dhit[1]), .stat_dmiss(stat_dmiss[1]));
  assign up_req_op[1] = op1;

  cx_l2 #(.SIZE_BYTES(L2_BYTES), .WAYS(L2_WAYS), .LINE_BYTES(LINE_BYTES), .DW(DW), .IDW(IDW)) u_l2 (
    .clk(clk), .rst_n(rst_n),
    .up_req_valid(up_req_valid), .up_req_ready(up_req_ready), .up_req_op(up_req_op),
    .up_req_addr(up_req_addr), .up_req_size(up_req_size), .up_req_wdata(up_req_wdata),
    .up_req_wstrb(up_req_wstrb), .up_req_inst(up_req_inst), .up_resp_valid(up_resp_valid),
    .up_resp_data(up_resp_data), .up_resp_err(up_resp_err), .up_inv_valid(up_inv_valid),
    .up_inv_addr(up_inv_addr), .up_inv_all(up_inv_all),
    .s_axil_awvalid(s_axil_awvalid),
    .s_axil_awready(s_axil_awready),
    .s_axil_awaddr(s_axil_awaddr),
    .s_axil_awprot(s_axil_awprot),
    .s_axil_wvalid(s_axil_wvalid),
    .s_axil_wready(s_axil_wready),
    .s_axil_wdata(s_axil_wdata),
    .s_axil_wstrb(s_axil_wstrb),
    .s_axil_bvalid(s_axil_bvalid),
    .s_axil_bready(s_axil_bready),
    .s_axil_bresp(s_axil_bresp),
    .s_axil_arvalid(s_axil_arvalid),
    .s_axil_arready(s_axil_arready),
    .s_axil_araddr(s_axil_araddr),
    .s_axil_arprot(s_axil_arprot),
    .s_axil_rvalid(s_axil_rvalid),
    .s_axil_rready(s_axil_rready),
    .s_axil_rdata(s_axil_rdata),
    .s_axil_rresp(s_axil_rresp),
    .m_awid(m_awid),
    .m_awaddr(m_awaddr),
    .m_awlen(m_awlen),
    .m_awsize(m_awsize),
    .m_awburst(m_awburst),
    .m_awlock(m_awlock),
    .m_awcache(m_awcache),
    .m_awprot(m_awprot),
    .m_awqos(m_awqos),
    .m_awvalid(m_awvalid),
    .m_awready(m_awready),
    .m_wdata(m_wdata),
    .m_wstrb(m_wstrb),
    .m_wlast(m_wlast),
    .m_wvalid(m_wvalid),
    .m_wready(m_wready),
    .m_bid(m_bid),
    .m_bresp(m_bresp),
    .m_bvalid(m_bvalid),
    .m_bready(m_bready),
    .m_arid(m_arid),
    .m_araddr(m_araddr),
    .m_arlen(m_arlen),
    .m_arsize(m_arsize),
    .m_arburst(m_arburst),
    .m_arlock(m_arlock),
    .m_arcache(m_arcache),
    .m_arprot(m_arprot),
    .m_arqos(m_arqos),
    .m_arvalid(m_arvalid),
    .m_arready(m_arready),
    .m_rid(m_rid),
    .m_rdata(m_rdata),
    .m_rresp(m_rresp),
    .m_rlast(m_rlast),
    .m_rvalid(m_rvalid),
    .m_rready(m_rready)
  );

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{unused_rdata1, unused_err1, unused_stall1, unused_ce0};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
`default_nettype wire
