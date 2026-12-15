// cx_clint.sv: core-local interruptor with the SiFive CLINT register layout (APB slave).
// Layout source: SiFive FU540-C000 Manual v1p4, ch. 9 "Core-Local Interruptor (CLINT)", table 36:
//   +0x0000 + 4*h  msip[h]      (bit 0)
//   +0x4000 + 8*h  mtimecmp[h]  (64 bit)
//   +0xBFF8        mtime        (64 bit)
// Linux: compatible "riscv,clint0" / "sifive,clint0" (drivers/clocksource/timer-clint.c);
// OpenSBI drives it in M-mode (lib/utils/timer/aclint_mtimer.c, lib/utils/ipi/aclint_mswi.c).
// mtime increments on every clock (25 MHz system clock, ARCHITECTURE.md sec. 3).
// A 64-bit access arrives as two 32-bit words, low first (axi2axil). Reading mtime's low word
// snapshots the high word, and a read of the high word that immediately follows returns the
// snapshot, so a 64-bit read is never torn by a carry between the two halves.
`default_nettype none
module cx_clint
  import cx_periph_pkg::*;
#(
  parameter int NH = NHART
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                psel,
  input  logic                penable,
  input  logic                pwrite,
  input  logic [CLINT_AW-1:0] paddr,
  input  logic [RW-1:0]       pwdata,
  input  logic [RW/8-1:0]     pstrb,
  output logic                pready,
  output logic [RW-1:0]       prdata,
  output logic                pslverr,
  output logic [NH-1:0]       msip,
  output logic [NH-1:0]       mtip,
  output logic [63:0]         mtime
);
  localparam logic [CLINT_AW-1:0] MSIP_OFF = 16'h0000, MTIMECMP_OFF = 16'h4000;
  localparam logic [CLINT_AW-1:0] MTIME_OFF = 16'hBFF8;
  localparam int HW = (NH > 1) ? $clog2(NH) : 1;

  logic [NH-1:0][63:0] mtimecmp;
  logic [31:0]         hi_snap;
  logic                snap_valid;
  logic                wr, rd;

  assign pready  = 1'b1;
  assign pslverr = 1'b0;
  assign wr = psel && penable && pwrite;
  assign rd = psel && penable && !pwrite;

  for (genvar h = 0; h < NH; h++) begin : g_tip
    assign mtip[h] = (mtime >= mtimecmp[h]);
  end

  function automatic logic [31:0] merge(logic [31:0] old, logic [31:0] nw, logic [3:0] be);
    for (int b = 0; b < 4; b++) if (be[b]) old[8*b +: 8] = nw[8*b +: 8];
    return old;
  endfunction

  // which register does paddr name?
  logic             is_msip, is_cmp, is_mtime_lo, is_mtime_hi;
  logic [HW-1:0]    msip_h, cmp_h;
  logic             cmp_hi;
  always_comb begin
    is_msip = 1'b0; is_cmp = 1'b0; msip_h = '0; cmp_h = '0; cmp_hi = paddr[2];
    for (int h = 0; h < NH; h++) begin
      if (paddr == MSIP_OFF + CLINT_AW'(4 * h)) begin is_msip = 1'b1; msip_h = HW'(h); end
      if (paddr[CLINT_AW-1:3] == MTIMECMP_OFF[CLINT_AW-1:3] + (CLINT_AW-3)'(h)) begin
        is_cmp = 1'b1; cmp_h = HW'(h);
      end
    end
    is_mtime_lo = (paddr == MTIME_OFF);
    is_mtime_hi = (paddr == MTIME_OFF + CLINT_AW'(4));
  end

  always_comb begin
    prdata = '0;
    if (is_msip)          prdata = {31'd0, msip[msip_h]};
    else if (is_cmp)      prdata = cmp_hi ? mtimecmp[cmp_h][63:32] : mtimecmp[cmp_h][31:0];
    else if (is_mtime_lo) prdata = mtime[31:0];
    else if (is_mtime_hi) prdata = snap_valid ? hi_snap : mtime[63:32];
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      msip <= '0; mtime <= '0; hi_snap <= '0; snap_valid <= 1'b0;
      for (int h = 0; h < NH; h++) mtimecmp[h] <= '1;   // no timer interrupt out of reset
    end else begin
      mtime <= mtime + 64'd1;
      if (psel && penable) begin
        snap_valid <= rd && is_mtime_lo;
        if (rd && is_mtime_lo) hi_snap <= mtime[63:32];
      end
      if (wr) begin
        if (is_msip && pstrb[0]) msip[msip_h] <= pwdata[0];
        if (is_cmp) begin
          if (cmp_hi) mtimecmp[cmp_h][63:32] <= merge(mtimecmp[cmp_h][63:32], pwdata, pstrb);
          else        mtimecmp[cmp_h][31:0]  <= merge(mtimecmp[cmp_h][31:0],  pwdata, pstrb);
        end
        if (is_mtime_lo) mtime[31:0]  <= merge(mtime[31:0],  pwdata, pstrb);
        if (is_mtime_hi) mtime[63:32] <= merge(mtime[63:32], pwdata, pstrb);
      end
    end
  end
endmodule
`default_nettype wire
