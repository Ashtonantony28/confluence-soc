// cx_plic.sv: platform-level interrupt controller with the SiFive PLIC register layout (APB).
// Layout source: SiFive FU540-C000 Manual v1p4, ch. 10 "Platform-Level Interrupt Controller",
// and the RISC-V PLIC Specification v1.0.0 (riscv/riscv-plic-spec), sec. "Memory Map":
//   +0x000000 + 4*s          priority[s]           s = 1..NSRC (0 is reserved, reads 0)
//   +0x001000                pending[31:0]          read-only, bit s = source s
//   +0x002000 + 0x80*c       enable[c][31:0]        per context c
//   +0x200000 + 0x1000*c     threshold[c]
//   +0x200004 + 0x1000*c     claim (read) / complete (write)
// Linux: compatible "sifive,plic-1.0.0" (drivers/irqchip/irq-sifive-plic.c), "riscv,ndev" = NSRC.
// Each source has a level-triggered gateway: a high input sets pending once; the gateway then
// ignores the source until the claim/complete pair finishes, and re-arms on completion (a still
// high level sets pending again). A claim returns the highest-priority pending and enabled source
// with priority > 0 (ties go to the lowest ID) and clears its pending bit; the threshold masks
// only the eip notification, as in the spec text. A completion of a source not enabled for that
// context is ignored (FU540 manual sec. 10.7). Claim reads are side-effecting.
`default_nettype none
module cx_plic
  import cx_periph_pkg::*;
#(
  parameter int NSRC = PLIC_NSRC,      // <= 31: one pending/enable word
  parameter int NCTX = PLIC_NCTX,
  parameter int PW   = PLIC_PRIO_W
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               psel,
  input  logic               penable,
  input  logic               pwrite,
  input  logic [PLIC_AW-1:0] paddr,
  input  logic [RW-1:0]      pwdata,
  input  logic [RW/8-1:0]    pstrb,
  output logic               pready,
  output logic [RW-1:0]      prdata,
  output logic               pslverr,
  input  logic [NSRC:0]      src,      // src[s] = source s, level-sensitive, active high;
                                       // src[0] is ignored (ID 0 means "no interrupt")
  output logic [NCTX-1:0]    eip       // external interrupt pending per context
);
  localparam logic [PLIC_AW-1:0] PEND_OFF = 26'h000_1000, EN_OFF = 26'h000_2000;
  localparam logic [PLIC_AW-1:0] CTX_OFF  = 26'h020_0000;
  localparam int EN_STRIDE_SH = 7;     // 0x80 per context
  localparam int CTX_STRIDE_SH = 12;   // 0x1000 per context
  localparam int IDW = $clog2(NSRC + 1);
  localparam int CXW = (NCTX > 1) ? $clog2(NCTX) : 1;

  logic [NSRC:1][PW-1:0]   prio;
  logic [NSRC:1]           pending, active;            // active = claimed, not yet completed
  logic [NCTX-1:0][NSRC:1] enable;
  logic [NCTX-1:0][PW-1:0] threshold;
  logic [NCTX-1:0][IDW-1:0] best_id;
  logic [NCTX-1:0][PW-1:0]  best_prio;

  assign pready  = 1'b1;
  assign pslverr = 1'b0;
  logic unused_src0;
  assign unused_src0 = src[0];

  // ---- arbitration per context: highest priority, lowest ID on ties
  always_comb begin
    for (int c = 0; c < NCTX; c++) begin
      best_id[c] = '0; best_prio[c] = '0;
      for (int s = 1; s <= NSRC; s++)
        if (pending[s] && enable[c][s] && (prio[s] > best_prio[c])) begin
          best_id[c] = IDW'(s); best_prio[c] = prio[s];
        end
      eip[c] = (best_id[c] != '0) && (best_prio[c] > threshold[c]);
    end
  end

  // ---- address decode
  logic                is_prio, is_pend, is_en, is_thr, is_claim;
  logic [IDW-1:0]      a_src;
  logic [CXW-1:0]      a_ctx;
  always_comb begin
    is_prio = 1'b0; is_pend = 1'b0; is_en = 1'b0; is_thr = 1'b0; is_claim = 1'b0;
    a_src = '0; a_ctx = '0;
    if (paddr < PEND_OFF) begin
      if (paddr[1:0] == 2'b00 && paddr[PLIC_AW-1:2] != '0 &&
          paddr[PLIC_AW-1:2] <= (PLIC_AW-2)'(NSRC)) begin
        is_prio = 1'b1; a_src = IDW'(paddr[PLIC_AW-1:2]);
      end
    end else if (paddr == PEND_OFF) begin
      is_pend = 1'b1;
    end else begin
      for (int c = 0; c < NCTX; c++) begin
        if (paddr == EN_OFF + PLIC_AW'(c << EN_STRIDE_SH)) begin is_en = 1'b1; a_ctx = CXW'(c); end
        if (paddr == CTX_OFF + PLIC_AW'(c << CTX_STRIDE_SH)) begin is_thr = 1'b1; a_ctx = CXW'(c); end
        if (paddr == CTX_OFF + PLIC_AW'(c << CTX_STRIDE_SH) + PLIC_AW'(4)) begin
          is_claim = 1'b1; a_ctx = CXW'(c);
        end
      end
    end
  end

  always_comb begin
    prdata = '0;
    if (is_prio)       prdata = RW'(prio[a_src]);
    else if (is_pend)  prdata = RW'({pending, 1'b0});
    else if (is_en)    prdata = RW'({enable[a_ctx], 1'b0});
    else if (is_thr)   prdata = RW'(threshold[a_ctx]);
    else if (is_claim) prdata = RW'(best_id[a_ctx]);
  end

  logic wr, rd;
  logic [IDW-1:0] cmpl_id;
  assign wr = psel && penable && pwrite;
  assign rd = psel && penable && !pwrite;
  assign cmpl_id = IDW'(pwdata);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      prio <= '0; pending <= '0; active <= '0; enable <= '0; threshold <= '0;
    end else begin
      // gateways
      for (int s = 1; s <= NSRC; s++)
        if (src[s] && !pending[s] && !active[s]) pending[s] <= 1'b1;
      if (rd && is_claim && best_id[a_ctx] != '0) begin
        pending[best_id[a_ctx]] <= 1'b0;
        active[best_id[a_ctx]]  <= 1'b1;
      end
      if (wr) begin
        if (is_prio && pstrb[0]) prio[a_src] <= pwdata[PW-1:0];
        if (is_en) for (int s = 1; s <= NSRC; s++) if (pstrb[s / 8]) enable[a_ctx][s] <= pwdata[s];
        if (is_thr && pstrb[0]) threshold[a_ctx] <= pwdata[PW-1:0];
        if (is_claim && pwdata != '0 && pwdata <= RW'(NSRC)
`ifndef MUTANT_PLIC_COMPLETE_ANY
            && enable[a_ctx][cmpl_id]
`endif
           )
          active[cmpl_id] <= 1'b0;
      end
    end
  end
endmodule
`default_nettype wire
