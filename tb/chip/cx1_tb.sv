// cx1_tb.sv: CX-1 chip testbench top (Verilator, driven by tb/chip/cx1_main.cpp; ADR 0010).
// cx1_chip + the checking SDRAM model (tb/mem/cx_sdram_model.sv) on its pins, board pull-ups on
// the open-drain and active-low inputs. The C++ side drives clk/rst_n/boot/uart RX/gpio, decodes
// UART0 TX and the display pins, and loads software into SDRAM through sdram_bd_write.
`default_nettype none
module cx1_tb #(
  parameter string BOOTROM_FILE = "",
  parameter string DTB_FILE     = "",
  parameter bit    GPU          = 1'b1,
  parameter bit    NPU          = 1'b1
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic [1:0]  boot,
  input  logic        uart0_rx,
  output logic        uart0_tx,
  input  logic        uart1_rx,
  output logic        uart1_tx,
  input  logic [15:0] gpio_in,           // board drive of each GPIO pin when the chip does not
  output logic [15:0] gpio_out,          // resolved pin level
  output logic [15:0] gpio_oe,
  output logic [4:0]  lcd_r,
  output logic [5:0]  lcd_g,
  output logic [4:0]  lcd_b,
  output logic        lcd_hs,
  output logic        lcd_vs,
  output logic        lcd_de,
  output logic        i2s_bclk,
  output logic        i2s_lrck,
  output logic        i2s_dout,
  // simulation observation (hierarchical, not pins)
  output logic        test_pass,
  output logic        test_fail,
  output logic [15:0] test_code,
  output logic [31:0] sdram_viol,
  output logic        h0_retire,
  output logic [63:0] h0_pc,
  output logic [1:0]  h0_priv,
  output logic [63:0] h0_mcause,
  output logic [63:0] h0_mepc,
  output logic [63:0] h0_mtval
);
  logic [31:0] sd_dq_o, sd_dq_i, mdl_dq;
  logic        sd_dq_oe, mdl_dq_oe;
  logic        sd_clk, sd_cke, sd_cs_n, sd_ras_n, sd_cas_n, sd_we_n;
  logic [1:0]  sd_ba;
  logic [12:0] sd_a;
  logic [3:0]  sd_dqm;
  logic [15:0] g_o, g_oe;
  logic        scl_o, scl_oe, sda_o, sda_oe;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [15:0] g_pue, g_ds;
  logic        lcd_pclk, spi0_sck, spi0_mosi, spi0_cs_n, spi1_sck, spi1_mosi, spi1_cs_n;
  logic        spi2_sck, spi2_mosi, spi2_cs0_n, spi2_cs1_n, tdo_o, tdo_oe;
  /* verilator lint_on UNUSEDSIGNAL */

  cx1_chip #(.GPU(GPU), .NPU(NPU), .BOOTROM_FILE(BOOTROM_FILE), .DTB_FILE(DTB_FILE)) u_chip (
    .clk25(clk), .rst_n_pad(rst_n), .boot(boot),
    .sd_clk(sd_clk), .sd_cke(sd_cke), .sd_cs_n(sd_cs_n), .sd_ras_n(sd_ras_n), .sd_cas_n(sd_cas_n),
    .sd_we_n(sd_we_n), .sd_ba(sd_ba), .sd_a(sd_a), .sd_dqm(sd_dqm), .sd_dq_o(sd_dq_o),
    .sd_dq_oe(sd_dq_oe), .sd_dq_i(sd_dq_i),
    .lcd_r(lcd_r), .lcd_g(lcd_g), .lcd_b(lcd_b), .lcd_hs(lcd_hs), .lcd_vs(lcd_vs), .lcd_de(lcd_de),
    .lcd_pclk(lcd_pclk),
    .uart0_tx(uart0_tx), .uart0_rx(uart0_rx), .uart1_tx(uart1_tx), .uart1_rx(uart1_rx),
    .spi0_sck(spi0_sck), .spi0_mosi(spi0_mosi), .spi0_miso(1'b1), .spi0_cs0_n(spi0_cs_n),
    .spi1_sck(spi1_sck), .spi1_mosi(spi1_mosi), .spi1_miso(1'b1), .spi1_cs0_n(spi1_cs_n),
    .spi2_sck(spi2_sck), .spi2_mosi(spi2_mosi), .spi2_miso(1'b1), .spi2_cs0_n(spi2_cs0_n),
    .spi2_cs1_n(spi2_cs1_n),
    .i2c0_scl_o(scl_o), .i2c0_scl_oe(scl_oe), .i2c0_scl_i(!scl_oe),     // pull-up, no devices
    .i2c0_sda_o(sda_o), .i2c0_sda_oe(sda_oe), .i2c0_sda_i(!sda_oe),
    .i2s_bclk(i2s_bclk), .i2s_lrck(i2s_lrck), .i2s_dout(i2s_dout),
    .usb_int_n(1'b1), .eth_int_n(1'b1),
    .gpio_o(g_o), .gpio_oe(g_oe), .gpio_i(gpio_out), .gpio_pue(g_pue), .gpio_ds(g_ds),
    .jtag_tck(1'b0), .jtag_tms(1'b1), .jtag_tdi(1'b1), .jtag_tdo_o(tdo_o), .jtag_tdo_oe(tdo_oe));

  // GPIO pins: the chip wins where it drives, the board elsewhere
  assign gpio_out = (g_oe & g_o) | (~g_oe & gpio_in);
  assign gpio_oe  = g_oe;

  // SDRAM: two IS42S16320D modelled as one 32-bit device; DQ resolved here
  /* verilator lint_off UNUSEDSIGNAL */
  int unsigned ref_count, rd_count, wr_count, viol_count;
  logic        mode_set;
  logic [31:0] bd_rdata;
  /* verilator lint_on UNUSEDSIGNAL */
  cx_sdram_model u_sdram (
    .clk(sd_clk), .pwr_ok(rst_n), .cke(sd_cke), .cs_n(sd_cs_n), .ras_n(sd_ras_n), .cas_n(sd_cas_n),
    .we_n(sd_we_n), .ba(sd_ba), .a(sd_a), .dqm(sd_dqm), .dq_i(sd_dq_o), .dq_i_oe(sd_dq_oe),
    .dq_o(mdl_dq), .dq_oe(mdl_dq_oe), .viol_count(viol_count), .ref_count(ref_count),
    .rd_count(rd_count), .wr_count(wr_count), .mode_set(mode_set),
    .bd_we(1'b0), .bd_addr('0), .bd_wdata('0), .bd_rdata(bd_rdata));
  assign sd_dq_i    = mdl_dq_oe ? mdl_dq : 32'hFFFF_FFFF;
  assign sdram_viol = viol_count;

  // Backdoor: byte offset o from 0x8000_0000 -> controller map row o[26:14], bank o[13:12],
  // column o[11:2] (docs/computer/MEMORY.md) -> model word {bank, row, col}
  function automatic int unsigned sd_waddr(input int unsigned off);
    return {off[13:12], off[26:14], off[11:2]};
  endfunction
  export "DPI-C" function sdram_bd_write;
  function void sdram_bd_write(input int unsigned off, input int unsigned data);
    u_sdram.mem[25'(sd_waddr(off))] = data;
  endfunction
  export "DPI-C" function sdram_bd_read;
  function int unsigned sdram_bd_read(input int unsigned off);
    return u_sdram.mem.exists(25'(sd_waddr(off))) ? u_sdram.mem[25'(sd_waddr(off))] : 0;
  endfunction

  // observation
  assign test_pass  = u_chip.test_pass;
  assign test_fail  = u_chip.test_fail;
  assign test_code  = u_chip.test_code;
  assign h0_retire  = u_chip.h0_dbg_rv;
  assign h0_pc      = u_chip.h0_dbg_pc;
  assign h0_priv    = u_chip.h0_dbg_priv;
  assign h0_mcause  = u_chip.u_hart0.g_priv.u_core.u_csr.mcause_r;
  assign h0_mepc    = u_chip.u_hart0.g_priv.u_core.u_csr.mepc_r;
  assign h0_mtval   = u_chip.u_hart0.g_priv.u_core.u_csr.mtval_r;
endmodule
`default_nettype wire
