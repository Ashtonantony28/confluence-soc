// cx_display.sv: CX-1 display engine (CSRs on APB at 0x1005_0000, framebuffer reads on AXI4).
// Scans an RGB565 framebuffer out of memory: 640x480, or 320x240 with every pixel doubled in
// both directions, at VESA 640x480 timing (cx_vga_timing; 59.52 Hz at 25.000 MHz). Pixel 0 of a
// line is bits [15:0] of the lowest address (little-endian RGB565, Linux "r5g6b5").
// The fetcher issues 8-beat INCR bursts (64 B with a 64-bit bus) into a line FIFO whenever the
// FIFO has room for a whole burst, so FB_BASE and STRIDE must be 64-byte aligned (low bits are
// ignored) and no burst crosses a 4 KiB boundary. At the start of each vertical blank it drains
// its outstanding reads, empties the FIFO and latches CTRL / FB_BASE / STRIDE for the next frame,
// so a frame is always fetched from its first pixel. An active pixel with an empty FIFO shows
// black and increments UNDERFLOW (the rest of that frame is shifted; the next frame recovers).
// Outputs are registered and aligned: R/G/B, HSYNC/VSYNC (active low), DE; pclk_en is the pixel
// clock enable (1: the pixel clock is the system clock). irq = STATUS.vsync & CTRL.vsync_ie
// (PLIC source 8). Read responses with an error are used as data; there is no error report.
`default_nettype none
module cx_display
  import cx_periph_pkg::*;
#(
  parameter int DW = 64,            // AXI data width, a multiple of 16
  parameter int IDW = 4,
  parameter int BURST = 8,          // beats per read burst
  parameter int DEPTH = 64          // line FIFO words, >= 2 * BURST
) (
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
  // AXI4 read master (the write channels are not used)
  output logic [IDW-1:0]     m_arid,
  output logic [AW-1:0]      m_araddr,
  output logic [7:0]         m_arlen,
  output logic [2:0]         m_arsize,
  output logic [1:0]         m_arburst,
  output logic [3:0]         m_arcache,
  output logic [2:0]         m_arprot,
  output logic               m_arvalid,
  input  logic               m_arready,
  input  logic [IDW-1:0]     m_rid,
  input  logic [DW-1:0]      m_rdata,
  input  logic [1:0]         m_rresp,
  input  logic               m_rlast,
  input  logic               m_rvalid,
  output logic               m_rready,
  // video
  output logic [4:0]         vid_r,
  output logic [5:0]         vid_g,
  output logic [4:0]         vid_b,
  output logic               vid_hsync,
  output logic               vid_vsync,
  output logic               vid_de,
  output logic               vid_pclk_en,
  output logic               irq
);
  localparam int BYTES = DW / 8;
  localparam int PPW   = DW / PIX_BITS;                       // pixels per word
  localparam int PSW   = (PPW > 1) ? $clog2(PPW) : 1;
  localparam int BURST_BYTES = BURST * BYTES;
  localparam int ALIGN_SH = $clog2(BURST_BYTES);
  localparam int WPL_FULL = H_ACTIVE * PIX_BITS / 8 / BYTES;   // words per line, 640 mode
  localparam int WPL_HALF = WPL_FULL / 2;                      // 320 mode
  localparam int CW   = $clog2(DEPTH + 1);
  localparam int IFW  = CW + 1;
  localparam int WW   = $clog2(WPL_FULL + 1);
  localparam int LW   = $clog2(V_ACTIVE + 1);
  localparam logic [1:0] BURST_INCR = 2'b01;
  localparam logic [2:0] PROT_DATA = 3'b000;
  localparam logic [3:0] CACHE_NORMAL_NC = 4'b0011;           // normal non-cacheable bufferable
  localparam int XW = $clog2(H_TOTAL), YW = $clog2(V_TOTAL);

  // ---- CSRs
  cx_display_regs_pkg::cx_display_regs__in_t  hwif_in;
  cx_display_regs_pkg::cx_display_regs__out_t hwif_out;
  cx_display_regs u_regs (
    .clk(clk), .rst_n(rst_n),
    .s_apb_psel(psel), .s_apb_penable(penable), .s_apb_pwrite(pwrite), .s_apb_pprot(pprot),
    .s_apb_paddr(paddr), .s_apb_pwdata(pwdata), .s_apb_pstrb(pstrb), .s_apb_pready(pready),
    .s_apb_prdata(prdata), .s_apb_pslverr(pslverr),
    .hwif_in(hwif_in), .hwif_out(hwif_out));

  // ---- raster
  logic [XW-1:0] x;
  logic [YW-1:0] y;
  logic active, hs_n, vs_n, vblank, vb_start;
  cx_vga_timing u_tim (
    .clk(clk), .rst_n(rst_n), .x(x), .y(y), .active(active), .hsync_n(hs_n), .vsync_n(vs_n),
    .vblank(vblank), .vblank_start(vb_start));

  // ---- frame state, latched at the start of each vertical blank
  typedef enum logic [1:0] { RUN, DRAIN } fst_e;
  fst_e          fst;
  logic          frame_ok, s_mode, fifo_flush;
  logic [AW-1:0] s_base;
  logic [15:0]   s_stride;
  logic [IFW-1:0] inflight;
  logic [LW-1:0] fline;                      // output line being fetched
  logic [WW-1:0] fword;                      // word within the line
  logic [WW-1:0] wpl;
  assign wpl = s_mode ? WW'(WPL_HALF) : WW'(WPL_FULL);

  // ---- line FIFO
  logic [CW-1:0] fcount;
  logic          f_empty, f_full, f_pop, f_push;
  logic [DW-1:0] f_head;
  assign f_push = m_rvalid && frame_ok;
  cx_fifo #(.W(DW), .DEPTH(DEPTH)) u_fifo (
    .clk(clk), .rst_n(rst_n), .flush(fifo_flush), .limit(CW'(DEPTH)), .push(f_push),
    .din(m_rdata), .pop(f_pop), .head(f_head), .count(fcount), .empty(f_empty), .full(f_full));

  // ---- fetch
  logic          ar_go;
  logic [LW-1:0] src_line;
  assign src_line  = s_mode ? (fline >> 1) : fline;
  assign ar_go     = frame_ok && fst == RUN && !m_arvalid && (fline < LW'(V_ACTIVE)) &&
                     ((IFW+1)'(fcount) + (IFW+1)'(inflight) + (IFW+1)'(BURST) <= (IFW+1)'(DEPTH));
  assign m_arid    = '0;
  assign m_arlen   = 8'(BURST - 1);
  assign m_arsize  = 3'($clog2(BYTES));
  assign m_arburst = BURST_INCR;
  assign m_arcache = CACHE_NORMAL_NC;
  assign m_arprot  = PROT_DATA;
  assign m_rready  = 1'b1;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fst <= RUN; frame_ok <= 1'b0; s_mode <= 1'b0; s_base <= '0; s_stride <= '0;
      inflight <= '0; fline <= '0; fword <= '0; m_arvalid <= 1'b0; m_araddr <= '0;
      fifo_flush <= 1'b0;
    end else begin
      fifo_flush <= 1'b0;
      inflight <= inflight + ((m_arvalid && m_arready) ? IFW'(BURST) : '0) - IFW'(m_rvalid);
      if (m_arvalid && m_arready) m_arvalid <= 1'b0;
      if (ar_go) begin
        m_arvalid <= 1'b1;
        m_araddr  <= s_base + AW'(src_line) * AW'(s_stride) + AW'(fword) * AW'(BYTES);
        if (fword + WW'(BURST) == wpl) begin fword <= '0; fline <= fline + LW'(1); end
        else fword <= fword + WW'(BURST);
      end
      case (fst)
        RUN: if (vb_start) begin frame_ok <= 1'b0; fst <= DRAIN; end
        default: if (!m_arvalid && inflight == '0 && !m_rvalid) begin   // DRAIN
          fifo_flush <= 1'b1;
          fline <= '0; fword <= '0;
          s_mode   <= hwif_out.CTRL.mode.value;
          s_base   <= {hwif_out.FB_BASE.addr.value[AW-1:ALIGN_SH], ALIGN_SH'(0)};
          s_stride <= {hwif_out.STRIDE.bytes.value[15:ALIGN_SH], ALIGN_SH'(0)};
          frame_ok <= hwif_out.CTRL.enable.value;
          fst <= RUN;
        end
      endcase
    end
  end

  // ---- pixel output
  logic [PSW-1:0] psel_q;
  logic           sub;                       // second clock of a doubled pixel
  logic           show, uflow;
  logic [15:0]    pix;
  assign show  = active && frame_ok;
  assign uflow = show && f_empty;
  assign pix   = f_head[PIX_BITS * psel_q +: PIX_BITS];
  assign f_pop = show && !f_empty && (psel_q == PSW'(PPW - 1)) && (!s_mode || sub);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      psel_q <= '0; sub <= 1'b0;
      vid_r <= '0; vid_g <= '0; vid_b <= '0; vid_hsync <= 1'b1; vid_vsync <= 1'b1; vid_de <= 1'b0;
    end else begin
      if (!active) sub <= 1'b0;
      if (fifo_flush) psel_q <= '0;
      else if (show && !f_empty) begin
        sub <= !sub;
        if (!s_mode || sub) psel_q <= (psel_q == PSW'(PPW - 1)) ? '0 : psel_q + PSW'(1);
      end
      {vid_r, vid_g, vid_b} <= (show && !f_empty) ? pix : '0;
      vid_hsync <= hs_n;
      vid_vsync <= vs_n;
      vid_de    <= active;
    end
  end
  assign vid_pclk_en = 1'b1;

  // ---- status, counters, interrupt
  assign hwif_in.STATUS.vsync.hwset     = vb_start;
  assign hwif_in.STATUS.underflow.hwset = uflow;
  assign hwif_in.STATUS.vblank.next     = vblank;
  assign hwif_in.UNDERFLOW.count.incr   = uflow;
  assign hwif_in.FRAME.count.incr       = vb_start;
  assign hwif_in.RESOLUTION.width.next  = hwif_out.CTRL.mode.value ? 16'(H_ACTIVE / 2) : 16'(H_ACTIVE);
  assign hwif_in.RESOLUTION.height.next = hwif_out.CTRL.mode.value ? 16'(V_ACTIVE / 2) : 16'(V_ACTIVE);
  assign irq = hwif_out.STATUS.vsync.value && hwif_out.CTRL.vsync_ie.value;

  logic unused_ok;
  assign unused_ok = ^{m_rid, m_rresp, m_rlast, f_full, x, y, hwif_out.STATUS.underflow.value,
                       hwif_out.UNDERFLOW.count.value, hwif_out.FRAME.count.value,
                       hwif_out.FB_BASE.addr.value[ALIGN_SH-1:0],
                       hwif_out.STRIDE.bytes.value[ALIGN_SH-1:0]};
endmodule
`default_nettype wire
