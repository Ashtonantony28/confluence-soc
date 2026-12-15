// tb_cx_sys.sv: cocotb harness putting cx_sys_ctrl and cx_hart1_ctl side by side
// (two APB ports, prefixes sys_ and h1_).
`default_nettype none
module tb_cx_sys
  import cx_periph_pkg::*;
(
  input  logic clk,
  input  logic rst_n,
  input  logic sys_psel, input logic sys_penable, input logic sys_pwrite,
  input  logic [PAGE_AW-1:0] sys_paddr, input logic [RW-1:0] sys_pwdata,
  input  logic [RW/8-1:0] sys_pstrb,
  output logic sys_pready, output logic [RW-1:0] sys_prdata, output logic sys_pslverr,
  input  logic h1_psel, input logic h1_penable, input logic h1_pwrite,
  input  logic [PAGE_AW-1:0] h1_paddr, input logic [RW-1:0] h1_pwdata,
  input  logic [RW/8-1:0] h1_pstrb,
  output logic h1_pready, output logic [RW-1:0] h1_prdata, output logic h1_pslverr,
  input  logic [1:0] boot_pins,
  input  logic [NDMA-1:0] dma_err, input logic [15:0] hw_cfg, output logic dma_err_irq,
  output logic test_pass, output logic test_fail, output logic [15:0] test_code,
  output logic test_reset,
  output logic release_h1, output logic [63:0] start_pc, output logic mbox_irq,
  output logic h1_irq
);
  localparam logic [2:0] PPROT_DATA = 3'b000;
  cx_sys_ctrl u_sys (
    .clk(clk), .rst_n(rst_n), .psel(sys_psel), .penable(sys_penable), .pwrite(sys_pwrite),
    .pprot(PPROT_DATA), .paddr(sys_paddr), .pwdata(sys_pwdata), .pstrb(sys_pstrb),
    .pready(sys_pready), .prdata(sys_prdata), .pslverr(sys_pslverr), .boot_pins(boot_pins),
    .dma_err(dma_err), .hw_cfg(hw_cfg), .dma_err_irq(dma_err_irq),
    .test_pass(test_pass), .test_fail(test_fail), .test_code(test_code), .test_reset(test_reset));
  cx_hart1_ctl u_h1 (
    .clk(clk), .rst_n(rst_n), .psel(h1_psel), .penable(h1_penable), .pwrite(h1_pwrite),
    .pprot(PPROT_DATA), .paddr(h1_paddr), .pwdata(h1_pwdata), .pstrb(h1_pstrb),
    .pready(h1_pready), .prdata(h1_prdata), .pslverr(h1_pslverr), .release_h1(release_h1),
    .start_pc(start_pc), .mbox_irq(mbox_irq), .h1_irq(h1_irq));
endmodule
`default_nettype wire
