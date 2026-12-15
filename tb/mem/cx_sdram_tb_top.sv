// cx_sdram_tb_top.sv: cx_sdram_ctrl + cx_sdram_model for tb/mem/test_cx_sdram.py. CLK_PS sets
// both (25 MHz is CX-1; 133 MHz, the part's CL2 limit, makes tRCD/tRP/tRC more than 1 clock).
`default_nettype none
module cx_sdram_tb_top #(
  parameter longint CLK_PS = 40_000,
  parameter int     IDW    = 4
) (
  input  logic           clk,
  input  logic           rst_n,
  input  logic [IDW-1:0] s_awid,
  input  logic [31:0]    s_awaddr,
  input  logic [7:0]     s_awlen,
  input  logic [2:0]     s_awsize,
  input  logic [1:0]     s_awburst,
  input  logic           s_awvalid,
  output logic           s_awready,
  input  logic [63:0]    s_wdata,
  input  logic [7:0]     s_wstrb,
  input  logic           s_wlast,
  input  logic           s_wvalid,
  output logic           s_wready,
  output logic [IDW-1:0] s_bid,
  output logic [1:0]     s_bresp,
  output logic           s_bvalid,
  input  logic           s_bready,
  input  logic [IDW-1:0] s_arid,
  input  logic [31:0]    s_araddr,
  input  logic [7:0]     s_arlen,
  input  logic [2:0]     s_arsize,
  input  logic [1:0]     s_arburst,
  input  logic           s_arvalid,
  output logic           s_arready,
  output logic [IDW-1:0] s_rid,
  output logic [63:0]    s_rdata,
  output logic [1:0]     s_rresp,
  output logic           s_rlast,
  output logic           s_rvalid,
  input  logic           s_rready,
  output logic           init_done,
  output int unsigned    viol,
  output int unsigned    refs,
  output int unsigned    rds,
  output int unsigned    wrs
);
  logic [31:0] dq_o, dq_i;
  logic        dq_oe, dq_oe_m, sclk, cke, cs_n, ras_n, cas_n, we_n, pwr_ok;
  logic [1:0]  ba;
  logic [12:0] a;
  logic [3:0]  dqm;
  always_ff @(posedge clk) pwr_ok <= rst_n;

  cx_sdram_ctrl #(.IDW(IDW), .CLK_PS(CLK_PS)) u_ctrl (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awsize(s_awsize),
    .s_awburst(s_awburst), .s_awvalid(s_awvalid), .s_awready(s_awready), .s_wdata(s_wdata),
    .s_wstrb(s_wstrb), .s_wlast(s_wlast), .s_wvalid(s_wvalid), .s_wready(s_wready),
    .s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready),
    .s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arsize(s_arsize),
    .s_arburst(s_arburst), .s_arvalid(s_arvalid), .s_arready(s_arready), .s_rid(s_rid),
    .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast), .s_rvalid(s_rvalid),
    .s_rready(s_rready),
    .sdram_clk(sclk), .sdram_cke(cke), .sdram_cs_n(cs_n), .sdram_ras_n(ras_n),
    .sdram_cas_n(cas_n), .sdram_we_n(we_n), .sdram_ba(ba), .sdram_a(a), .sdram_dqm(dqm),
    .sdram_dq_o(dq_o), .sdram_dq_oe(dq_oe), .sdram_dq_i(dq_i), .init_done(init_done));

  cx_sdram_model #(.CLK_PS(CLK_PS)) u_sdram (
    .clk(sclk), .pwr_ok(pwr_ok), .cke(cke), .cs_n(cs_n), .ras_n(ras_n), .cas_n(cas_n),
    .we_n(we_n), .ba(ba), .a(a), .dqm(dqm), .dq_i(dq_o), .dq_i_oe(dq_oe), .dq_o(dq_i),
    .dq_oe(dq_oe_m), .viol_count(viol), .ref_count(refs), .rd_count(rds), .wr_count(wrs),
    .mode_set(), .bd_we(1'b0), .bd_addr('0), .bd_wdata('0), .bd_rdata());
endmodule
`default_nettype wire
