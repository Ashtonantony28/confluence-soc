// cx_l2.sv: CX-1 shared L2 cache (ADR 0007, docs/computer/MEMORY.md).
//
// - Set-associative, write-back, write-allocate; blocking (one request at a time), which also
//   serialises the two harts: every request is complete before the next one starts.
// - Two upstream ports (cx_l1_port, one per hart), round robin with the maintenance engine.
//   L2_RD_LINE returns a whole line; L2_WR merges a byte-strobed beat into the line.
//   Requests outside the cacheable windows pass straight through as one AXI beat (uncached
//   device access, issued exactly once). Cacheable writes to the boot ROM answer an error.
// - Coherence: every cacheable write from hart h sends inv_valid/inv_addr to hart !h's L1 D$
//   in the cycle the L2 line is updated (L1 D$ are write-through, so the L2 always holds the
//   newest data and an invalidate is all the other hart needs).
// - One AXI4 master: line refills and write-backs are INCR bursts of LINE_BYTES/(DW/8) beats,
//   uncached accesses single beats. One transaction outstanding, ID 0.
// - Maintenance CSRs at 0x1006_0000 (regs/cx_l2_ctl.rdl, PeakRDL-generated cx_l2_ctl): clean /
//   invalidate / clean+invalidate by address range or whole cache, hit / miss / write-back
//   counters, busy bit. The engine processes one line (range) or one way of one set (whole
//   cache) per arbitration turn, so the harts keep running during a flush. Invalidations also
//   go to both harts' L1 D$.
// Tags {valid, dirty, tag} and data live in cx_sram_1rw arrays (one tag and one line-wide data
// array per way); after reset the tags are cleared by a walk over all sets (STATUS.BUSY).
`default_nettype none
module cx_l2
  import cx_mem_pkg::*;
#(
  parameter int SIZE_BYTES = 65536,
  parameter int WAYS       = 4,
  parameter int LINE_BYTES = 32,
  parameter int DW         = 64,          // AXI data width = upstream beat width (XLEN)
  parameter int IDW        = 4,
  localparam int NP        = 2,           // upstream ports (harts)
  localparam int LINE_BITS = LINE_BYTES * 8
) (
  input  logic                     clk,
  input  logic                     rst_n,
  // ---- upstream ports (index = hart)
  input  logic [NP-1:0]            up_req_valid,
  output logic [NP-1:0]            up_req_ready,
  input  logic [NP-1:0][1:0]       up_req_op,        // cx_mem_pkg::l2_op_e
  input  logic [NP-1:0][PA_W-1:0]  up_req_addr,
  input  logic [NP-1:0][2:0]       up_req_size,
  input  logic [NP-1:0][DW-1:0]    up_req_wdata,
  input  logic [NP-1:0][DW/8-1:0]  up_req_wstrb,
  input  logic [NP-1:0]            up_req_inst,
  output logic [NP-1:0]            up_resp_valid,
  output logic [LINE_BITS-1:0]     up_resp_data,     // shared by both ports
  output logic                     up_resp_err,
  output logic [NP-1:0]            up_inv_valid,
  output logic [PA_W-1:0]          up_inv_addr,      // shared by both ports
  output logic                     up_inv_all,       // both L1 D$: drop everything
  // ---- maintenance CSRs (AXI4-Lite slave, 4 KiB window)
  input  logic                     s_axil_awvalid,
  output logic                     s_axil_awready,
  input  logic [11:0]              s_axil_awaddr,
  input  logic [2:0]               s_axil_awprot,
  input  logic                     s_axil_wvalid,
  output logic                     s_axil_wready,
  input  logic [31:0]              s_axil_wdata,
  input  logic [3:0]               s_axil_wstrb,
  output logic                     s_axil_bvalid,
  input  logic                     s_axil_bready,
  output logic [1:0]               s_axil_bresp,
  input  logic                     s_axil_arvalid,
  output logic                     s_axil_arready,
  input  logic [11:0]              s_axil_araddr,
  input  logic [2:0]               s_axil_arprot,
  output logic                     s_axil_rvalid,
  input  logic                     s_axil_rready,
  output logic [31:0]              s_axil_rdata,
  output logic [1:0]               s_axil_rresp,
  // ---- AXI4 master (to the crossbar)
  output logic [IDW-1:0]           m_awid,
  output logic [PA_W-1:0]          m_awaddr,
  output logic [7:0]               m_awlen,
  output logic [2:0]               m_awsize,
  output logic [1:0]               m_awburst,
  output logic                     m_awlock,
  output logic [3:0]               m_awcache,
  output logic [2:0]               m_awprot,
  output logic [3:0]               m_awqos,
  output logic                     m_awvalid,
  input  logic                     m_awready,
  output logic [DW-1:0]            m_wdata,
  output logic [DW/8-1:0]          m_wstrb,
  output logic                     m_wlast,
  output logic                     m_wvalid,
  input  logic                     m_wready,
  input  logic [IDW-1:0]           m_bid,
  input  logic [1:0]               m_bresp,
  input  logic                     m_bvalid,
  output logic                     m_bready,
  output logic [IDW-1:0]           m_arid,
  output logic [PA_W-1:0]          m_araddr,
  output logic [7:0]               m_arlen,
  output logic [2:0]               m_arsize,
  output logic [1:0]               m_arburst,
  output logic                     m_arlock,
  output logic [3:0]               m_arcache,
  output logic [2:0]               m_arprot,
  output logic [3:0]               m_arqos,
  output logic                     m_arvalid,
  input  logic                     m_arready,
  input  logic [IDW-1:0]           m_rid,
  input  logic [DW-1:0]            m_rdata,
  input  logic [1:0]               m_rresp,
  input  logic                     m_rlast,
  input  logic                     m_rvalid,
  output logic                     m_rready
);
  localparam int SETS   = SIZE_BYTES / (WAYS * LINE_BYTES);
  localparam int OFF_W  = $clog2(LINE_BYTES);
  localparam int IDX_W  = (SETS > 1) ? $clog2(SETS) : 1;
  localparam int TAG_W  = PA_W - OFF_W - IDX_W;
  localparam int WAY_W  = (WAYS > 1) ? $clog2(WAYS) : 1;
  localparam int NB     = DW / 8;
  localparam int BEATS  = LINE_BYTES / NB;
  localparam int BEAT_W = (BEATS > 1) ? $clog2(BEATS) : 1;
  localparam int TW     = TAG_W + 2;                     // {valid, dirty, tag}
  localparam logic [2:0] SIZE_BEAT  = 3'($clog2(NB));
  localparam logic [3:0] CACHE_WBRA = 4'b1111;           // write-back, read/write-allocate
  localparam logic [3:0] CACHE_DEV  = 4'b0000;           // device non-bufferable
  localparam logic [IDW-1:0] AXI_ID = '0;
  // maintenance opcodes (regs/cx_l2_ctl.rdl CMD.OP)
  localparam logic [2:0] MOP_CLEAN = 3'd1, MOP_INV = 3'd2, MOP_CINV = 3'd3,
                         MOP_FLUSH_ALL = 3'd4, MOP_CLEAN_ALL = 3'd5, MOP_INV_ALL = 3'd6;

  initial begin
    if (SETS * WAYS * LINE_BYTES != SIZE_BYTES || (SETS & (SETS - 1)) != 0)
      $fatal(1, "cx_l2: SIZE_BYTES / (WAYS*LINE_BYTES) must be a power of 2");
    if (BEATS < 1 || BEATS * NB != LINE_BYTES) $fatal(1, "cx_l2: LINE_BYTES must be a multiple of DW/8");
  end

  /* verilator lint_off UNUSEDSIGNAL */   // helpers slice address fields
  function automatic logic [IDX_W-1:0] idx_of(input logic [PA_W-1:0] a);
    return a[OFF_W +: IDX_W];
  endfunction
  function automatic logic [TAG_W-1:0] tag_of(input logic [PA_W-1:0] a);
    return a[PA_W-1 -: TAG_W];
  endfunction
  function automatic logic is_rom(input logic [PA_W-1:0] a);
    return a >= BOOTROM_BASE && a < BOOTROM_BASE + BOOTROM_SIZE;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  typedef enum logic [4:0] {
    S_INIT, S_IDLE, S_LOOK, S_WB_AW, S_WB_W, S_WB_B, S_RF_AR, S_RF_R, S_FILL,
    S_UNC_AR, S_UNC_R, S_UNC_AW, S_UNC_W, S_UNC_B, S_M_LOOK, S_RESP
  } state_e;
  state_e st;

  // ---- current request ----
  logic                 r_port, r_inst, r_err, r_wb_then_fill;
  l2_op_e               r_op;
  logic [PA_W-1:0]      r_addr;
  logic [2:0]           r_size;
  logic [DW-1:0]        r_wdata;
  logic [NB-1:0]        r_wstrb;
  logic [WAY_W-1:0]     v_way;                // victim / maintenance way
  logic [PA_W-1:0]      wb_addr;
  logic [LINE_BITS-1:0] linebuf, resp_q;
  logic [BEAT_W-1:0]    beat;
  logic [IDX_W-1:0]     init_idx;

  // ---- maintenance engine state ----
  logic             m_active;
  logic [2:0]       m_op;
  logic [PA_W-1:0]  m_cur;
  logic [PA_W:0]    m_end;
  logic [IDX_W-1:0] m_set;
  logic [WAY_W-1:0] m_way;
  logic [31:0]      cnt_hit, cnt_miss, cnt_wb;
  logic             wb_err_pulse;
  logic             m_start, m_go_inval_all;
  assign m_start        = hwif_out.CMD.go.value && !m_active;
  assign m_go_inval_all = (hwif_out.CMD.op.value == MOP_FLUSH_ALL) || (hwif_out.CMD.op.value == MOP_INV_ALL);

  // ---- CSR block (generated, ADR 0004) ----
  cx_l2_ctl_pkg::cx_l2_ctl__in_t  hwif_in;
  cx_l2_ctl_pkg::cx_l2_ctl__out_t hwif_out;
  cx_l2_ctl u_csr (
    .clk(clk), .rst_n(rst_n),
    .s_axil_awready(s_axil_awready), .s_axil_awvalid(s_axil_awvalid), .s_axil_awaddr(s_axil_awaddr),
    .s_axil_awprot(s_axil_awprot), .s_axil_wready(s_axil_wready), .s_axil_wvalid(s_axil_wvalid),
    .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb), .s_axil_bready(s_axil_bready),
    .s_axil_bvalid(s_axil_bvalid), .s_axil_bresp(s_axil_bresp), .s_axil_arready(s_axil_arready),
    .s_axil_arvalid(s_axil_arvalid), .s_axil_araddr(s_axil_araddr), .s_axil_arprot(s_axil_arprot),
    .s_axil_rready(s_axil_rready), .s_axil_rvalid(s_axil_rvalid), .s_axil_rdata(s_axil_rdata),
    .s_axil_rresp(s_axil_rresp), .hwif_in(hwif_in), .hwif_out(hwif_out));
  assign hwif_in.STATUS.busy.next     = m_active || (st == S_INIT);
  assign hwif_in.STATUS.wb_err.hwset  = wb_err_pulse;
  assign hwif_in.HITS.count.next      = cnt_hit;
  assign hwif_in.MISSES.count.next    = cnt_miss;
  assign hwif_in.WRITEBACKS.count.next = cnt_wb;

  // ---- arrays ----
  logic                  arr_rd;
  logic [IDX_W-1:0]      arr_idx;
  logic [WAYS-1:0]       tag_we, data_we;
  logic [TW-1:0]         tag_wdata;
  logic [LINE_BYTES-1:0] data_mask;
  logic [LINE_BITS-1:0]  data_wdata;
  logic [TW-1:0]         tq [WAYS];
  logic [LINE_BITS-1:0]  dq [WAYS];
  for (genvar w = 0; w < WAYS; w++) begin : g_way
    cx_sram_1rw #(.DEPTH(SETS), .WIDTH(TW), .MASK_W(1)) u_tag (
      .clk(clk), .en(arr_rd || tag_we[w]), .we(tag_we[w]), .addr(arr_idx), .wmask(1'b1),
      .wdata(tag_wdata), .rdata(tq[w]));
    cx_sram_1rw #(.DEPTH(SETS), .WIDTH(LINE_BITS), .MASK_W(LINE_BYTES)) u_data (
      .clk(clk), .en(arr_rd || data_we[w]), .we(data_we[w]), .addr(arr_idx), .wmask(data_mask),
      .wdata(data_wdata), .rdata(dq[w]));
  end

  // ---- lookup on the registered request (or the maintenance line) ----
  logic [IDX_W-1:0] r_idx;
  logic [PA_W-1:0]  look_addr;
  logic [WAYS-1:0]  t_valid, t_dirty, hit_way;
  logic             hit;
  logic [WAY_W-1:0] hit_idx, victim, rr_ptr;
  assign r_idx = idx_of(r_addr);
  assign look_addr = (st == S_M_LOOK) ? m_cur : r_addr;
  always_comb begin
    hit_way = '0; hit_idx = '0;
    for (int w = 0; w < WAYS; w++) begin
      t_valid[w] = tq[w][TW-1];
      t_dirty[w] = tq[w][TW-2];
      if (t_valid[w] && tq[w][TAG_W-1:0] == tag_of(look_addr)) begin
        hit_way[w] = 1'b1; hit_idx = WAY_W'(w);
      end
    end
    hit = |hit_way;
    victim = rr_ptr;
    for (int w = WAYS - 1; w >= 0; w--)
      if (!t_valid[w]) victim = WAY_W'(w);
  end

  // write merge of the registered beat into a line
  logic [LINE_BYTES-1:0] wr_mask;
  logic [LINE_BITS-1:0]  wr_line, merged;
  always_comb begin
    wr_mask = LINE_BYTES'(r_wstrb) << (NB * int'(r_addr[OFF_W-1:$clog2(NB)]));
    wr_line = {BEATS{r_wdata}};
    for (int b = 0; b < LINE_BYTES; b++)
      merged[8*b +: 8] = wr_mask[b] ? wr_line[8*b +: 8] : linebuf[8*b +: 8];
  end

  // ---- maintenance decode ----
  logic m_whole, m_clean, m_inval, m_req, m_last;
  logic [IDX_W-1:0] m_idx;
  assign m_whole = (m_op == MOP_FLUSH_ALL) || (m_op == MOP_CLEAN_ALL) || (m_op == MOP_INV_ALL);
  assign m_clean = (m_op == MOP_CLEAN) || (m_op == MOP_CINV) || (m_op == MOP_FLUSH_ALL) || (m_op == MOP_CLEAN_ALL);
  assign m_inval = (m_op == MOP_INV) || (m_op == MOP_CINV) || (m_op == MOP_FLUSH_ALL) || (m_op == MOP_INV_ALL);
  assign m_req   = m_active && (st != S_INIT);
  assign m_idx   = m_whole ? m_set : idx_of(m_cur);
  assign m_last  = m_whole ? (m_set == IDX_W'(SETS - 1) && m_way == WAY_W'(WAYS - 1))
                           : ({1'b0, m_cur} + (PA_W+1)'(LINE_BYTES) >= m_end);
  // the line the maintenance step works on, in S_M_LOOK
  logic             ms_hit;
  logic [WAY_W-1:0] ms_way;
  always_comb begin
    ms_way = m_whole ? m_way : hit_idx;
    ms_hit = m_whole ? t_valid[m_way] : hit;
  end

  // ---- arbitration: hart 0, hart 1, maintenance ----
  logic [2:0] arb_gnt;
  logic       arb_take;
  assign arb_take = (st == S_IDLE) && (|arb_gnt);
  cf_rr_arb #(.N(3)) u_arb (
    .clk(clk), .rst_n(rst_n), .req({m_req, up_req_valid} & {3{st == S_IDLE}}),
    .hold(1'b0), .advance(arb_take), .gnt(arb_gnt));
  assign up_req_ready = (st == S_IDLE) ? arb_gnt[NP-1:0] : '0;

  logic          g_port;
  logic [PA_W-1:0] g_addr;
  assign g_port = arb_gnt[1];
  assign g_addr = up_req_addr[g_port];

  // ---- array control, responses, invalidates (combinational) ----
  logic inv_other, inv_both;
  always_comb begin
    arr_rd = 1'b0; arr_idx = r_idx; tag_we = '0; data_we = '0; tag_wdata = '0;
    data_mask = '0; data_wdata = wr_line; inv_other = 1'b0; inv_both = 1'b0;
    up_inv_addr = {r_addr[PA_W-1:OFF_W], {OFF_W{1'b0}}};
    unique case (st)
      S_INIT:  begin arr_idx = init_idx; tag_we = '1; end
      S_IDLE:  if (arb_gnt[2]) begin arr_rd = 1'b1; arr_idx = m_idx; end
               else if (|arb_gnt[NP-1:0] && is_cacheable(g_addr)) begin
                 arr_rd = 1'b1; arr_idx = idx_of(g_addr);
               end
      S_LOOK:  if (hit && r_op == L2_WR) begin
                 data_we[hit_idx] = 1'b1; data_mask = wr_mask;
                 tag_we[hit_idx] = 1'b1; tag_wdata = {1'b1, 1'b1, tag_of(r_addr)};
                 inv_other = 1'b1;
               end
      S_FILL:  if (!r_err) begin
                 data_we[v_way] = 1'b1; data_mask = '1;
                 data_wdata = (r_op == L2_WR) ? merged : linebuf;
                 tag_we[v_way] = 1'b1; tag_wdata = {1'b1, r_op == L2_WR, tag_of(r_addr)};
                 inv_other = (r_op == L2_WR);
               end
      S_M_LOOK: if (!(ms_hit && m_clean && t_dirty[ms_way]) && m_inval) begin
                 // the L2 does not include the L1s: a range invalidation reaches the L1 D$
                 // even when the L2 no longer holds the line
                 if (ms_hit) begin arr_idx = m_idx; tag_we[ms_way] = 1'b1; tag_wdata = '0; end
                 inv_both = !m_whole || ms_hit;
                 up_inv_addr = m_whole ? {tq[ms_way][TAG_W-1:0], m_idx, {OFF_W{1'b0}}} : m_cur;
               end
      S_WB_B:  if (m_bvalid && !r_wb_then_fill) begin       // maintenance write-back done
                 arr_idx = m_idx; tag_we[v_way] = 1'b1;
                 tag_wdata = m_inval ? '0 : {1'b1, 1'b0, wb_addr[PA_W-1 -: TAG_W]};
                 inv_both = m_inval; up_inv_addr = wb_addr;
               end
      default: ;
    endcase
`ifdef MUTANT_CX_NO_INV
    up_inv_valid = '0;
`else
    up_inv_valid = inv_both ? '1 : (inv_other ? (NP'(1) << !r_port) : '0);
`endif
    // whole-cache invalidation: the L1 D$ may hold lines the L2 has already evicted
    up_inv_all    = m_start && m_go_inval_all;
    up_resp_valid = (st == S_RESP) ? (NP'(1) << r_port) : '0;
    up_resp_data  = resp_q;
    up_resp_err   = r_err;
  end

  // ---- AXI4 master ----
  assign m_awid = AXI_ID; assign m_arid = AXI_ID;
  assign m_awburst = AXI_BURST_INCR; assign m_arburst = AXI_BURST_INCR;
  assign m_awlock = 1'b0; assign m_arlock = 1'b0; assign m_awqos = '0; assign m_arqos = '0;
  always_comb begin
    m_awvalid = (st == S_WB_AW) || (st == S_UNC_AW);
    m_awaddr  = (st == S_UNC_AW) ? r_addr : wb_addr;
    m_awlen   = (st == S_UNC_AW) ? 8'd0 : 8'(BEATS - 1);
    m_awsize  = (st == S_UNC_AW) ? r_size : SIZE_BEAT;
    m_awcache = (st == S_UNC_AW) ? CACHE_DEV : CACHE_WBRA;
    m_awprot  = '0;
    m_wvalid  = (st == S_WB_W) || (st == S_UNC_W);
    m_wdata   = (st == S_UNC_W) ? r_wdata : linebuf[DW*beat +: DW];
    m_wstrb   = (st == S_UNC_W) ? r_wstrb : '1;
    m_wlast   = (st == S_UNC_W) || (beat == BEAT_W'(BEATS - 1));
    m_bready  = (st == S_WB_B) || (st == S_UNC_B);
    m_arvalid = (st == S_RF_AR) || (st == S_UNC_AR);
    m_araddr  = (st == S_UNC_AR) ? r_addr : {r_addr[PA_W-1:OFF_W], {OFF_W{1'b0}}};
    m_arlen   = (st == S_UNC_AR) ? 8'd0 : 8'(BEATS - 1);
    m_arsize  = (st == S_UNC_AR) ? r_size : SIZE_BEAT;
    m_arcache = (st == S_UNC_AR) ? CACHE_DEV : CACHE_WBRA;
    m_arprot  = {r_inst, 2'b00};
    m_rready  = (st == S_RF_R) || (st == S_UNC_R);
  end

  // ---- sequencing ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= S_INIT; init_idx <= '0;
      r_port <= 1'b0; r_inst <= 1'b0; r_err <= 1'b0; r_wb_then_fill <= 1'b0; r_op <= L2_RD;
      r_addr <= '0; r_size <= '0; r_wdata <= '0; r_wstrb <= '0; v_way <= '0; wb_addr <= '0;
      linebuf <= '0; resp_q <= '0; beat <= '0; rr_ptr <= '0;
      m_active <= 1'b0; m_op <= '0; m_cur <= '0; m_end <= '0; m_set <= '0; m_way <= '0;
      cnt_hit <= '0; cnt_miss <= '0; cnt_wb <= '0; wb_err_pulse <= 1'b0;
    end else begin
      wb_err_pulse <= 1'b0;
      if (hwif_out.CMD.clr_stats.value) begin cnt_hit <= '0; cnt_miss <= '0; cnt_wb <= '0; end
      if (hwif_out.CMD.go.value && !m_active) begin
        logic [PA_W:0] range_end;
        range_end = {1'b0, hwif_out.START.addr.value} + {1'b0, hwif_out.LENGTH.len.value};
        m_op  <= hwif_out.CMD.op.value;
        m_cur <= {hwif_out.START.addr.value[PA_W-1:OFF_W], {OFF_W{1'b0}}};
        m_end <= range_end;
        m_set <= '0; m_way <= '0;
        m_active <= (hwif_out.CMD.op.value >= MOP_FLUSH_ALL && hwif_out.CMD.op.value <= MOP_INV_ALL)
                 || (hwif_out.CMD.op.value >= MOP_CLEAN && hwif_out.CMD.op.value <= MOP_CINV
                     && hwif_out.LENGTH.len.value != '0);
      end
      unique case (st)
        S_INIT:  begin
                   init_idx <= init_idx + 1'b1;
                   if (init_idx == IDX_W'(SETS - 1)) st <= S_IDLE;
                 end
        S_IDLE:  if (arb_gnt[2]) st <= S_M_LOOK;
                 else if (|arb_gnt[NP-1:0]) begin
                   r_port  <= g_port;
                   r_op    <= l2_op_e'(up_req_op[g_port]);
                   r_addr  <= g_addr;
                   r_size  <= up_req_size[g_port];
                   r_wdata <= up_req_wdata[g_port];
                   r_wstrb <= up_req_wstrb[g_port];
                   r_inst  <= up_req_inst[g_port];
                   r_err   <= 1'b0;
                   if (!is_cacheable(g_addr))
                     st <= (l2_op_e'(up_req_op[g_port]) == L2_WR) ? S_UNC_AW : S_UNC_AR;
                   else if (l2_op_e'(up_req_op[g_port]) == L2_WR && is_rom(g_addr)) begin
                     r_err <= 1'b1; st <= S_RESP;
                   end else st <= S_LOOK;
                 end
        S_LOOK:  if (hit) begin
                   cnt_hit <= cnt_hit + 1'b1;
                   resp_q  <= dq[hit_idx];
                   st      <= S_RESP;
                 end else begin
                   cnt_miss <= cnt_miss + 1'b1;
                   v_way    <= victim;
                   rr_ptr   <= rr_ptr + 1'b1;
                   if (t_valid[victim] && t_dirty[victim]) begin
                     linebuf <= dq[victim];
                     wb_addr <= {tq[victim][TAG_W-1:0], r_idx, {OFF_W{1'b0}}};
                     r_wb_then_fill <= 1'b1;
                     st <= S_WB_AW;
                   end else st <= S_RF_AR;
                 end
        S_WB_AW: if (m_awready) begin beat <= '0; st <= S_WB_W; end
        S_WB_W:  if (m_wready) begin
                   beat <= beat + 1'b1;
                   if (beat == BEAT_W'(BEATS - 1)) st <= S_WB_B;
                 end
        S_WB_B:  if (m_bvalid) begin
                   cnt_wb <= cnt_wb + 1'b1;
                   if (m_bresp != AXI_RESP_OKAY) wb_err_pulse <= 1'b1;
                   if (r_wb_then_fill) st <= S_RF_AR;
                   else begin                                  // maintenance step finished
                     st <= S_IDLE;
                     if (m_last) m_active <= 1'b0;
                     m_cur <= m_cur + PA_W'(LINE_BYTES);
                     m_way <= m_way + 1'b1;
                     if (m_way == WAY_W'(WAYS - 1)) m_set <= m_set + 1'b1;
                   end
                 end
        S_RF_AR: if (m_arready) begin beat <= '0; st <= S_RF_R; end
        S_RF_R:  if (m_rvalid) begin
                   linebuf[DW*beat +: DW] <= m_rdata;
                   if (m_rresp != AXI_RESP_OKAY) r_err <= 1'b1;
                   beat <= beat + 1'b1;
                   if (beat == BEAT_W'(BEATS - 1)) st <= S_FILL;
                 end
        S_FILL:  begin
                   resp_q <= (r_op == L2_WR) ? merged : linebuf;
                   st <= S_RESP;
                 end
        S_UNC_AR: if (m_arready) st <= S_UNC_R;
        S_UNC_R:  if (m_rvalid) begin
                    resp_q <= LINE_BITS'(m_rdata);
                    r_err  <= (m_rresp != AXI_RESP_OKAY);
                    st     <= S_RESP;
                  end
        S_UNC_AW: if (m_awready) st <= S_UNC_W;
        S_UNC_W:  if (m_wready)  st <= S_UNC_B;
        S_UNC_B:  if (m_bvalid) begin
                    r_err <= (m_bresp != AXI_RESP_OKAY);
                    st    <= S_RESP;
                  end
        S_M_LOOK: if (ms_hit && m_clean && t_dirty[ms_way]) begin
                    linebuf <= dq[ms_way];
                    wb_addr <= {tq[ms_way][TAG_W-1:0], m_idx, {OFF_W{1'b0}}};
                    v_way   <= ms_way;
                    r_wb_then_fill <= 1'b0;
                    st <= S_WB_AW;
                  end else begin
                    st <= S_IDLE;
                    if (m_last) m_active <= 1'b0;
                    m_cur <= m_cur + PA_W'(LINE_BYTES);
                    m_way <= m_way + 1'b1;
                    if (m_way == WAY_W'(WAYS - 1)) m_set <= m_set + 1'b1;
                  end
        S_RESP:   begin st <= S_IDLE; r_wb_then_fill <= 1'b0; end
        default:  st <= S_IDLE;
      endcase
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{m_bid, m_rid, m_rlast};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
`default_nettype wire
