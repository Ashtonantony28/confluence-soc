// cx_mem_tb_top.sv: CX-1 memory-hierarchy testbench top (cocotb drives the two harts' core
// ports; tb/mem/test_cx_mem.py). cx_mem_subsys -> confluence_xbar -> boot ROM, on-chip SRAM,
// SDRAM controller + cx_sdram_model, a side-effect device (cx_tb_dev, in UART0's window) and,
// through axi2axil, the L2's own maintenance CSRs, exactly as the cores reach them on CX-1.
// Hart 1's clock gate (cf_clk_gate) is instantiated so its gated clock can be observed.
`default_nettype none
module cx_mem_tb_top #(
  parameter string ROM_FILE = "",
  parameter int    INV_TAG_BITS = 4,
  parameter int    WB_DEPTH = 4
) (
  input  logic        clk,
  input  logic        rst_n,
  // hart 0
  input  logic [63:0] h0_imem_addr,
  output logic [31:0] h0_imem_rdata,
  output logic        h0_imem_err,
  input  logic        h0_dmem_req,
  input  logic        h0_dmem_we,
  input  logic [63:0] h0_dmem_addr,
  input  logic [1:0]  h0_dmem_size,
  input  logic [63:0] h0_dmem_wdata,
  output logic [63:0] h0_dmem_rdata,
  output logic        h0_dmem_err,
  input  logic        h0_fencei,
  output logic        h0_stall,
  output logic        h0_wb_err,
  // hart 1
  input  logic [63:0] h1_imem_addr,
  output logic [31:0] h1_imem_rdata,
  output logic        h1_imem_err,
  input  logic [63:0] h1_imem_addr1,
  output logic [31:0] h1_imem_rdata1,
  output logic        h1_imem_err1,
  input  logic        h1_dmem_req,
  input  logic        h1_dmem_we,
  input  logic [63:0] h1_dmem_addr,
  input  logic [1:0]  h1_dmem_size,
  input  logic [63:0] h1_dmem_wdata,
  output logic [63:0] h1_dmem_rdata,
  output logic        h1_dmem_err,
  input  logic        h1_fencei,
  output logic        h1_core_clk_en,
  output logic        h1_gclk,
  output logic        h1_wb_err,
  // observation
  output logic [1:0]  stat_ihit,
  output logic [1:0]  stat_imiss,
  output logic [1:0]  stat_dhit,
  output logic [1:0]  stat_dmiss,
  output int unsigned sd_viol,
  output int unsigned sd_refs,
  output logic        sd_init_done,
  output logic [31:0] pop_cnt0,
  output logic [31:0] pop_cnt1,
  output logic [31:0] push_cnt0,
  output logic [31:0] push_cnt1,
  output logic [31:0] push_sum0,
  output logic [31:0] push_sum1,
  // SDRAM backdoor (word address {bank,row,col})
  input  logic        bd_we,
  input  logic [24:0] bd_addr,
  input  logic [31:0] bd_wdata,
  output logic [31:0] bd_rdata
);
  localparam int NS = 5, MIDW = 4, SIDW = MIDW + 1;
  localparam logic [NS-1:0][31:0] S_BASE = {32'h1006_0000, 32'h1000_0000, 32'h8000_0000, 32'h0800_0000, 32'h0000_0000};
  localparam logic [NS-1:0][31:0] S_MASK = {32'hFFFF_F000, 32'hFFFF_F000, 32'hF800_0000, 32'hFFFF_0000, 32'hFFFF_8000};

  logic [MIDW-1:0] m_awid;
  logic [31:0] m_awaddr;
  logic [7:0] m_awlen;
  logic [2:0] m_awsize;
  logic [1:0] m_awburst;
  logic  m_awlock;
  logic [3:0] m_awcache;
  logic [2:0] m_awprot;
  logic [3:0] m_awqos;
  logic  m_awvalid;
  logic  m_awready;
  logic [63:0] m_wdata;
  logic [7:0] m_wstrb;
  logic  m_wlast;
  logic  m_wvalid;
  logic  m_wready;
  logic [MIDW-1:0] m_bid;
  logic [1:0] m_bresp;
  logic  m_bvalid;
  logic  m_bready;
  logic [MIDW-1:0] m_arid;
  logic [31:0] m_araddr;
  logic [7:0] m_arlen;
  logic [2:0] m_arsize;
  logic [1:0] m_arburst;
  logic  m_arlock;
  logic [3:0] m_arcache;
  logic [2:0] m_arprot;
  logic [3:0] m_arqos;
  logic  m_arvalid;
  logic  m_arready;
  logic [MIDW-1:0] m_rid;
  logic [63:0] m_rdata;
  logic [1:0] m_rresp;
  logic  m_rlast;
  logic  m_rvalid;
  logic  m_rready;
  logic [NS-1:0][SIDW-1:0] s_awid;
  logic [NS-1:0][31:0] s_awaddr;
  logic [NS-1:0][7:0] s_awlen;
  logic [NS-1:0][2:0] s_awsize;
  logic [NS-1:0][1:0] s_awburst;
  logic [NS-1:0] s_awlock;
  logic [NS-1:0][3:0] s_awcache;
  logic [NS-1:0][2:0] s_awprot;
  logic [NS-1:0][3:0] s_awqos;
  logic [NS-1:0] s_awvalid;
  logic [NS-1:0] s_awready;
  logic [NS-1:0][63:0] s_wdata;
  logic [NS-1:0][7:0] s_wstrb;
  logic [NS-1:0] s_wlast;
  logic [NS-1:0] s_wvalid;
  logic [NS-1:0] s_wready;
  logic [NS-1:0][SIDW-1:0] s_bid;
  logic [NS-1:0][1:0] s_bresp;
  logic [NS-1:0] s_bvalid;
  logic [NS-1:0] s_bready;
  logic [NS-1:0][SIDW-1:0] s_arid;
  logic [NS-1:0][31:0] s_araddr;
  logic [NS-1:0][7:0] s_arlen;
  logic [NS-1:0][2:0] s_arsize;
  logic [NS-1:0][1:0] s_arburst;
  logic [NS-1:0] s_arlock;
  logic [NS-1:0][3:0] s_arcache;
  logic [NS-1:0][2:0] s_arprot;
  logic [NS-1:0][3:0] s_arqos;
  logic [NS-1:0] s_arvalid;
  logic [NS-1:0] s_arready;
  logic [NS-1:0][SIDW-1:0] s_rid;
  logic [NS-1:0][63:0] s_rdata;
  logic [NS-1:0][1:0] s_rresp;
  logic [NS-1:0] s_rlast;
  logic [NS-1:0] s_rvalid;
  logic [NS-1:0] s_rready;
  logic [31:0] dev_awaddr;
  logic [2:0] dev_awprot;
  logic  dev_awvalid;
  logic  dev_awready;
  logic [31:0] dev_wdata;
  logic [3:0] dev_wstrb;
  logic  dev_wvalid;
  logic  dev_wready;
  logic [1:0] dev_bresp;
  logic  dev_bvalid;
  logic  dev_bready;
  logic [31:0] dev_araddr;
  logic [2:0] dev_arprot;
  logic  dev_arvalid;
  logic  dev_arready;
  logic [31:0] dev_rdata;
  logic [1:0] dev_rresp;
  logic  dev_rvalid;
  logic  dev_rready;
  logic [31:0] l2c_awaddr;
  logic [2:0] l2c_awprot;
  logic  l2c_awvalid;
  logic  l2c_awready;
  logic [31:0] l2c_wdata;
  logic [3:0] l2c_wstrb;
  logic  l2c_wvalid;
  logic  l2c_wready;
  logic [1:0] l2c_bresp;
  logic  l2c_bvalid;
  logic  l2c_bready;
  logic [31:0] l2c_araddr;
  logic [2:0] l2c_arprot;
  logic  l2c_arvalid;
  logic  l2c_arready;
  logic [31:0] l2c_rdata;
  logic [1:0] l2c_rresp;
  logic  l2c_rvalid;
  logic  l2c_rready;

  cx_mem_subsys #(.IDW(MIDW), .INV_TAG_BITS(INV_TAG_BITS), .WB_DEPTH(WB_DEPTH)) u_mem (
    .clk(clk), .rst_n(rst_n),
    .h0_imem_req(1'b1), .h0_imem_addr(h0_imem_addr), .h0_imem_rdata(h0_imem_rdata), .h0_imem_err(h0_imem_err),
    .h0_dmem_req(h0_dmem_req), .h0_dmem_we(h0_dmem_we), .h0_dmem_addr(h0_dmem_addr),
    .h0_dmem_size(h0_dmem_size), .h0_dmem_wdata(h0_dmem_wdata), .h0_dmem_rdata(h0_dmem_rdata),
    .h0_dmem_err(h0_dmem_err), .h0_fencei(h0_fencei), .h0_stall(h0_stall), .h0_wb_err(h0_wb_err),
    .h1_imem_addr(h1_imem_addr), .h1_imem_rdata(h1_imem_rdata), .h1_imem_err(h1_imem_err),
    .h1_imem_addr1(h1_imem_addr1), .h1_imem_rdata1(h1_imem_rdata1), .h1_imem_err1(h1_imem_err1),
    .h1_dmem_req(h1_dmem_req), .h1_dmem_we(h1_dmem_we), .h1_dmem_addr(h1_dmem_addr),
    .h1_dmem_size(h1_dmem_size), .h1_dmem_wdata(h1_dmem_wdata), .h1_dmem_rdata(h1_dmem_rdata),
    .h1_dmem_err(h1_dmem_err), .h1_fencei(h1_fencei), .h1_core_clk_en(h1_core_clk_en),
    .h1_wb_err(h1_wb_err),
    .stat_ihit(stat_ihit), .stat_imiss(stat_imiss), .stat_dhit(stat_dhit), .stat_dmiss(stat_dmiss),
    .s_axil_awvalid(l2c_awvalid), .s_axil_awready(l2c_awready), .s_axil_awaddr(l2c_awaddr[11:0]),
    .s_axil_awprot(l2c_awprot), .s_axil_wvalid(l2c_wvalid), .s_axil_wready(l2c_wready),
    .s_axil_wdata(l2c_wdata), .s_axil_wstrb(l2c_wstrb), .s_axil_bvalid(l2c_bvalid),
    .s_axil_bready(l2c_bready), .s_axil_bresp(l2c_bresp), .s_axil_arvalid(l2c_arvalid),
    .s_axil_arready(l2c_arready), .s_axil_araddr(l2c_araddr[11:0]), .s_axil_arprot(l2c_arprot),
    .s_axil_rvalid(l2c_rvalid), .s_axil_rready(l2c_rready), .s_axil_rdata(l2c_rdata),
    .s_axil_rresp(l2c_rresp),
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

  cf_clk_gate u_h1_gate (.clk(clk), .en(h1_core_clk_en), .gclk(h1_gclk));

  confluence_xbar #(.NM(1), .NS(NS), .AW(32), .DW(64), .MIDW(MIDW), .MAX_OUT(4),
                    .S_BASE(S_BASE), .S_MASK(S_MASK)) u_xbar (
    .clk(clk), .rst_n(rst_n),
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
    .m_rready(m_rready),
    .s_awid(s_awid),
    .s_awaddr(s_awaddr),
    .s_awlen(s_awlen),
    .s_awsize(s_awsize),
    .s_awburst(s_awburst),
    .s_awlock(s_awlock),
    .s_awcache(s_awcache),
    .s_awprot(s_awprot),
    .s_awqos(s_awqos),
    .s_awvalid(s_awvalid),
    .s_awready(s_awready),
    .s_wdata(s_wdata),
    .s_wstrb(s_wstrb),
    .s_wlast(s_wlast),
    .s_wvalid(s_wvalid),
    .s_wready(s_wready),
    .s_bid(s_bid),
    .s_bresp(s_bresp),
    .s_bvalid(s_bvalid),
    .s_bready(s_bready),
    .s_arid(s_arid),
    .s_araddr(s_araddr),
    .s_arlen(s_arlen),
    .s_arsize(s_arsize),
    .s_arburst(s_arburst),
    .s_arlock(s_arlock),
    .s_arcache(s_arcache),
    .s_arprot(s_arprot),
    .s_arqos(s_arqos),
    .s_arvalid(s_arvalid),
    .s_arready(s_arready),
    .s_rid(s_rid),
    .s_rdata(s_rdata),
    .s_rresp(s_rresp),
    .s_rlast(s_rlast),
    .s_rvalid(s_rvalid),
    .s_rready(s_rready)
  );

  cx_bootrom_axi #(.IDW(SIDW), .INIT_FILE(ROM_FILE)) u_cx_bootrom_axi_0 (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid[0]),
    .s_awaddr(s_awaddr[0]),
    .s_awlen(s_awlen[0]),
    .s_awsize(s_awsize[0]),
    .s_awburst(s_awburst[0]),
    .s_awvalid(s_awvalid[0]),
    .s_awready(s_awready[0]),
    .s_wdata(s_wdata[0]),
    .s_wstrb(s_wstrb[0]),
    .s_wlast(s_wlast[0]),
    .s_wvalid(s_wvalid[0]),
    .s_wready(s_wready[0]),
    .s_bid(s_bid[0]),
    .s_bresp(s_bresp[0]),
    .s_bvalid(s_bvalid[0]),
    .s_bready(s_bready[0]),
    .s_arid(s_arid[0]),
    .s_araddr(s_araddr[0]),
    .s_arlen(s_arlen[0]),
    .s_arsize(s_arsize[0]),
    .s_arburst(s_arburst[0]),
    .s_arvalid(s_arvalid[0]),
    .s_arready(s_arready[0]),
    .s_rid(s_rid[0]),
    .s_rdata(s_rdata[0]),
    .s_rresp(s_rresp[0]),
    .s_rlast(s_rlast[0]),
    .s_rvalid(s_rvalid[0]),
    .s_rready(s_rready[0])
  );

  cx_sram_axi #(.IDW(SIDW)) u_cx_sram_axi_1 (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid[1]),
    .s_awaddr(s_awaddr[1]),
    .s_awlen(s_awlen[1]),
    .s_awsize(s_awsize[1]),
    .s_awburst(s_awburst[1]),
    .s_awvalid(s_awvalid[1]),
    .s_awready(s_awready[1]),
    .s_wdata(s_wdata[1]),
    .s_wstrb(s_wstrb[1]),
    .s_wlast(s_wlast[1]),
    .s_wvalid(s_wvalid[1]),
    .s_wready(s_wready[1]),
    .s_bid(s_bid[1]),
    .s_bresp(s_bresp[1]),
    .s_bvalid(s_bvalid[1]),
    .s_bready(s_bready[1]),
    .s_arid(s_arid[1]),
    .s_araddr(s_araddr[1]),
    .s_arlen(s_arlen[1]),
    .s_arsize(s_arsize[1]),
    .s_arburst(s_arburst[1]),
    .s_arvalid(s_arvalid[1]),
    .s_arready(s_arready[1]),
    .s_rid(s_rid[1]),
    .s_rdata(s_rdata[1]),
    .s_rresp(s_rresp[1]),
    .s_rlast(s_rlast[1]),
    .s_rvalid(s_rvalid[1]),
    .s_rready(s_rready[1])
  );

  logic [31:0] sd_dq_o, sd_dq_i;
  logic        sd_dq_oe, sd_clk, sd_cke, sd_cs_n, sd_ras_n, sd_cas_n, sd_we_n, sd_dq_oe_m;
  logic [1:0]  sd_ba;
  logic [12:0] sd_a;
  logic [3:0]  sd_dqm;
  cx_sdram_ctrl #(.IDW(SIDW)) u_cx_sdram_ctrl_2 (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid[2]),
    .s_awaddr(s_awaddr[2]),
    .s_awlen(s_awlen[2]),
    .s_awsize(s_awsize[2]),
    .s_awburst(s_awburst[2]),
    .s_awvalid(s_awvalid[2]),
    .s_awready(s_awready[2]),
    .s_wdata(s_wdata[2]),
    .s_wstrb(s_wstrb[2]),
    .s_wlast(s_wlast[2]),
    .s_wvalid(s_wvalid[2]),
    .s_wready(s_wready[2]),
    .s_bid(s_bid[2]),
    .s_bresp(s_bresp[2]),
    .s_bvalid(s_bvalid[2]),
    .s_bready(s_bready[2]),
    .s_arid(s_arid[2]),
    .s_araddr(s_araddr[2]),
    .s_arlen(s_arlen[2]),
    .s_arsize(s_arsize[2]),
    .s_arburst(s_arburst[2]),
    .s_arvalid(s_arvalid[2]),
    .s_arready(s_arready[2]),
    .s_rid(s_rid[2]),
    .s_rdata(s_rdata[2]),
    .s_rresp(s_rresp[2]),
    .s_rlast(s_rlast[2]),
    .s_rvalid(s_rvalid[2]),
    .s_rready(s_rready[2]),
    .sdram_clk(sd_clk), .sdram_cke(sd_cke), .sdram_cs_n(sd_cs_n), .sdram_ras_n(sd_ras_n),
    .sdram_cas_n(sd_cas_n), .sdram_we_n(sd_we_n), .sdram_ba(sd_ba), .sdram_a(sd_a),
    .sdram_dqm(sd_dqm), .sdram_dq_o(sd_dq_o), .sdram_dq_oe(sd_dq_oe), .sdram_dq_i(sd_dq_i),
    .init_done(sd_init_done)
  );

  // the controller's pins are defined from the first clock edge in reset on
  logic pwr_ok;
  always_ff @(posedge clk) pwr_ok <= rst_n;
  cx_sdram_model u_sdram (
    .clk(sd_clk), .pwr_ok(pwr_ok), .cke(sd_cke), .cs_n(sd_cs_n), .ras_n(sd_ras_n), .cas_n(sd_cas_n), .we_n(sd_we_n),
    .ba(sd_ba), .a(sd_a), .dqm(sd_dqm), .dq_i(sd_dq_o), .dq_i_oe(sd_dq_oe), .dq_o(sd_dq_i),
    .dq_oe(sd_dq_oe_m), .viol_count(sd_viol), .ref_count(sd_refs), .rd_count(), .wr_count(),
    .mode_set(), .bd_we(bd_we), .bd_addr(bd_addr), .bd_wdata(bd_wdata), .bd_rdata(bd_rdata));

  axi2axil #(.AW(32), .DW(64), .LDW(32), .IDW(SIDW)) u_a2l_dev (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid[3]),
    .s_awaddr(s_awaddr[3]),
    .s_awlen(s_awlen[3]),
    .s_awsize(s_awsize[3]),
    .s_awburst(s_awburst[3]),
    .s_awprot(s_awprot[3]),
    .s_awvalid(s_awvalid[3]),
    .s_awready(s_awready[3]),
    .s_wdata(s_wdata[3]),
    .s_wstrb(s_wstrb[3]),
    .s_wvalid(s_wvalid[3]),
    .s_wready(s_wready[3]),
    .s_bid(s_bid[3]),
    .s_bresp(s_bresp[3]),
    .s_bvalid(s_bvalid[3]),
    .s_bready(s_bready[3]),
    .s_arid(s_arid[3]),
    .s_araddr(s_araddr[3]),
    .s_arlen(s_arlen[3]),
    .s_arsize(s_arsize[3]),
    .s_arburst(s_arburst[3]),
    .s_arprot(s_arprot[3]),
    .s_arvalid(s_arvalid[3]),
    .s_arready(s_arready[3]),
    .s_rid(s_rid[3]),
    .s_rdata(s_rdata[3]),
    .s_rresp(s_rresp[3]),
    .s_rlast(s_rlast[3]),
    .s_rvalid(s_rvalid[3]),
    .s_rready(s_rready[3]),
    .m_awaddr(dev_awaddr),
    .m_awprot(dev_awprot),
    .m_awvalid(dev_awvalid),
    .m_awready(dev_awready),
    .m_wdata(dev_wdata),
    .m_wstrb(dev_wstrb),
    .m_wvalid(dev_wvalid),
    .m_wready(dev_wready),
    .m_bresp(dev_bresp),
    .m_bvalid(dev_bvalid),
    .m_bready(dev_bready),
    .m_araddr(dev_araddr),
    .m_arprot(dev_arprot),
    .m_arvalid(dev_arvalid),
    .m_arready(dev_arready),
    .m_rdata(dev_rdata),
    .m_rresp(dev_rresp),
    .m_rvalid(dev_rvalid),
    .m_rready(dev_rready)
  );

  cx_tb_dev u_dev (
    .clk(clk), .rst_n(rst_n),
    .awaddr(dev_awaddr), .awvalid(dev_awvalid), .awready(dev_awready), .wdata(dev_wdata),
    .wstrb(dev_wstrb), .wvalid(dev_wvalid), .wready(dev_wready), .bresp(dev_bresp),
    .bvalid(dev_bvalid), .bready(dev_bready), .araddr(dev_araddr), .arvalid(dev_arvalid),
    .arready(dev_arready), .rdata(dev_rdata), .rresp(dev_rresp), .rvalid(dev_rvalid),
    .rready(dev_rready), .pop_cnt0(pop_cnt0), .pop_cnt1(pop_cnt1), .push_cnt0(push_cnt0),
    .push_cnt1(push_cnt1), .push_sum0(push_sum0), .push_sum1(push_sum1));

  axi2axil #(.AW(32), .DW(64), .LDW(32), .IDW(SIDW)) u_a2l_l2c (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid[4]),
    .s_awaddr(s_awaddr[4]),
    .s_awlen(s_awlen[4]),
    .s_awsize(s_awsize[4]),
    .s_awburst(s_awburst[4]),
    .s_awprot(s_awprot[4]),
    .s_awvalid(s_awvalid[4]),
    .s_awready(s_awready[4]),
    .s_wdata(s_wdata[4]),
    .s_wstrb(s_wstrb[4]),
    .s_wvalid(s_wvalid[4]),
    .s_wready(s_wready[4]),
    .s_bid(s_bid[4]),
    .s_bresp(s_bresp[4]),
    .s_bvalid(s_bvalid[4]),
    .s_bready(s_bready[4]),
    .s_arid(s_arid[4]),
    .s_araddr(s_araddr[4]),
    .s_arlen(s_arlen[4]),
    .s_arsize(s_arsize[4]),
    .s_arburst(s_arburst[4]),
    .s_arprot(s_arprot[4]),
    .s_arvalid(s_arvalid[4]),
    .s_arready(s_arready[4]),
    .s_rid(s_rid[4]),
    .s_rdata(s_rdata[4]),
    .s_rresp(s_rresp[4]),
    .s_rlast(s_rlast[4]),
    .s_rvalid(s_rvalid[4]),
    .s_rready(s_rready[4]),
    .m_awaddr(l2c_awaddr),
    .m_awprot(l2c_awprot),
    .m_awvalid(l2c_awvalid),
    .m_awready(l2c_awready),
    .m_wdata(l2c_wdata),
    .m_wstrb(l2c_wstrb),
    .m_wvalid(l2c_wvalid),
    .m_wready(l2c_wready),
    .m_bresp(l2c_bresp),
    .m_bvalid(l2c_bvalid),
    .m_bready(l2c_bready),
    .m_araddr(l2c_araddr),
    .m_arprot(l2c_arprot),
    .m_arvalid(l2c_arvalid),
    .m_arready(l2c_arready),
    .m_rdata(l2c_rdata),
    .m_rresp(l2c_rresp),
    .m_rvalid(l2c_rvalid),
    .m_rready(l2c_rready)
  );

endmodule
`default_nettype wire
