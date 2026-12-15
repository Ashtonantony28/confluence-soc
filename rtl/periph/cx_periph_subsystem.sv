// cx_periph_subsystem.sv: every CX-1 peripheral behind one AXI4 slave port (ADR 0008).
//   AXI4 slave -> axi2axil -> axil2apb -> cx_apb_decoder -> CLINT, PLIC, UART x2, SPI x3, I2C,
//   GPIO, sys_ctrl, display CSRs, hart 1 control, I2S
// The slave port takes full physical addresses and owns the windows of ARCHITECTURE.md sec. 3
// listed in cx_periph_pkg (SLV_BASE / SLV_MASK); anything else inside the windows the chip
// crossbar routes here answers SLVERR. Suggested crossbar entry: the last slave port with
// S_BASE 0x0000_0000 / S_MASK 0xE000_0000, after the boot ROM, SRAM, L2-control, GPU and NPU ports
// (confluence_xbar decodes first match first).
// The display engine's framebuffer reads leave on a separate AXI4 read-only master port.
// PLIC sources are wired as cx_periph_pkg says: 1 UART0, 2 UART1, 3-5 SPI0-2, 6 I2C0, 7 GPIO
// pin 0, 8 display vsync, 9 GPU, 10 NPU, 11 hart 1 mailbox, 12 USB INT#, 13 Ethernet INT#,
// 14 I2S FIFO low, 15 DMA master bus error (sys_ctrl DMA_ERR), 16-30 GPIO pins 1-15, 31 unused
// (Ferrite SPEC v0.4 sec. 4, ADR 0010). I2S audio out (0x1008_0000) is APB slave 12.
`default_nettype none
module cx_periph_subsystem
  import cx_periph_pkg::*;
#(
  parameter int DW      = 64,          // AXI4 slave data width
  parameter int IDW     = 6,           // AXI4 slave ID width
  parameter int DISP_DW = 64,          // display master data width
  parameter int DISP_IDW = 4
) (
  input  logic                clk,
  input  logic                rst_n,
  // ---- AXI4 slave (register accesses from the CPU cluster)
  input  logic [IDW-1:0]      s_awid,
  input  logic [AW-1:0]       s_awaddr,
  input  logic [7:0]          s_awlen,
  input  logic [2:0]          s_awsize,
  input  logic [1:0]          s_awburst,
  input  logic [2:0]          s_awprot,
  input  logic                s_awvalid,
  output logic                s_awready,
  input  logic [DW-1:0]       s_wdata,
  input  logic [DW/8-1:0]     s_wstrb,
  input  logic                s_wlast,
  input  logic                s_wvalid,
  output logic                s_wready,
  output logic [IDW-1:0]      s_bid,
  output logic [1:0]          s_bresp,
  output logic                s_bvalid,
  input  logic                s_bready,
  input  logic [IDW-1:0]      s_arid,
  input  logic [AW-1:0]       s_araddr,
  input  logic [7:0]          s_arlen,
  input  logic [2:0]          s_arsize,
  input  logic [1:0]          s_arburst,
  input  logic [2:0]          s_arprot,
  input  logic                s_arvalid,
  output logic                s_arready,
  output logic [IDW-1:0]      s_rid,
  output logic [DW-1:0]       s_rdata,
  output logic [1:0]          s_rresp,
  output logic                s_rlast,
  output logic                s_rvalid,
  input  logic                s_rready,
  // ---- AXI4 read master (display framebuffer)
  output logic [DISP_IDW-1:0] m_disp_arid,
  output logic [AW-1:0]       m_disp_araddr,
  output logic [7:0]          m_disp_arlen,
  output logic [2:0]          m_disp_arsize,
  output logic [1:0]          m_disp_arburst,
  output logic [3:0]          m_disp_arcache,
  output logic [2:0]          m_disp_arprot,
  output logic                m_disp_arvalid,
  input  logic                m_disp_arready,
  input  logic [DISP_IDW-1:0] m_disp_rid,
  input  logic [DISP_DW-1:0]  m_disp_rdata,
  input  logic [1:0]          m_disp_rresp,
  input  logic                m_disp_rlast,
  input  logic                m_disp_rvalid,
  output logic                m_disp_rready,
  // ---- to the harts
  output logic [NHART-1:0]    msip,
  output logic [NHART-1:0]    mtip,
  output logic [63:0]         mtime,
  output logic                hart0_meip,
  output logic                hart0_seip,
  output logic                hart1_meip,
  output logic                hart1_mbox_irq,
  output logic                hart1_run,
  output logic [63:0]         hart1_start_pc,
  // ---- on-chip interrupt inputs (level, synchronous)
  input  logic                irq_gpu,
  input  logic                irq_npu,
  input  logic [1:0]          dma_err,     // pulses: GPU (0) / NPU (1) master got SLVERR/DECERR
  input  logic [15:0]         hw_cfg,      // sys_ctrl HW_CFG value
  output logic [PLIC_NSRC:0]  irq_src,     // PLIC source vector, for observation
  // ---- simulation / board control (sifive_test finisher)
  output logic                test_pass,
  output logic                test_fail,
  output logic [15:0]         test_code,
  output logic                test_reset,
  // ---- pins
  input  logic [1:0]          boot_pins,
  input  logic                usb_int_n,
  input  logic                eth_int_n,
  input  logic [1:0]          uart_rx,
  output logic [1:0]          uart_tx,
  output logic                spi0_sck,
  output logic                spi0_mosi,
  input  logic                spi0_miso,
  output logic                spi0_cs_n,
  output logic                spi1_sck,
  output logic                spi1_mosi,
  input  logic                spi1_miso,
  output logic                spi1_cs_n,
  output logic                spi2_sck,
  output logic                spi2_mosi,
  input  logic                spi2_miso,
  output logic [1:0]          spi2_cs_n,
  input  logic                i2c_scl_i,
  output logic                i2c_scl_o,
  output logic                i2c_scl_oe,
  input  logic                i2c_sda_i,
  output logic                i2c_sda_o,
  output logic                i2c_sda_oe,
  input  logic [GPIO_N-1:0]   gpio_i,
  output logic [GPIO_N-1:0]   gpio_o,
  output logic [GPIO_N-1:0]   gpio_oe,
  output logic [GPIO_N-1:0]   gpio_pue,
  output logic [GPIO_N-1:0]   gpio_ds,
  output logic [4:0]          vid_r,
  output logic [5:0]          vid_g,
  output logic [4:0]          vid_b,
  output logic                vid_hsync,
  output logic                vid_vsync,
  output logic                vid_de,
  output logic                vid_pclk_en,
  output logic                i2s_bclk,
  output logic                i2s_lrclk,
  output logic                i2s_sd
);
  // ---------------------------------------------------------------- AXI4 -> AXI-Lite -> APB
  logic [AW-1:0]   l_awaddr, l_araddr;
  logic [2:0]      l_awprot, l_arprot;
  logic            l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready;
  logic            l_arvalid, l_arready, l_rvalid, l_rready;
  logic [RW-1:0]   l_wdata, l_rdata;
  logic [RW/8-1:0] l_wstrb;
  logic [1:0]      l_bresp, l_rresp;
  logic            unused_wlast;
  assign unused_wlast = s_wlast;     // axi2axil counts beats from AWLEN

  axi2axil #(.AW(AW), .DW(DW), .LDW(RW), .IDW(IDW)) u_axi2axil (
    .clk(clk), .rst_n(rst_n),
    .s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awsize(s_awsize),
    .s_awburst(s_awburst), .s_awprot(s_awprot), .s_awvalid(s_awvalid), .s_awready(s_awready),
    .s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wvalid(s_wvalid), .s_wready(s_wready),
    .s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready),
    .s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arsize(s_arsize),
    .s_arburst(s_arburst), .s_arprot(s_arprot), .s_arvalid(s_arvalid), .s_arready(s_arready),
    .s_rid(s_rid), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast), .s_rvalid(s_rvalid),
    .s_rready(s_rready),
    .m_awaddr(l_awaddr), .m_awprot(l_awprot), .m_awvalid(l_awvalid), .m_awready(l_awready),
    .m_wdata(l_wdata), .m_wstrb(l_wstrb), .m_wvalid(l_wvalid), .m_wready(l_wready),
    .m_bresp(l_bresp), .m_bvalid(l_bvalid), .m_bready(l_bready),
    .m_araddr(l_araddr), .m_arprot(l_arprot), .m_arvalid(l_arvalid), .m_arready(l_arready),
    .m_rdata(l_rdata), .m_rresp(l_rresp), .m_rvalid(l_rvalid), .m_rready(l_rready));

  logic [AW-1:0]   paddr;
  logic            psel, penable, pwrite, pready, pslverr;
  logic [RW-1:0]   pwdata, prdata;
  logic [RW/8-1:0] pstrb;
  logic [2:0]      pprot;

  axil2apb #(.AW(AW), .DW(RW)) u_axil2apb (
    .clk(clk), .rst_n(rst_n),
    .s_awaddr(l_awaddr), .s_awprot(l_awprot), .s_awvalid(l_awvalid), .s_awready(l_awready),
    .s_wdata(l_wdata), .s_wstrb(l_wstrb), .s_wvalid(l_wvalid), .s_wready(l_wready),
    .s_bresp(l_bresp), .s_bvalid(l_bvalid), .s_bready(l_bready),
    .s_araddr(l_araddr), .s_arprot(l_arprot), .s_arvalid(l_arvalid), .s_arready(l_arready),
    .s_rdata(l_rdata), .s_rresp(l_rresp), .s_rvalid(l_rvalid), .s_rready(l_rready),
    .paddr(paddr), .psel(psel), .penable(penable), .pwrite(pwrite), .pwdata(pwdata),
    .pstrb(pstrb), .pprot(pprot), .pready(pready), .prdata(prdata), .pslverr(pslverr));

  logic [NSLV-1:0]         s_psel, s_pready, s_pslverr;
  logic [NSLV-1:0][RW-1:0] s_prdata;

  cx_apb_decoder #(.NS(NSLV), .AW(AW), .DW(RW), .BASE(SLV_BASE), .MASK(SLV_MASK)) u_dec (
    .psel(psel), .paddr(paddr), .pready(pready), .prdata(prdata), .pslverr(pslverr),
    .s_psel(s_psel), .s_pready(s_pready), .s_prdata(s_prdata), .s_pslverr(s_pslverr));

  // ---------------------------------------------------------------- interrupt sources
  logic [GPIO_N-1:0] gpio_irq;
  logic uart0_irq, uart1_irq, spi0_irq, spi1_irq, spi2_irq, i2c_irq, disp_irq, mbox_irq;
  logic i2s_irq, dmaerr_irq;
  logic disp_rerr;                       // display read error (counts as a DMA bus error)
  assign disp_rerr = m_disp_rvalid && m_disp_rready && m_disp_rresp[1];
  logic [1:0] usb_s, eth_s;              // INT# pin synchronisers
  always_ff @(posedge clk) begin
    if (!rst_n) begin usb_s <= '1; eth_s <= '1; end
    else begin usb_s <= {usb_s[0], usb_int_n}; eth_s <= {eth_s[0], eth_int_n}; end
  end

  always_comb begin
    irq_src = '0;
    irq_src[SRC_UART0] = uart0_irq;
    irq_src[SRC_UART1] = uart1_irq;
    irq_src[SRC_SPI0]  = spi0_irq;
    irq_src[SRC_SPI1]  = spi1_irq;
    irq_src[SRC_SPI2]  = spi2_irq;
    irq_src[SRC_I2C0]  = i2c_irq;
    irq_src[SRC_GPIO0] = gpio_irq[0];
    irq_src[SRC_DISP]  = disp_irq;
    irq_src[SRC_GPU]   = irq_gpu;
    irq_src[SRC_NPU]   = irq_npu;
    irq_src[SRC_MBOX]  = mbox_irq;
    irq_src[SRC_USB]   = !usb_s[1];
    irq_src[SRC_ETH]   = !eth_s[1];
    irq_src[SRC_I2S]   = i2s_irq;
    irq_src[SRC_DMAERR] = dmaerr_irq;
    for (int p = 1; p < GPIO_N; p++) irq_src[SRC_GPIO1 + p - 1] = gpio_irq[p];
  end

  // ---------------------------------------------------------------- completers
  logic [PLIC_NCTX-1:0] eip;
  assign hart0_meip = eip[CTX_H0_M];
  assign hart0_seip = eip[CTX_H0_S];
  assign hart1_meip = eip[CTX_H1_M];

  cx_clint u_clint (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_CLINT]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[CLINT_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_CLINT]),
    .prdata(s_prdata[S_CLINT]), .pslverr(s_pslverr[S_CLINT]),
    .msip(msip), .mtip(mtip), .mtime(mtime));

  cx_plic u_plic (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_PLIC]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PLIC_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_PLIC]),
    .prdata(s_prdata[S_PLIC]), .pslverr(s_pslverr[S_PLIC]), .src(irq_src), .eip(eip));

  cx_uart16550 u_uart0 (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_UART0]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_UART0]),
    .prdata(s_prdata[S_UART0]), .pslverr(s_pslverr[S_UART0]),
    .rx(uart_rx[0]), .tx(uart_tx[0]), .irq(uart0_irq));

  cx_uart16550 u_uart1 (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_UART1]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_UART1]),
    .prdata(s_prdata[S_UART1]), .pslverr(s_pslverr[S_UART1]),
    .rx(uart_rx[1]), .tx(uart_tx[1]), .irq(uart1_irq));

  cx_spi #(.NCS(1)) u_spi0 (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_SPI0]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_SPI0]),
    .prdata(s_prdata[S_SPI0]), .pslverr(s_pslverr[S_SPI0]),
    .sck(spi0_sck), .mosi(spi0_mosi), .miso(spi0_miso), .cs_n(spi0_cs_n), .irq(spi0_irq));

  cx_spi #(.NCS(1)) u_spi1 (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_SPI1]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_SPI1]),
    .prdata(s_prdata[S_SPI1]), .pslverr(s_pslverr[S_SPI1]),
    .sck(spi1_sck), .mosi(spi1_mosi), .miso(spi1_miso), .cs_n(spi1_cs_n), .irq(spi1_irq));

  cx_spi #(.NCS(2)) u_spi2 (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_SPI2]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_SPI2]),
    .prdata(s_prdata[S_SPI2]), .pslverr(s_pslverr[S_SPI2]),
    .sck(spi2_sck), .mosi(spi2_mosi), .miso(spi2_miso), .cs_n(spi2_cs_n), .irq(spi2_irq));

  cx_i2c u_i2c0 (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_I2C0]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_I2C0]),
    .prdata(s_prdata[S_I2C0]), .pslverr(s_pslverr[S_I2C0]),
    .scl_i(i2c_scl_i), .scl_o(i2c_scl_o), .scl_oe(i2c_scl_oe),
    .sda_i(i2c_sda_i), .sda_o(i2c_sda_o), .sda_oe(i2c_sda_oe), .irq(i2c_irq));

  cx_gpio u_gpio (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_GPIO]), .penable(penable), .pwrite(pwrite),
    .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb), .pready(s_pready[S_GPIO]),
    .prdata(s_prdata[S_GPIO]), .pslverr(s_pslverr[S_GPIO]),
    .gpio_i(gpio_i), .gpio_o(gpio_o), .gpio_oe(gpio_oe), .gpio_pue(gpio_pue), .gpio_ds(gpio_ds),
    .irq(gpio_irq));

  cx_sys_ctrl u_sys (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_SYSCTL]), .penable(penable), .pwrite(pwrite),
    .pprot(pprot), .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb),
    .pready(s_pready[S_SYSCTL]), .prdata(s_prdata[S_SYSCTL]), .pslverr(s_pslverr[S_SYSCTL]),
    .boot_pins(boot_pins), .dma_err({disp_rerr, dma_err}), .hw_cfg(hw_cfg),
    .dma_err_irq(dmaerr_irq), .test_pass(test_pass), .test_fail(test_fail), .test_code(test_code),
    .test_reset(test_reset));

  cx_display #(.DW(DISP_DW), .IDW(DISP_IDW)) u_disp (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_DISP]), .penable(penable), .pwrite(pwrite),
    .pprot(pprot), .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb),
    .pready(s_pready[S_DISP]), .prdata(s_prdata[S_DISP]), .pslverr(s_pslverr[S_DISP]),
    .m_arid(m_disp_arid), .m_araddr(m_disp_araddr), .m_arlen(m_disp_arlen),
    .m_arsize(m_disp_arsize), .m_arburst(m_disp_arburst), .m_arcache(m_disp_arcache),
    .m_arprot(m_disp_arprot), .m_arvalid(m_disp_arvalid), .m_arready(m_disp_arready),
    .m_rid(m_disp_rid), .m_rdata(m_disp_rdata), .m_rresp(m_disp_rresp), .m_rlast(m_disp_rlast),
    .m_rvalid(m_disp_rvalid), .m_rready(m_disp_rready),
    .vid_r(vid_r), .vid_g(vid_g), .vid_b(vid_b), .vid_hsync(vid_hsync), .vid_vsync(vid_vsync),
    .vid_de(vid_de), .vid_pclk_en(vid_pclk_en), .irq(disp_irq));

  cx_hart1_ctl u_h1 (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_HART1]), .penable(penable), .pwrite(pwrite),
    .pprot(pprot), .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb),
    .pready(s_pready[S_HART1]), .prdata(s_prdata[S_HART1]), .pslverr(s_pslverr[S_HART1]),
    .release_h1(hart1_run), .start_pc(hart1_start_pc), .mbox_irq(mbox_irq),
    .h1_irq(hart1_mbox_irq));

  cx_i2s u_i2s (
    .clk(clk), .rst_n(rst_n), .psel(s_psel[S_I2S]), .penable(penable), .pwrite(pwrite),
    .pprot(pprot), .paddr(paddr[PAGE_AW-1:0]), .pwdata(pwdata), .pstrb(pstrb),
    .pready(s_pready[S_I2S]), .prdata(s_prdata[S_I2S]), .pslverr(s_pslverr[S_I2S]),
    .i2s_bclk(i2s_bclk), .i2s_lrclk(i2s_lrclk), .i2s_sd(i2s_sd), .irq(i2s_irq));
endmodule
`default_nettype wire
