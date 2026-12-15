// cx_hart1_ctl.sv: CX-1 hart 1 control and mailbox at 0x1007_0000 (APB). Registers are
// generated from regs/cx_hart1_ctl_regs.rdl (ADR 0004); this wrapper wires the doorbell
// acknowledges to the doorbell clears and forms the two interrupt lines:
//   mbox_irq  -> PLIC source 11 (hart 1 rang hart 0)
//   h1_irq    -> hart 1's mailbox interrupt (hart 0 rang hart 1)
`default_nettype none
module cx_hart1_ctl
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
  output logic               release_h1,
  output logic [63:0]        start_pc,
  output logic               mbox_irq,
  output logic               h1_irq
);
  cx_hart1_ctl_regs_pkg::cx_hart1_ctl_regs__in_t  hwif_in;
  cx_hart1_ctl_regs_pkg::cx_hart1_ctl_regs__out_t hwif_out;

  cx_hart1_ctl_regs u_regs (
    .clk(clk), .rst_n(rst_n),
    .s_apb_psel(psel), .s_apb_penable(penable), .s_apb_pwrite(pwrite), .s_apb_pprot(pprot),
    .s_apb_paddr(paddr), .s_apb_pwdata(pwdata), .s_apb_pstrb(pstrb), .s_apb_pready(pready),
    .s_apb_prdata(prdata), .s_apb_pslverr(pslverr),
    .hwif_in(hwif_in), .hwif_out(hwif_out));

  assign hwif_in.DB_TO_H1.pending.hwclr = hwif_out.DB_TO_H1_ACK.ack.value;
  assign hwif_in.DB_TO_H0.pending.hwclr = hwif_out.DB_TO_H0_ACK.ack.value;
  assign release_h1 = hwif_out.CTRL.run.value;
  assign start_pc   = {hwif_out.START_PC_HI.value.value, hwif_out.START_PC_LO.value.value};
  assign mbox_irq   = hwif_out.DB_TO_H0.pending.value && hwif_out.IE.to_h0.value;
  assign h1_irq     = hwif_out.DB_TO_H1.pending.value && hwif_out.IE.to_h1.value;
endmodule
`default_nettype wire
