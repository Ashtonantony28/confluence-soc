// cx_sys_ctrl.sv: CX-1 system control at 0x1004_0000 (APB). Registers are generated from
// regs/cx_sys_ctrl_regs.rdl (ADR 0004); this wrapper adds the sifive_test finisher decode and
// the boot-pin synchroniser. Finisher source: QEMU hw/misc/sifive_test.c (FINISHER_PASS 0x5555,
// FINISHER_FAIL 0x3333 with the exit code in bits [31:16], FINISHER_RESET 0x7777).
// test_pass / test_fail / test_reset are one-cycle pulses for the testbench and the board's
// power/reset controller; test_code holds the last fail code.
`default_nettype none
module cx_sys_ctrl
  import cx_periph_pkg::*;
(
  input  logic               clk,
  input  logic               rst_n,
  input  logic               psel,
  input  logic               penable,
  input  logic               pwrite,
  input  logic [2:0]         pprot,
  input  logic [PAGE_AW-1:0] paddr,
  input  logic [RW-1:0]      pwdata,
  input  logic [RW/8-1:0]    pstrb,
  output logic               pready,
  output logic [RW-1:0]      prdata,
  output logic               pslverr,
  input  logic [1:0]         boot_pins,
  output logic               test_pass,
  output logic               test_fail,
  output logic [15:0]        test_code,
  output logic               test_reset
);
  cx_sys_ctrl_regs_pkg::cx_sys_ctrl_regs__in_t  hwif_in;
  cx_sys_ctrl_regs_pkg::cx_sys_ctrl_regs__out_t hwif_out;
  logic [1:0] boot_meta, boot_sync;

  cx_sys_ctrl_regs u_regs (
    .clk(clk), .rst_n(rst_n),
    .s_apb_psel(psel), .s_apb_penable(penable), .s_apb_pwrite(pwrite), .s_apb_pprot(pprot),
    .s_apb_paddr(paddr), .s_apb_pwdata(pwdata), .s_apb_pstrb(pstrb), .s_apb_pready(pready),
    .s_apb_prdata(prdata), .s_apb_pslverr(pslverr),
    .hwif_in(hwif_in), .hwif_out(hwif_out));

  assign hwif_in.BOOT_MODE.pins.next = boot_sync;

  // swmod pulses in the write cycle; the stored value is valid one cycle later
  logic        wr_test;
  logic [31:0] tv;
  assign tv = hwif_out.TEST.value.value;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      boot_meta <= '0; boot_sync <= '0; wr_test <= 1'b0;
      test_pass <= 1'b0; test_fail <= 1'b0; test_reset <= 1'b0; test_code <= '0;
    end else begin
      boot_meta <= boot_pins; boot_sync <= boot_meta;
      wr_test   <= hwif_out.TEST.value.swmod;
      test_pass  <= wr_test && tv == {16'd0, TEST_PASS};
      test_reset <= wr_test && tv == {16'd0, TEST_RESET};
      test_fail  <= wr_test && tv[15:0] == TEST_FAIL;
      if (wr_test && tv[15:0] == TEST_FAIL) test_code <= tv[31:16];
    end
  end
endmodule
`default_nettype wire
