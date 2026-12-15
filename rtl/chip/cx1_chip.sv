// cx1_chip.sv: CX-1, the main chip of the Ferrite computer (ADR 0010, docs/computer/INTEGRATION.md).
//
//   hart 0  Vortex-V vortex_core PRIV=1 (M/S/U, Sv39, RV64IMAC)  --+
//   hart 1  Vortex-V vortex_ooo_core WIDTH=2 + Xmlacc (gated clk) --+-- cx_mem_subsys (L1s + L2)
//                                                                        | AXI4 master 0
//   Prism GPU (cx_prism) ---------------------------------- AXI4 master 1 |
//   NanoXL fetch / DMA0 / DMA1 (128-bit, via cx_axi_dnsize) - masters 2-4 +-- confluence_xbar 64-bit
//   display engine (inside cx_periph_subsystem) ----------- master 5      |
//        slaves: DTB ROM, boot ROM, SRAM, L2 CSRs, GPU CSRs, NPU CSRs, SDRAM ctrl, peripherals
//
// Ports are the Ferrite SPEC v0.4 sec. 8 signals (pinout-lqfp176.csv), bidirectionals split into
// _o / _oe / _i for the pad ring that comes later. One clock (CLK25), one reset (RST_N:
// asynchronous assert, synchronous deassert through cx_reset_sync; sys_ctrl 0x7777 resets too).
// GPU and NPU sit behind parameters (default present, SPEC 7); with GPU/NPU = 0 their windows
// answer DECERR and their masters stay idle (a faster model for OS boots).
`default_nettype none
module cx1_chip
  import cx_chip_pkg::*;
#(
  parameter bit    GPU          = 1'b1,
  parameter bit    NPU          = 1'b1,
  parameter string BOOTROM_FILE = "",
  parameter string DTB_FILE     = "",
  parameter int    SDRAM_INIT_US = 100      // power-up NOP time (datasheet 100 us; sims may shorten)
) (
  input  logic        clk25,
  input  logic        rst_n_pad,
  input  logic [1:0]  boot,
  // ---- SDRAM (2 x16 parts, 32 bits)
  output logic        sd_clk,
  output logic        sd_cke,
  output logic        sd_cs_n,
  output logic        sd_ras_n,
  output logic        sd_cas_n,
  output logic        sd_we_n,
  output logic [1:0]  sd_ba,
  output logic [12:0] sd_a,
  output logic [3:0]  sd_dqm,
  output logic [31:0] sd_dq_o,
  output logic        sd_dq_oe,
  input  logic [31:0] sd_dq_i,
  // ---- display (RGB565 + syncs, to the TFP410)
  output logic [4:0]  lcd_r,
  output logic [5:0]  lcd_g,
  output logic [4:0]  lcd_b,
  output logic        lcd_hs,
  output logic        lcd_vs,
  output logic        lcd_de,
  output logic        lcd_pclk,
  // ---- UARTs
  output logic        uart0_tx,
  input  logic        uart0_rx,
  output logic        uart1_tx,
  input  logic        uart1_rx,
  // ---- SPI
  output logic        spi0_sck,
  output logic        spi0_mosi,
  input  logic        spi0_miso,
  output logic        spi0_cs0_n,
  output logic        spi1_sck,
  output logic        spi1_mosi,
  input  logic        spi1_miso,
  output logic        spi1_cs0_n,
  output logic        spi2_sck,
  output logic        spi2_mosi,
  input  logic        spi2_miso,
  output logic        spi2_cs0_n,
  output logic        spi2_cs1_n,
  // ---- I2C (open drain: _o is 0, _oe pulls low)
  output logic        i2c0_scl_o,
  output logic        i2c0_scl_oe,
  input  logic        i2c0_scl_i,
  output logic        i2c0_sda_o,
  output logic        i2c0_sda_oe,
  input  logic        i2c0_sda_i,
  // ---- I2S
  output logic        i2s_bclk,
  output logic        i2s_lrck,
  output logic        i2s_dout,
  // ---- board interrupts
  input  logic        usb_int_n,
  input  logic        eth_int_n,
  // ---- GPIO
  output logic [15:0] gpio_o,
  output logic [15:0] gpio_oe,
  input  logic [15:0] gpio_i,
  output logic [15:0] gpio_pue,
  output logic [15:0] gpio_ds,
  // ---- JTAG (reserved for a future debug module: TDO is never driven)
  input  logic        jtag_tck,
  input  logic        jtag_tms,
  input  logic        jtag_tdi,
  output logic        jtag_tdo_o,
  output logic        jtag_tdo_oe
);
  localparam int XLEN = 64;
  localparam int NDW  = 128;                  // NanoXL master data width

  logic clk;
  assign clk = clk25;

  // =============================================================== reset
  logic rst_n, test_reset;
  cx_reset_sync u_rst (.clk(clk), .rst_n_i(rst_n_pad), .soft_rst(test_reset), .rst_n_o(rst_n));

  // =============================================================== crossbar ports
  logic [NM-1:0][MIDW-1:0] m_awid, m_bid, m_arid, m_rid;
  logic [NM-1:0][AW-1:0]   m_awaddr, m_araddr;
  logic [NM-1:0][7:0]      m_awlen, m_arlen;
  logic [NM-1:0][2:0]      m_awsize, m_arsize, m_awprot, m_arprot;
  logic [NM-1:0][1:0]      m_awburst, m_arburst, m_bresp, m_rresp;
  logic [NM-1:0]           m_awlock, m_arlock;
  logic [NM-1:0][3:0]      m_awcache, m_arcache, m_awqos, m_arqos;
  logic [NM-1:0]           m_awvalid, m_awready, m_wlast, m_wvalid, m_wready, m_bvalid, m_bready;
  logic [NM-1:0]           m_arvalid, m_arready, m_rlast, m_rvalid, m_rready;
  logic [NM-1:0][DW-1:0]   m_wdata, m_rdata;
  logic [NM-1:0][DW/8-1:0] m_wstrb;

  logic [NS-1:0][SIDW-1:0] s_awid, s_bid, s_arid, s_rid;
  logic [NS-1:0][AW-1:0]   s_awaddr, s_araddr;
  logic [NS-1:0][7:0]      s_awlen, s_arlen;
  logic [NS-1:0][2:0]      s_awsize, s_arsize, s_awprot, s_arprot;
  logic [NS-1:0][1:0]      s_awburst, s_arburst, s_bresp, s_rresp;
  logic [NS-1:0]           s_awlock, s_arlock;
  logic [NS-1:0][3:0]      s_awcache, s_arcache, s_awqos, s_arqos;
  logic [NS-1:0]           s_awvalid, s_awready, s_wlast, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [NS-1:0]           s_arvalid, s_arready, s_rlast, s_rvalid, s_rready;
  logic [NS-1:0][DW-1:0]   s_wdata, s_rdata;
  logic [NS-1:0][DW/8-1:0] s_wstrb;

  confluence_xbar #(.NM(NM), .NS(NS), .AW(AW), .DW(DW), .MIDW(MIDW), .MAX_OUT(4),
                    .S_BASE(S_BASE), .S_MASK(S_MASK)) u_xbar (
    .clk(clk), .rst_n(rst_n),
    .m_awid(m_awid), .m_awaddr(m_awaddr), .m_awlen(m_awlen), .m_awsize(m_awsize),
    .m_awburst(m_awburst), .m_awlock(m_awlock), .m_awcache(m_awcache), .m_awprot(m_awprot),
    .m_awqos(m_awqos), .m_awvalid(m_awvalid), .m_awready(m_awready), .m_wdata(m_wdata),
    .m_wstrb(m_wstrb), .m_wlast(m_wlast), .m_wvalid(m_wvalid), .m_wready(m_wready),
    .m_bid(m_bid), .m_bresp(m_bresp), .m_bvalid(m_bvalid), .m_bready(m_bready),
    .m_arid(m_arid), .m_araddr(m_araddr), .m_arlen(m_arlen), .m_arsize(m_arsize),
    .m_arburst(m_arburst), .m_arlock(m_arlock), .m_arcache(m_arcache), .m_arprot(m_arprot),
    .m_arqos(m_arqos), .m_arvalid(m_arvalid), .m_arready(m_arready), .m_rid(m_rid),
    .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast), .m_rvalid(m_rvalid),
    .m_rready(m_rready),
    .s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awsize(s_awsize),
    .s_awburst(s_awburst), .s_awlock(s_awlock), .s_awcache(s_awcache), .s_awprot(s_awprot),
    .s_awqos(s_awqos), .s_awvalid(s_awvalid), .s_awready(s_awready), .s_wdata(s_wdata),
    .s_wstrb(s_wstrb), .s_wlast(s_wlast), .s_wvalid(s_wvalid), .s_wready(s_wready),
    .s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready),
    .s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arsize(s_arsize),
    .s_arburst(s_arburst), .s_arlock(s_arlock), .s_arcache(s_arcache), .s_arprot(s_arprot),
    .s_arqos(s_arqos), .s_arvalid(s_arvalid), .s_arready(s_arready), .s_rid(s_rid),
    .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast), .s_rvalid(s_rvalid),
    .s_rready(s_rready));

  // Slave-side signals that the simple slaves do not take (lock, cache, qos; prot for memories)
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_s;
  assign unused_s = ^{s_awlock, s_arlock, s_awcache, s_arcache, s_awqos, s_arqos, s_awprot,
                      s_arprot};
  /* verilator lint_on UNUSEDSIGNAL */

  // Full AXI4 slave port i of the crossbar onto a module's s_* ports (no lock/cache/qos/prot)
`define CX_SLV(I) \
    .s_awid(s_awid[I]), .s_awaddr(s_awaddr[I]), .s_awlen(s_awlen[I]), .s_awsize(s_awsize[I]), \
    .s_awburst(s_awburst[I]), .s_awvalid(s_awvalid[I]), .s_awready(s_awready[I]), \
    .s_wdata(s_wdata[I]), .s_wstrb(s_wstrb[I]), .s_wlast(s_wlast[I]), .s_wvalid(s_wvalid[I]), \
    .s_wready(s_wready[I]), \
    .s_bid(s_bid[I]), .s_bresp(s_bresp[I]), .s_bvalid(s_bvalid[I]), .s_bready(s_bready[I]), \
    .s_arid(s_arid[I]), .s_araddr(s_araddr[I]), .s_arlen(s_arlen[I]), .s_arsize(s_arsize[I]), \
    .s_arburst(s_arburst[I]), .s_arvalid(s_arvalid[I]), .s_arready(s_arready[I]), \
    .s_rid(s_rid[I]), .s_rdata(s_rdata[I]), .s_rresp(s_rresp[I]), .s_rlast(s_rlast[I]), \
    .s_rvalid(s_rvalid[I]), .s_rready(s_rready[I])

  // =============================================================== harts + memory hierarchy
  logic [1:0]  msip, mtip;
  logic [63:0] mtime, hart1_start_pc;
  logic        hart0_meip, hart0_seip, hart1_meip, hart1_mbox_irq, hart1_run;

  // ---- hart 0
  logic [XLEN-1:0] h0_imem_addr, h0_fetch_addr, h0_fetch_hold, h0_dmem_addr, h0_dmem_wdata, h0_dmem_rdata;
  logic [31:0]     h0_imem_rdata;
  logic            h0_imem_req, h0_imem_err, h0_dmem_req, h0_dmem_we, h0_dmem_err, h0_stall;
  logic            h0_fencei, h0_wb_err;
  logic [1:0]      h0_dmem_size;
  /* verilator lint_off UNUSEDSIGNAL */
  logic            h0_dbg_rv, h0_dbg_wbv, h0_dbg_sat, h0_dbg_irq;
  logic [XLEN-1:0] h0_dbg_pc, h0_dbg_wbd;
  logic [4:0]      h0_dbg_rd;
  logic [1:0]      h0_dbg_priv;
  /* verilator lint_on UNUSEDSIGNAL */

  vortex_core #(.XLEN(XLEN), .RESET_PC(H0_RESET_PC), .TOHOST_ADDR(TOHOST_NONE), .PRIV(1'b1),
                .HARTID(0)) u_hart0 (
    .clk(clk), .rst_n(rst_n),
    .imem_addr(h0_imem_addr), .imem_req(h0_imem_req), .imem_rdata(h0_imem_rdata),
    .imem_err(h0_imem_err),
    .dmem_req(h0_dmem_req), .dmem_we(h0_dmem_we), .dmem_addr(h0_dmem_addr),
    .dmem_size(h0_dmem_size), .dmem_wdata(h0_dmem_wdata), .dmem_rdata(h0_dmem_rdata),
    .dmem_err(h0_dmem_err), .stall(h0_stall), .fencei(h0_fencei),
    .irq_timer(1'b0), .irq_ext(1'b0), .mtime(mtime), .irq_msip(msip[0]), .irq_mtip(mtip[0]),
    .irq_meip(hart0_meip), .irq_seip(hart0_seip),
    .dbg_retire_valid(h0_dbg_rv), .dbg_retire_pc(h0_dbg_pc), .dbg_wb_valid(h0_dbg_wbv),
    .dbg_wb_rd(h0_dbg_rd), .dbg_wb_data(h0_dbg_wbd), .dbg_mlstat_sat(h0_dbg_sat),
    .dbg_irq(h0_dbg_irq), .dbg_priv(h0_dbg_priv));

  // While hart 0 does not use its fetch (imem_req = 0: page walk, TLB miss, fetch fault), its
  // imem_addr may be a stale translation. cx_l1_port fetches whatever it is shown, and an
  // uncached fetch would read a device, so it is shown the last address hart 0 did use.
  assign h0_fetch_addr = h0_imem_req ? h0_imem_addr : h0_fetch_hold;
  always_ff @(posedge clk) begin
    if (!rst_n)                       h0_fetch_hold <= H0_RESET_PC;
    else if (h0_imem_req && !h0_stall) h0_fetch_hold <= h0_imem_addr;
  end

  // ---- hart 1: held in reset until hart1_ctl CTRL.run; runs on a gated clock (ADR 0006)
  logic            h1_rst_n, h1_gclk, h1_clk_en;
  logic [XLEN-1:0] h1_imem_addr, h1_imem_addr1, h1_dmem_addr, h1_dmem_wdata, h1_dmem_rdata;
  logic [31:0]     h1_imem_rdata, h1_imem_rdata1;
  logic            h1_dmem_req, h1_dmem_we, h1_wb_err;
  logic [1:0]      h1_dmem_size;
  /* verilator lint_off UNUSEDSIGNAL */
  logic            h1_imem_err, h1_imem_err1, h1_dmem_err;
  logic            h1_dbg_rv, h1_dbg_wbv, h1_dbg_sat, h1_dbg_irq, h1_dbg1_rv, h1_dbg1_wbv;
  logic [XLEN-1:0] h1_dbg_pc, h1_dbg_wbd, h1_dbg1_pc, h1_dbg1_wbd;
  logic [4:0]      h1_dbg_rd, h1_dbg1_rd;
  /* verilator lint_on UNUSEDSIGNAL */

  always_ff @(posedge clk) begin
    if (!rst_n) h1_rst_n <= 1'b0;
    else        h1_rst_n <= hart1_run;
  end
  cf_clk_gate u_h1_gate (.clk(clk), .en(h1_clk_en || !h1_rst_n), .gclk(h1_gclk));

  vortex_ooo_core #(.XLEN(XLEN), .RESET_PC(H1_RESET_PC), .TOHOST_ADDR(TOHOST_NONE), .WIDTH(2))
  u_hart1 (
    .clk(h1_gclk), .rst_n(h1_rst_n),
    .imem_addr(h1_imem_addr), .imem_rdata(h1_imem_rdata), .imem_addr1(h1_imem_addr1),
    .imem_rdata1(h1_imem_rdata1),
    .dmem_req(h1_dmem_req), .dmem_we(h1_dmem_we), .dmem_addr(h1_dmem_addr),
    .dmem_size(h1_dmem_size), .dmem_wdata(h1_dmem_wdata), .dmem_rdata(h1_dmem_rdata),
    .irq_timer(mtip[1]), .irq_ext(hart1_meip || hart1_mbox_irq),
    .dbg_retire_valid(h1_dbg_rv), .dbg_retire_pc(h1_dbg_pc), .dbg_wb_valid(h1_dbg_wbv),
    .dbg_wb_rd(h1_dbg_rd), .dbg_wb_data(h1_dbg_wbd), .dbg_mlstat_sat(h1_dbg_sat),
    .dbg_irq(h1_dbg_irq),
    .dbg1_retire_valid(h1_dbg1_rv), .dbg1_retire_pc(h1_dbg1_pc), .dbg1_wb_valid(h1_dbg1_wbv),
    .dbg1_wb_rd(h1_dbg1_rd), .dbg1_wb_data(h1_dbg1_wbd));

  // ---- L1s + L2 (hart 1 has no fence.i output: its port's I$ is coherent through fencei = 0)
  logic [1:0]  stat_ihit, stat_imiss, stat_dhit, stat_dmiss;
  logic        l2c_awvalid, l2c_awready, l2c_wvalid, l2c_wready, l2c_bvalid, l2c_bready;
  logic        l2c_arvalid, l2c_arready, l2c_rvalid, l2c_rready;
  logic [AW-1:0] l2c_awaddr, l2c_araddr;
  logic [2:0]  l2c_awprot, l2c_arprot;
  logic [31:0] l2c_wdata, l2c_rdata;
  logic [3:0]  l2c_wstrb;
  logic [1:0]  l2c_bresp, l2c_rresp;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        unused_stats;
  assign unused_stats = ^{stat_ihit, stat_imiss, stat_dhit, stat_dmiss, h0_wb_err, h1_wb_err,
                          l2c_awaddr[AW-1:12], l2c_araddr[AW-1:12]};
  /* verilator lint_on UNUSEDSIGNAL */

  cx_mem_subsys #(.XLEN(XLEN), .IDW(MIDW)) u_mem (
    .clk(clk), .rst_n(rst_n),
    .h0_imem_addr(h0_fetch_addr), .h0_imem_rdata(h0_imem_rdata), .h0_imem_err(h0_imem_err),
    .h0_dmem_req(h0_dmem_req), .h0_dmem_we(h0_dmem_we), .h0_dmem_addr(h0_dmem_addr),
    .h0_dmem_size(h0_dmem_size), .h0_dmem_wdata(h0_dmem_wdata), .h0_dmem_rdata(h0_dmem_rdata),
    .h0_dmem_err(h0_dmem_err), .h0_fencei(h0_fencei), .h0_stall(h0_stall), .h0_wb_err(h0_wb_err),
    .h1_imem_addr(h1_imem_addr), .h1_imem_rdata(h1_imem_rdata), .h1_imem_err(h1_imem_err),
    .h1_imem_addr1(h1_imem_addr1), .h1_imem_rdata1(h1_imem_rdata1), .h1_imem_err1(h1_imem_err1),
    .h1_dmem_req(h1_dmem_req && h1_rst_n), .h1_dmem_we(h1_dmem_we), .h1_dmem_addr(h1_dmem_addr),
    .h1_dmem_size(h1_dmem_size), .h1_dmem_wdata(h1_dmem_wdata), .h1_dmem_rdata(h1_dmem_rdata),
    .h1_dmem_err(h1_dmem_err), .h1_fencei(1'b0), .h1_core_clk_en(h1_clk_en),
    .h1_wb_err(h1_wb_err),
    .stat_ihit(stat_ihit), .stat_imiss(stat_imiss), .stat_dhit(stat_dhit), .stat_dmiss(stat_dmiss),
    .s_axil_awvalid(l2c_awvalid), .s_axil_awready(l2c_awready), .s_axil_awaddr(l2c_awaddr[11:0]),
    .s_axil_awprot(l2c_awprot), .s_axil_wvalid(l2c_wvalid), .s_axil_wready(l2c_wready),
    .s_axil_wdata(l2c_wdata), .s_axil_wstrb(l2c_wstrb), .s_axil_bvalid(l2c_bvalid),
    .s_axil_bready(l2c_bready), .s_axil_bresp(l2c_bresp), .s_axil_arvalid(l2c_arvalid),
    .s_axil_arready(l2c_arready), .s_axil_araddr(l2c_araddr[11:0]), .s_axil_arprot(l2c_arprot),
    .s_axil_rvalid(l2c_rvalid), .s_axil_rready(l2c_rready), .s_axil_rdata(l2c_rdata),
    .s_axil_rresp(l2c_rresp),
    .m_awid(m_awid[M_L2]), .m_awaddr(m_awaddr[M_L2]), .m_awlen(m_awlen[M_L2]),
    .m_awsize(m_awsize[M_L2]), .m_awburst(m_awburst[M_L2]), .m_awlock(m_awlock[M_L2]),
    .m_awcache(m_awcache[M_L2]), .m_awprot(m_awprot[M_L2]), .m_awqos(m_awqos[M_L2]),
    .m_awvalid(m_awvalid[M_L2]), .m_awready(m_awready[M_L2]), .m_wdata(m_wdata[M_L2]),
    .m_wstrb(m_wstrb[M_L2]), .m_wlast(m_wlast[M_L2]), .m_wvalid(m_wvalid[M_L2]),
    .m_wready(m_wready[M_L2]), .m_bid(m_bid[M_L2]), .m_bresp(m_bresp[M_L2]),
    .m_bvalid(m_bvalid[M_L2]), .m_bready(m_bready[M_L2]), .m_arid(m_arid[M_L2]),
    .m_araddr(m_araddr[M_L2]), .m_arlen(m_arlen[M_L2]), .m_arsize(m_arsize[M_L2]),
    .m_arburst(m_arburst[M_L2]), .m_arlock(m_arlock[M_L2]), .m_arcache(m_arcache[M_L2]),
    .m_arprot(m_arprot[M_L2]), .m_arqos(m_arqos[M_L2]), .m_arvalid(m_arvalid[M_L2]),
    .m_arready(m_arready[M_L2]), .m_rid(m_rid[M_L2]), .m_rdata(m_rdata[M_L2]),
    .m_rresp(m_rresp[M_L2]), .m_rlast(m_rlast[M_L2]), .m_rvalid(m_rvalid[M_L2]),
    .m_rready(m_rready[M_L2]));

  // =============================================================== AXI4 -> AXI4-Lite CSR ports
  // L2 control, GPU and NPU CSRs: one axi2axil each (64-bit AXI4 to 32-bit AXI4-Lite).
  localparam int NL = 3;
  localparam int L_L2C = 0, L_GPU = 1, L_NPU = 2;
  localparam int L_SLV [NL] = '{S_L2C, S_GPU, S_NPU};
  logic [NL-1:0][AW-1:0] l_awaddr, l_araddr;
  logic [NL-1:0][2:0]    l_awprot, l_arprot;
  logic [NL-1:0]         l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready;
  logic [NL-1:0]         l_arvalid, l_arready, l_rvalid, l_rready;
  logic [NL-1:0][31:0]   l_wdata, l_rdata;
  logic [NL-1:0][3:0]    l_wstrb;
  logic [NL-1:0][1:0]    l_bresp, l_rresp;

  for (genvar k = 0; k < NL; k++) begin : g_lite
    axi2axil #(.AW(AW), .DW(DW), .LDW(32), .IDW(SIDW)) u_br (
      .clk(clk), .rst_n(rst_n),
      .s_awid(s_awid[L_SLV[k]]), .s_awaddr(s_awaddr[L_SLV[k]]), .s_awlen(s_awlen[L_SLV[k]]),
      .s_awsize(s_awsize[L_SLV[k]]), .s_awburst(s_awburst[L_SLV[k]]),
      .s_awprot(s_awprot[L_SLV[k]]), .s_awvalid(s_awvalid[L_SLV[k]]),
      .s_awready(s_awready[L_SLV[k]]), .s_wdata(s_wdata[L_SLV[k]]), .s_wstrb(s_wstrb[L_SLV[k]]),
      .s_wvalid(s_wvalid[L_SLV[k]]), .s_wready(s_wready[L_SLV[k]]), .s_bid(s_bid[L_SLV[k]]),
      .s_bresp(s_bresp[L_SLV[k]]), .s_bvalid(s_bvalid[L_SLV[k]]), .s_bready(s_bready[L_SLV[k]]),
      .s_arid(s_arid[L_SLV[k]]), .s_araddr(s_araddr[L_SLV[k]]), .s_arlen(s_arlen[L_SLV[k]]),
      .s_arsize(s_arsize[L_SLV[k]]), .s_arburst(s_arburst[L_SLV[k]]),
      .s_arprot(s_arprot[L_SLV[k]]), .s_arvalid(s_arvalid[L_SLV[k]]),
      .s_arready(s_arready[L_SLV[k]]), .s_rid(s_rid[L_SLV[k]]), .s_rdata(s_rdata[L_SLV[k]]),
      .s_rresp(s_rresp[L_SLV[k]]), .s_rlast(s_rlast[L_SLV[k]]), .s_rvalid(s_rvalid[L_SLV[k]]),
      .s_rready(s_rready[L_SLV[k]]),
      .m_awaddr(l_awaddr[k]), .m_awprot(l_awprot[k]), .m_awvalid(l_awvalid[k]),
      .m_awready(l_awready[k]), .m_wdata(l_wdata[k]), .m_wstrb(l_wstrb[k]),
      .m_wvalid(l_wvalid[k]), .m_wready(l_wready[k]), .m_bresp(l_bresp[k]),
      .m_bvalid(l_bvalid[k]), .m_bready(l_bready[k]), .m_araddr(l_araddr[k]),
      .m_arprot(l_arprot[k]), .m_arvalid(l_arvalid[k]), .m_arready(l_arready[k]),
      .m_rdata(l_rdata[k]), .m_rresp(l_rresp[k]), .m_rvalid(l_rvalid[k]), .m_rready(l_rready[k]));
  end

  assign l2c_awaddr = l_awaddr[L_L2C];  assign l2c_awprot = l_awprot[L_L2C];
  assign l2c_awvalid = l_awvalid[L_L2C]; assign l_awready[L_L2C] = l2c_awready;
  assign l2c_wdata = l_wdata[L_L2C];    assign l2c_wstrb = l_wstrb[L_L2C];
  assign l2c_wvalid = l_wvalid[L_L2C];  assign l_wready[L_L2C] = l2c_wready;
  assign l_bresp[L_L2C] = l2c_bresp;    assign l_bvalid[L_L2C] = l2c_bvalid;
  assign l2c_bready = l_bready[L_L2C];
  assign l2c_araddr = l_araddr[L_L2C];  assign l2c_arprot = l_arprot[L_L2C];
  assign l2c_arvalid = l_arvalid[L_L2C]; assign l_arready[L_L2C] = l2c_arready;
  assign l_rdata[L_L2C] = l2c_rdata;    assign l_rresp[L_L2C] = l2c_rresp;
  assign l_rvalid[L_L2C] = l2c_rvalid;  assign l2c_rready = l_rready[L_L2C];

  // =============================================================== GPU (Prism)
  logic irq_gpu, irq_npu;
  logic [1:0] dma_err;              // [0] GPU, [1] NPU master got SLVERR/DECERR (pulses)

  if (GPU) begin : g_gpu
    cx_prism #(.AW(AW), .DW(DW), .IDW(MIDW)) u_gpu (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(l_awaddr[L_GPU]), .s_axil_awprot(l_awprot[L_GPU]),
      .s_axil_awvalid(l_awvalid[L_GPU]), .s_axil_awready(l_awready[L_GPU]),
      .s_axil_wdata(l_wdata[L_GPU]), .s_axil_wstrb(l_wstrb[L_GPU]),
      .s_axil_wvalid(l_wvalid[L_GPU]), .s_axil_wready(l_wready[L_GPU]),
      .s_axil_bresp(l_bresp[L_GPU]), .s_axil_bvalid(l_bvalid[L_GPU]),
      .s_axil_bready(l_bready[L_GPU]),
      .s_axil_araddr(l_araddr[L_GPU]), .s_axil_arprot(l_arprot[L_GPU]),
      .s_axil_arvalid(l_arvalid[L_GPU]), .s_axil_arready(l_arready[L_GPU]),
      .s_axil_rdata(l_rdata[L_GPU]), .s_axil_rresp(l_rresp[L_GPU]),
      .s_axil_rvalid(l_rvalid[L_GPU]), .s_axil_rready(l_rready[L_GPU]),
      .m_axi_awid(m_awid[M_GPU]), .m_axi_awaddr(m_awaddr[M_GPU]), .m_axi_awlen(m_awlen[M_GPU]),
      .m_axi_awsize(m_awsize[M_GPU]), .m_axi_awburst(m_awburst[M_GPU]),
      .m_axi_awlock(m_awlock[M_GPU]), .m_axi_awcache(m_awcache[M_GPU]),
      .m_axi_awprot(m_awprot[M_GPU]), .m_axi_awqos(m_awqos[M_GPU]),
      .m_axi_awvalid(m_awvalid[M_GPU]), .m_axi_awready(m_awready[M_GPU]),
      .m_axi_wdata(m_wdata[M_GPU]), .m_axi_wstrb(m_wstrb[M_GPU]), .m_axi_wlast(m_wlast[M_GPU]),
      .m_axi_wvalid(m_wvalid[M_GPU]), .m_axi_wready(m_wready[M_GPU]),
      .m_axi_bid(m_bid[M_GPU]), .m_axi_bresp(m_bresp[M_GPU]), .m_axi_bvalid(m_bvalid[M_GPU]),
      .m_axi_bready(m_bready[M_GPU]),
      .m_axi_arid(m_arid[M_GPU]), .m_axi_araddr(m_araddr[M_GPU]), .m_axi_arlen(m_arlen[M_GPU]),
      .m_axi_arsize(m_arsize[M_GPU]), .m_axi_arburst(m_arburst[M_GPU]),
      .m_axi_arlock(m_arlock[M_GPU]), .m_axi_arcache(m_arcache[M_GPU]),
      .m_axi_arprot(m_arprot[M_GPU]), .m_axi_arqos(m_arqos[M_GPU]),
      .m_axi_arvalid(m_arvalid[M_GPU]), .m_axi_arready(m_arready[M_GPU]),
      .m_axi_rid(m_rid[M_GPU]), .m_axi_rdata(m_rdata[M_GPU]), .m_axi_rresp(m_rresp[M_GPU]),
      .m_axi_rlast(m_rlast[M_GPU]), .m_axi_rvalid(m_rvalid[M_GPU]),
      .m_axi_rready(m_rready[M_GPU]),
      .irq(irq_gpu));
  end else begin : g_no_gpu
    cx_axil_decerr u_gpu_none (
      .clk(clk), .rst_n(rst_n),
      .awvalid(l_awvalid[L_GPU]), .awready(l_awready[L_GPU]), .wvalid(l_wvalid[L_GPU]),
      .wready(l_wready[L_GPU]), .bresp(l_bresp[L_GPU]), .bvalid(l_bvalid[L_GPU]),
      .bready(l_bready[L_GPU]), .arvalid(l_arvalid[L_GPU]), .arready(l_arready[L_GPU]),
      .rdata(l_rdata[L_GPU]), .rresp(l_rresp[L_GPU]), .rvalid(l_rvalid[L_GPU]),
      .rready(l_rready[L_GPU]));
    assign m_awid[M_GPU] = '0; assign m_awaddr[M_GPU] = '0; assign m_awlen[M_GPU] = '0;
    assign m_awsize[M_GPU] = '0; assign m_awburst[M_GPU] = '0; assign m_awlock[M_GPU] = 1'b0;
    assign m_awcache[M_GPU] = '0; assign m_awprot[M_GPU] = '0; assign m_awqos[M_GPU] = '0;
    assign m_awvalid[M_GPU] = 1'b0; assign m_wdata[M_GPU] = '0; assign m_wstrb[M_GPU] = '0;
    assign m_wlast[M_GPU] = 1'b0; assign m_wvalid[M_GPU] = 1'b0; assign m_bready[M_GPU] = 1'b1;
    assign m_arid[M_GPU] = '0; assign m_araddr[M_GPU] = '0; assign m_arlen[M_GPU] = '0;
    assign m_arsize[M_GPU] = '0; assign m_arburst[M_GPU] = '0; assign m_arlock[M_GPU] = 1'b0;
    assign m_arcache[M_GPU] = '0; assign m_arprot[M_GPU] = '0; assign m_arqos[M_GPU] = '0;
    assign m_arvalid[M_GPU] = 1'b0; assign m_rready[M_GPU] = 1'b1;
    assign irq_gpu = 1'b0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_gpu;
    assign unused_gpu = ^{l_awaddr[L_GPU], l_awprot[L_GPU], l_wdata[L_GPU], l_wstrb[L_GPU],
                          l_araddr[L_GPU], l_arprot[L_GPU]};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // =============================================================== NPU (NanoXL)
  if (NPU) begin : g_npu
    // NanoXL-side (128-bit) masters: 0 command fetch (read only), 1 DMA0, 2 DMA1
    localparam int NX = 3;
    localparam int NX_M [NX] = '{M_NXF, M_NXD0, M_NXD1};
    logic [NX-1:0][3:0]      x_awid, x_bid, x_arid, x_rid;
    logic [NX-1:0][AW-1:0]   x_awaddr, x_araddr;
    logic [NX-1:0][7:0]      x_awlen, x_arlen;
    logic [NX-1:0][2:0]      x_awsize, x_arsize, x_awprot, x_arprot;
    logic [NX-1:0][1:0]      x_awburst, x_arburst, x_bresp, x_rresp;
    logic [NX-1:0]           x_awlock, x_arlock;
    logic [NX-1:0][3:0]      x_awcache, x_arcache;
    logic [NX-1:0]           x_awvalid, x_awready, x_wlast, x_wvalid, x_wready, x_bvalid, x_bready;
    logic [NX-1:0]           x_arvalid, x_arready, x_rlast, x_rvalid, x_rready;
    logic [NX-1:0][NDW-1:0]  x_wdata, x_rdata;
    logic [NX-1:0][NDW/8-1:0] x_wstrb;

    // the command fetch master has no write channels
    assign x_awid[0] = '0; assign x_awaddr[0] = '0; assign x_awlen[0] = '0; assign x_awsize[0] = '0;
    assign x_awburst[0] = '0; assign x_awlock[0] = 1'b0; assign x_awcache[0] = '0;
    assign x_awprot[0] = '0; assign x_awvalid[0] = 1'b0; assign x_wdata[0] = '0;
    assign x_wstrb[0] = '0; assign x_wlast[0] = 1'b0; assign x_wvalid[0] = 1'b0;
    assign x_bready[0] = 1'b1;

    nanoxl_top u_npu (
      .clk(clk), .rst_n(rst_n), .irq(irq_npu),
      .s_axil_awaddr(l_awaddr[L_NPU][11:0]), .s_axil_awprot(l_awprot[L_NPU]),
      .s_axil_awvalid(l_awvalid[L_NPU]), .s_axil_awready(l_awready[L_NPU]),
      .s_axil_wdata(l_wdata[L_NPU]), .s_axil_wstrb(l_wstrb[L_NPU]),
      .s_axil_wvalid(l_wvalid[L_NPU]), .s_axil_wready(l_wready[L_NPU]),
      .s_axil_bresp(l_bresp[L_NPU]), .s_axil_bvalid(l_bvalid[L_NPU]),
      .s_axil_bready(l_bready[L_NPU]),
      .s_axil_araddr(l_araddr[L_NPU][11:0]), .s_axil_arprot(l_arprot[L_NPU]),
      .s_axil_arvalid(l_arvalid[L_NPU]), .s_axil_arready(l_arready[L_NPU]),
      .s_axil_rdata(l_rdata[L_NPU]), .s_axil_rresp(l_rresp[L_NPU]),
      .s_axil_rvalid(l_rvalid[L_NPU]), .s_axil_rready(l_rready[L_NPU]),
      .mf_axi_arid(x_arid[0]), .mf_axi_araddr(x_araddr[0]), .mf_axi_arlen(x_arlen[0]),
      .mf_axi_arsize(x_arsize[0]), .mf_axi_arburst(x_arburst[0]), .mf_axi_arlock(x_arlock[0]),
      .mf_axi_arcache(x_arcache[0]), .mf_axi_arprot(x_arprot[0]), .mf_axi_arvalid(x_arvalid[0]),
      .mf_axi_arready(x_arready[0]), .mf_axi_rid(x_rid[0]), .mf_axi_rdata(x_rdata[0]),
      .mf_axi_rresp(x_rresp[0]), .mf_axi_rlast(x_rlast[0]), .mf_axi_rvalid(x_rvalid[0]),
      .mf_axi_rready(x_rready[0]),
      .md_axi_awid(x_awid[1]), .md_axi_awaddr(x_awaddr[1]), .md_axi_awlen(x_awlen[1]),
      .md_axi_awsize(x_awsize[1]), .md_axi_awburst(x_awburst[1]), .md_axi_awlock(x_awlock[1]),
      .md_axi_awcache(x_awcache[1]), .md_axi_awprot(x_awprot[1]), .md_axi_awvalid(x_awvalid[1]),
      .md_axi_awready(x_awready[1]), .md_axi_wdata(x_wdata[1]), .md_axi_wstrb(x_wstrb[1]),
      .md_axi_wlast(x_wlast[1]), .md_axi_wvalid(x_wvalid[1]), .md_axi_wready(x_wready[1]),
      .md_axi_bid(x_bid[1]), .md_axi_bresp(x_bresp[1]), .md_axi_bvalid(x_bvalid[1]),
      .md_axi_bready(x_bready[1]),
      .md_axi_arid(x_arid[1]), .md_axi_araddr(x_araddr[1]), .md_axi_arlen(x_arlen[1]),
      .md_axi_arsize(x_arsize[1]), .md_axi_arburst(x_arburst[1]), .md_axi_arlock(x_arlock[1]),
      .md_axi_arcache(x_arcache[1]), .md_axi_arprot(x_arprot[1]), .md_axi_arvalid(x_arvalid[1]),
      .md_axi_arready(x_arready[1]), .md_axi_rid(x_rid[1]), .md_axi_rdata(x_rdata[1]),
      .md_axi_rresp(x_rresp[1]), .md_axi_rlast(x_rlast[1]), .md_axi_rvalid(x_rvalid[1]),
      .md_axi_rready(x_rready[1]),
      .md1_axi_awid(x_awid[2]), .md1_axi_awaddr(x_awaddr[2]), .md1_axi_awlen(x_awlen[2]),
      .md1_axi_awsize(x_awsize[2]), .md1_axi_awburst(x_awburst[2]), .md1_axi_awlock(x_awlock[2]),
      .md1_axi_awcache(x_awcache[2]), .md1_axi_awprot(x_awprot[2]),
      .md1_axi_awvalid(x_awvalid[2]), .md1_axi_awready(x_awready[2]), .md1_axi_wdata(x_wdata[2]),
      .md1_axi_wstrb(x_wstrb[2]), .md1_axi_wlast(x_wlast[2]), .md1_axi_wvalid(x_wvalid[2]),
      .md1_axi_wready(x_wready[2]), .md1_axi_bid(x_bid[2]), .md1_axi_bresp(x_bresp[2]),
      .md1_axi_bvalid(x_bvalid[2]), .md1_axi_bready(x_bready[2]),
      .md1_axi_arid(x_arid[2]), .md1_axi_araddr(x_araddr[2]), .md1_axi_arlen(x_arlen[2]),
      .md1_axi_arsize(x_arsize[2]), .md1_axi_arburst(x_arburst[2]), .md1_axi_arlock(x_arlock[2]),
      .md1_axi_arcache(x_arcache[2]), .md1_axi_arprot(x_arprot[2]),
      .md1_axi_arvalid(x_arvalid[2]), .md1_axi_arready(x_arready[2]), .md1_axi_rid(x_rid[2]),
      .md1_axi_rdata(x_rdata[2]), .md1_axi_rresp(x_rresp[2]), .md1_axi_rlast(x_rlast[2]),
      .md1_axi_rvalid(x_rvalid[2]), .md1_axi_rready(x_rready[2]));

    for (genvar k = 0; k < NX; k++) begin : g_dn
      cx_axi_dnsize #(.AW(AW), .UDW(NDW), .IDW(MIDW)) u_dn (
        .clk(clk), .rst_n(rst_n),
        .u_awid(x_awid[k]), .u_awaddr(x_awaddr[k]), .u_awlen(x_awlen[k]), .u_awsize(x_awsize[k]),
        .u_awburst(x_awburst[k]), .u_awlock(x_awlock[k]), .u_awcache(x_awcache[k]),
        .u_awprot(x_awprot[k]), .u_awvalid(x_awvalid[k]), .u_awready(x_awready[k]),
        .u_wdata(x_wdata[k]), .u_wstrb(x_wstrb[k]), .u_wlast(x_wlast[k]), .u_wvalid(x_wvalid[k]),
        .u_wready(x_wready[k]), .u_bid(x_bid[k]), .u_bresp(x_bresp[k]), .u_bvalid(x_bvalid[k]),
        .u_bready(x_bready[k]),
        .u_arid(x_arid[k]), .u_araddr(x_araddr[k]), .u_arlen(x_arlen[k]), .u_arsize(x_arsize[k]),
        .u_arburst(x_arburst[k]), .u_arlock(x_arlock[k]), .u_arcache(x_arcache[k]),
        .u_arprot(x_arprot[k]), .u_arvalid(x_arvalid[k]), .u_arready(x_arready[k]),
        .u_rid(x_rid[k]), .u_rdata(x_rdata[k]), .u_rresp(x_rresp[k]), .u_rlast(x_rlast[k]),
        .u_rvalid(x_rvalid[k]), .u_rready(x_rready[k]),
        .d_awid(m_awid[NX_M[k]]), .d_awaddr(m_awaddr[NX_M[k]]), .d_awlen(m_awlen[NX_M[k]]),
        .d_awsize(m_awsize[NX_M[k]]), .d_awburst(m_awburst[NX_M[k]]),
        .d_awlock(m_awlock[NX_M[k]]), .d_awcache(m_awcache[NX_M[k]]),
        .d_awprot(m_awprot[NX_M[k]]), .d_awvalid(m_awvalid[NX_M[k]]),
        .d_awready(m_awready[NX_M[k]]), .d_wdata(m_wdata[NX_M[k]]), .d_wstrb(m_wstrb[NX_M[k]]),
        .d_wlast(m_wlast[NX_M[k]]), .d_wvalid(m_wvalid[NX_M[k]]), .d_wready(m_wready[NX_M[k]]),
        .d_bid(m_bid[NX_M[k]]), .d_bresp(m_bresp[NX_M[k]]), .d_bvalid(m_bvalid[NX_M[k]]),
        .d_bready(m_bready[NX_M[k]]),
        .d_arid(m_arid[NX_M[k]]), .d_araddr(m_araddr[NX_M[k]]), .d_arlen(m_arlen[NX_M[k]]),
        .d_arsize(m_arsize[NX_M[k]]), .d_arburst(m_arburst[NX_M[k]]),
        .d_arlock(m_arlock[NX_M[k]]), .d_arcache(m_arcache[NX_M[k]]),
        .d_arprot(m_arprot[NX_M[k]]), .d_arvalid(m_arvalid[NX_M[k]]),
        .d_arready(m_arready[NX_M[k]]), .d_rid(m_rid[NX_M[k]]), .d_rdata(m_rdata[NX_M[k]]),
        .d_rresp(m_rresp[NX_M[k]]), .d_rlast(m_rlast[NX_M[k]]), .d_rvalid(m_rvalid[NX_M[k]]),
        .d_rready(m_rready[NX_M[k]]));
      assign m_awqos[NX_M[k]] = '0;
      assign m_arqos[NX_M[k]] = '0;
    end
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_npu;
    assign unused_npu = ^{l_awaddr[L_NPU][AW-1:12], l_araddr[L_NPU][AW-1:12], x_awready[0],
                          x_wready[0], x_bid[0], x_bresp[0], x_bvalid[0]};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_no_npu
    cx_axil_decerr u_npu_none (
      .clk(clk), .rst_n(rst_n),
      .awvalid(l_awvalid[L_NPU]), .awready(l_awready[L_NPU]), .wvalid(l_wvalid[L_NPU]),
      .wready(l_wready[L_NPU]), .bresp(l_bresp[L_NPU]), .bvalid(l_bvalid[L_NPU]),
      .bready(l_bready[L_NPU]), .arvalid(l_arvalid[L_NPU]), .arready(l_arready[L_NPU]),
      .rdata(l_rdata[L_NPU]), .rresp(l_rresp[L_NPU]), .rvalid(l_rvalid[L_NPU]),
      .rready(l_rready[L_NPU]));
    for (genvar k = M_NXF; k <= M_NXD1; k++) begin : g_idle
      assign m_awid[k] = '0; assign m_awaddr[k] = '0; assign m_awlen[k] = '0;
      assign m_awsize[k] = '0; assign m_awburst[k] = '0; assign m_awlock[k] = 1'b0;
      assign m_awcache[k] = '0; assign m_awprot[k] = '0; assign m_awqos[k] = '0;
      assign m_awvalid[k] = 1'b0; assign m_wdata[k] = '0; assign m_wstrb[k] = '0;
      assign m_wlast[k] = 1'b0; assign m_wvalid[k] = 1'b0; assign m_bready[k] = 1'b1;
      assign m_arid[k] = '0; assign m_araddr[k] = '0; assign m_arlen[k] = '0;
      assign m_arsize[k] = '0; assign m_arburst[k] = '0; assign m_arlock[k] = 1'b0;
      assign m_arcache[k] = '0; assign m_arprot[k] = '0; assign m_arqos[k] = '0;
      assign m_arvalid[k] = 1'b0; assign m_rready[k] = 1'b1;
    end
    assign irq_npu = 1'b0;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_npu;
    assign unused_npu = ^{l_awaddr[L_NPU], l_awprot[L_NPU], l_wdata[L_NPU], l_wstrb[L_NPU],
                          l_araddr[L_NPU], l_arprot[L_NPU]};
    /* verilator lint_on UNUSEDSIGNAL */
  end

  // DMA bus errors (SPEC sec. 4 source 15): any SLVERR/DECERR response to the GPU or an NPU master
  function automatic logic resp_err(input logic v, input logic rdy, input logic [1:0] resp);
    return v && rdy && (resp == 2'b10 || resp == 2'b11);           // SLVERR or DECERR
  endfunction
  assign dma_err[0] = resp_err(m_bvalid[M_GPU], m_bready[M_GPU], m_bresp[M_GPU])
                   || resp_err(m_rvalid[M_GPU], m_rready[M_GPU], m_rresp[M_GPU]);
  always_comb begin
    dma_err[1] = 1'b0;
    for (int k = M_NXF; k <= M_NXD1; k++)
      dma_err[1] = dma_err[1] || resp_err(m_bvalid[k], m_bready[k], m_bresp[k])
                              || resp_err(m_rvalid[k], m_rready[k], m_rresp[k]);
  end

  // =============================================================== memories
  cx_axi_mem #(.AW(AW), .DW(DW), .IDW(SIDW), .BYTES(DTB_BYTES), .BASE(DTB_BASE), .ROM(1'b1),
               .INIT_FILE(DTB_FILE)) u_dtb (.clk(clk), .rst_n(rst_n), `CX_SLV(S_DTB));

  cx_bootrom_axi #(.AW(AW), .DW(DW), .IDW(SIDW), .BASE(BOOTROM_BASE), .INIT_FILE(BOOTROM_FILE),
                   .BYTES(BOOTROM_BYTES)) u_rom (.clk(clk), .rst_n(rst_n), `CX_SLV(S_ROM));

  cx_sram_axi #(.AW(AW), .DW(DW), .IDW(SIDW), .BASE(SRAM_BASE), .BYTES(SRAM_BYTES)) u_sram (
    .clk(clk), .rst_n(rst_n), `CX_SLV(S_SRAM));

  /* verilator lint_off UNUSEDSIGNAL */
  logic sdram_init_done;
  /* verilator lint_on UNUSEDSIGNAL */
  cx_sdram_ctrl #(.AW(AW), .DW(DW), .IDW(SIDW), .T_INIT_PS(64'(SDRAM_INIT_US) * 64'd1_000_000))
  u_sdram (
    .clk(clk), .rst_n(rst_n), `CX_SLV(S_SDRAM),
    .sdram_clk(sd_clk), .sdram_cke(sd_cke), .sdram_cs_n(sd_cs_n), .sdram_ras_n(sd_ras_n),
    .sdram_cas_n(sd_cas_n), .sdram_we_n(sd_we_n), .sdram_ba(sd_ba), .sdram_a(sd_a),
    .sdram_dqm(sd_dqm), .sdram_dq_o(sd_dq_o), .sdram_dq_oe(sd_dq_oe), .sdram_dq_i(sd_dq_i),
    .init_done(sdram_init_done));

  // =============================================================== peripherals
  logic [cx_periph_pkg::PLIC_NSRC:0] irq_src;
  logic        test_pass, test_fail, vid_pclk_en;
  logic [15:0] test_code;
  localparam int HW_HARTS = 2;
  logic [15:0] hw_cfg;
  // HW_CFG: [0] GPU, [1] NPU, [2] FPU (no: the PRIV=1 hart is RV64IMAC), [3] MMU, [4] RVV, [11:8] harts
  assign hw_cfg = {4'd0, 4'(HW_HARTS), 3'd0, 1'b0, 1'b1, 1'b0, NPU, GPU};

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_periph;
  // hart1_start_pc is read by hart 1's boot code through the hart1_ctl registers
  assign unused_periph = ^{irq_src, hart1_start_pc, test_pass, test_fail, test_code, vid_pclk_en, msip[1],
                           jtag_tck, jtag_tms, jtag_tdi};
  /* verilator lint_on UNUSEDSIGNAL */

  // display master: read only
  assign m_awid[M_DISP] = '0; assign m_awaddr[M_DISP] = '0; assign m_awlen[M_DISP] = '0;
  assign m_awsize[M_DISP] = '0; assign m_awburst[M_DISP] = '0; assign m_awlock[M_DISP] = 1'b0;
  assign m_awcache[M_DISP] = '0; assign m_awprot[M_DISP] = '0; assign m_awqos[M_DISP] = '0;
  assign m_awvalid[M_DISP] = 1'b0; assign m_wdata[M_DISP] = '0; assign m_wstrb[M_DISP] = '0;
  assign m_wlast[M_DISP] = 1'b0; assign m_wvalid[M_DISP] = 1'b0; assign m_bready[M_DISP] = 1'b1;
  assign m_arlock[M_DISP] = 1'b0; assign m_arqos[M_DISP] = '0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_disp;
  assign unused_disp = ^{m_awready[M_DISP], m_wready[M_DISP], m_bid[M_DISP], m_bresp[M_DISP],
                         m_bvalid[M_DISP]};
  /* verilator lint_on UNUSEDSIGNAL */

  cx_periph_subsystem #(.DW(DW), .IDW(SIDW), .DISP_DW(DW), .DISP_IDW(MIDW)) u_periph (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid[S_PERIPH]), .s_awaddr(s_awaddr[S_PERIPH]), .s_awlen(s_awlen[S_PERIPH]),
    .s_awsize(s_awsize[S_PERIPH]), .s_awburst(s_awburst[S_PERIPH]),
    .s_awprot(s_awprot[S_PERIPH]), .s_awvalid(s_awvalid[S_PERIPH]),
    .s_awready(s_awready[S_PERIPH]), .s_wdata(s_wdata[S_PERIPH]), .s_wstrb(s_wstrb[S_PERIPH]),
    .s_wlast(s_wlast[S_PERIPH]), .s_wvalid(s_wvalid[S_PERIPH]), .s_wready(s_wready[S_PERIPH]),
    .s_bid(s_bid[S_PERIPH]), .s_bresp(s_bresp[S_PERIPH]), .s_bvalid(s_bvalid[S_PERIPH]),
    .s_bready(s_bready[S_PERIPH]),
    .s_arid(s_arid[S_PERIPH]), .s_araddr(s_araddr[S_PERIPH]), .s_arlen(s_arlen[S_PERIPH]),
    .s_arsize(s_arsize[S_PERIPH]), .s_arburst(s_arburst[S_PERIPH]),
    .s_arprot(s_arprot[S_PERIPH]), .s_arvalid(s_arvalid[S_PERIPH]),
    .s_arready(s_arready[S_PERIPH]), .s_rid(s_rid[S_PERIPH]), .s_rdata(s_rdata[S_PERIPH]),
    .s_rresp(s_rresp[S_PERIPH]), .s_rlast(s_rlast[S_PERIPH]), .s_rvalid(s_rvalid[S_PERIPH]),
    .s_rready(s_rready[S_PERIPH]),
    .m_disp_arid(m_arid[M_DISP]), .m_disp_araddr(m_araddr[M_DISP]),
    .m_disp_arlen(m_arlen[M_DISP]), .m_disp_arsize(m_arsize[M_DISP]),
    .m_disp_arburst(m_arburst[M_DISP]), .m_disp_arcache(m_arcache[M_DISP]),
    .m_disp_arprot(m_arprot[M_DISP]), .m_disp_arvalid(m_arvalid[M_DISP]),
    .m_disp_arready(m_arready[M_DISP]), .m_disp_rid(m_rid[M_DISP]),
    .m_disp_rdata(m_rdata[M_DISP]), .m_disp_rresp(m_rresp[M_DISP]),
    .m_disp_rlast(m_rlast[M_DISP]), .m_disp_rvalid(m_rvalid[M_DISP]),
    .m_disp_rready(m_rready[M_DISP]),
    .msip(msip), .mtip(mtip), .mtime(mtime), .hart0_meip(hart0_meip), .hart0_seip(hart0_seip),
    .hart1_meip(hart1_meip), .hart1_mbox_irq(hart1_mbox_irq), .hart1_run(hart1_run),
    .hart1_start_pc(hart1_start_pc),
    .irq_gpu(irq_gpu), .irq_npu(irq_npu), .dma_err(dma_err), .hw_cfg(hw_cfg), .irq_src(irq_src),
    .test_pass(test_pass), .test_fail(test_fail), .test_code(test_code), .test_reset(test_reset),
    .boot_pins(boot), .usb_int_n(usb_int_n), .eth_int_n(eth_int_n),
    .uart_rx({uart1_rx, uart0_rx}), .uart_tx({uart1_tx, uart0_tx}),
    .spi0_sck(spi0_sck), .spi0_mosi(spi0_mosi), .spi0_miso(spi0_miso), .spi0_cs_n(spi0_cs0_n),
    .spi1_sck(spi1_sck), .spi1_mosi(spi1_mosi), .spi1_miso(spi1_miso), .spi1_cs_n(spi1_cs0_n),
    .spi2_sck(spi2_sck), .spi2_mosi(spi2_mosi), .spi2_miso(spi2_miso),
    .spi2_cs_n({spi2_cs1_n, spi2_cs0_n}),
    .i2c_scl_i(i2c0_scl_i), .i2c_scl_o(i2c0_scl_o), .i2c_scl_oe(i2c0_scl_oe),
    .i2c_sda_i(i2c0_sda_i), .i2c_sda_o(i2c0_sda_o), .i2c_sda_oe(i2c0_sda_oe),
    .gpio_i(gpio_i), .gpio_o(gpio_o), .gpio_oe(gpio_oe), .gpio_pue(gpio_pue), .gpio_ds(gpio_ds),
    .vid_r(lcd_r), .vid_g(lcd_g), .vid_b(lcd_b), .vid_hsync(lcd_hs), .vid_vsync(lcd_vs),
    .vid_de(lcd_de), .vid_pclk_en(vid_pclk_en),
    .i2s_bclk(i2s_bclk), .i2s_lrclk(i2s_lrck), .i2s_sd(i2s_dout));

  // PCLK is the system clock forwarded (the pad ring will use an inverted-clock output cell)
  assign lcd_pclk = clk25;

  assign jtag_tdo_o  = 1'b0;
  assign jtag_tdo_oe = 1'b0;

`undef CX_SLV
endmodule
`default_nettype wire
