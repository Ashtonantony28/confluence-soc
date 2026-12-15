// cx_l1d.sv: CX-1 L1 data cache (ADR 0007). Blocking, set-associative, write-through,
// no-write-allocate, with a posted write buffer.
//
// Lookup interface (driven by cx_l1_port): c_valid/c_we/c_addr/c_size/c_wdata are held stable
// while c_valid is high. The arrays are read speculatively in the first cycle of any cacheable
// request; nothing with an effect outside the arrays happens until c_commit (the adapter has
// confirmed the request is real, i.e. the instruction word it came from is final):
//   load hit    -> c_done the cycle after the array read (once committed)
//   store       -> c_done when the write buffer has room; a hit also updates the line
//   load miss   -> drain the write buffer, refill the line (L2_RD_LINE), answer from the refill
//   uncached    -> drain the write buffer, one L2_RD / L2_WR, wait for its response (exactly one
//                  bus access per committed request: device reads may have side effects)
// The write buffer drains into the L2 in order, one write outstanding. Its bus errors cannot be
// reported against the store (it has retired) and pulse wb_err instead.
// inv_valid/inv_addr (from the L2, for the other hart's writes and maintenance) clears the
// line's valid bit in the same cycle: valid bits and the low INV_TAG_BITS of every tag are
// flops, so this never waits for the SRAMs (a partial-tag match may also drop a line that
// shares those bits: always safe, it only costs a miss).
`default_nettype none
module cx_l1d
  import cx_mem_pkg::*;
#(
  parameter int SIZE_BYTES = 8192,
  parameter int WAYS       = 2,
  parameter int LINE_BYTES = 32,
  parameter int WB_DEPTH   = 4,
  parameter int INV_TAG_BITS = 4,       // tag bits kept in flops to filter invalidates
  parameter int XLEN       = 64          // core data width = L2 port beat width
) (
  input  logic                    clk,
  input  logic                    rst_n,
  // lookup side
  input  logic                    c_valid,
  input  logic                    c_commit,
  input  logic                    c_we,
  input  logic [PA_W-1:0]         c_addr,
  input  logic [1:0]              c_size,
  input  logic [XLEN-1:0]         c_wdata,
  output logic                    c_done,
  output logic [XLEN-1:0]         c_rdata,
  output logic                    c_err,
  output logic                    wb_empty,     // nothing buffered or in flight (fence.i)
  output logic                    wb_err,       // a posted write got an error response
  // coherence
  input  logic                    inv_valid,
  input  logic [PA_W-1:0]         inv_addr,
  input  logic                    inv_all,      // drop every line (whole-cache L2 invalidation)
  // L2 port
  output logic                    m_req_valid,
  input  logic                    m_req_ready,
  output l2_op_e                  m_req_op,
  output logic [PA_W-1:0]         m_req_addr,
  output logic [2:0]              m_req_size,
  output logic [XLEN-1:0]         m_req_wdata,
  output logic [XLEN/8-1:0]       m_req_wstrb,
  input  logic                    m_resp_valid,
  input  logic [LINE_BYTES*8-1:0] m_resp_data,
  input  logic                    m_resp_err,
  // statistics
  output logic                    stat_hit,
  output logic                    stat_miss
);
  localparam int LINE_BITS = LINE_BYTES * 8;
  localparam int SETS      = SIZE_BYTES / (WAYS * LINE_BYTES);
  localparam int OFF_W     = $clog2(LINE_BYTES);
  localparam int IDX_W     = (SETS > 1) ? $clog2(SETS) : 1;
  localparam int TAG_W     = PA_W - OFF_W - IDX_W;
  localparam int WAY_W     = (WAYS > 1) ? $clog2(WAYS) : 1;
  localparam int NB        = XLEN / 8;
  localparam int LANE_W    = $clog2(NB);
  localparam int WPL       = LINE_BYTES / NB;               // words per line
  localparam int WSEL_W    = (WPL > 1) ? $clog2(WPL) : 1;
  localparam int WBE_W     = PA_W + XLEN + NB;              // write-buffer entry
  localparam logic [2:0] SIZE_FULL = 3'($clog2(NB));

  initial begin
    if (SETS * WAYS * LINE_BYTES != SIZE_BYTES || (SETS & (SETS - 1)) != 0)
      $fatal(1, "cx_l1d: SIZE_BYTES / (WAYS*LINE_BYTES) must be a power of 2");
    if (LINE_BYTES < NB) $fatal(1, "cx_l1d: LINE_BYTES must be >= XLEN/8");
    if (INV_TAG_BITS < 1 || INV_TAG_BITS > TAG_W) $fatal(1, "cx_l1d: 1 <= INV_TAG_BITS <= tag width");
  end

  typedef enum logic [2:0] { S_IDLE, S_LOOK, S_WAIT_WB, S_MREQ, S_MRESP } state_e;
  state_e st;

  logic [PA_W-1:0]  s2_addr;
  logic             s2_unc;
  logic [WAYS-1:0]  valid_q [SETS];
  logic [WAY_W-1:0] repl_q  [SETS];
  logic [INV_TAG_BITS-1:0] ptag_q [SETS][WAYS];   // low tag bits for invalidate filtering

  /* verilator lint_off UNUSEDSIGNAL */   // helpers slice address fields
  function automatic logic [IDX_W-1:0] idx_of(input logic [PA_W-1:0] a);
    return a[OFF_W +: IDX_W];
  endfunction
  function automatic logic [TAG_W-1:0] tag_of(input logic [PA_W-1:0] a);
    return a[PA_W-1 -: TAG_W];
  endfunction
  function automatic logic [INV_TAG_BITS-1:0] ptag_of(input logic [PA_W-1:0] a);
    return a[OFF_W + IDX_W +: INV_TAG_BITS];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- request decode (lane-aligned write data and strobes, AXI style) ----
  logic [LANE_W-1:0] lane;
  logic [NB-1:0]     strb;
  logic [XLEN-1:0]   wdata_lane;
  logic              misaligned, cacheable;
  assign lane       = c_addr[LANE_W-1:0];
  assign strb       = NB'(((1 << (1 << c_size)) - 1) << lane);
  assign wdata_lane = c_wdata << {lane, 3'b000};
  assign misaligned = (c_addr & PA_W'((1 << c_size) - 1)) != '0;
  assign cacheable  = is_cacheable(c_addr);

  // ---- arrays ----
  logic                  arr_rd;
  logic [IDX_W-1:0]      arr_idx;
  logic [WAYS-1:0]       tag_we, data_we;
  logic [LINE_BYTES-1:0] data_mask;
  logic [LINE_BITS-1:0]  data_wdata;
  logic [TAG_W-1:0]      tag_q  [WAYS];
  logic [LINE_BITS-1:0]  data_q [WAYS];

  for (genvar w = 0; w < WAYS; w++) begin : g_way
    cx_sram_1rw #(.DEPTH(SETS), .WIDTH(TAG_W), .MASK_W(1)) u_tag (
      .clk(clk), .en(arr_rd || tag_we[w]), .we(tag_we[w]), .addr(arr_idx), .wmask(1'b1),
      .wdata(tag_of(s2_addr)), .rdata(tag_q[w]));
    cx_sram_1rw #(.DEPTH(SETS), .WIDTH(LINE_BITS), .MASK_W(LINE_BYTES)) u_data (
      .clk(clk), .en(arr_rd || data_we[w]), .we(data_we[w]), .addr(arr_idx), .wmask(data_mask),
      .wdata(data_wdata), .rdata(data_q[w]));
  end

  // ---- hit detection on the registered lookup ----
  logic [IDX_W-1:0] s2_idx;
  logic [WAYS-1:0]  hit_way;
  logic             hit;
  logic [WAY_W-1:0] hit_idx, victim;
  assign s2_idx = idx_of(s2_addr);
  always_comb begin
    hit_way = '0; hit_idx = '0;
    for (int w = 0; w < WAYS; w++)
      if (valid_q[s2_idx][w] && tag_q[w] == tag_of(s2_addr)) begin
        hit_way[w] = 1'b1; hit_idx = WAY_W'(w);
      end
    hit = |hit_way;
    victim = repl_q[s2_idx];
    for (int w = WAYS - 1; w >= 0; w--)
      if (!valid_q[s2_idx][w]) victim = WAY_W'(w);
  end

  logic same_req;
  assign same_req = c_valid && (c_addr == s2_addr);

  // ---- write buffer ----
  logic             wb_push, wb_pop, wb_full, wb_fempty, wb_busy;
  logic [WBE_W-1:0] wb_head;
  logic [PA_W-1:0]  wb_addr;
  logic [XLEN-1:0]  wb_data;
  logic [NB-1:0]    wb_strb;
  cf_fifo #(.W(WBE_W), .DEPTH(WB_DEPTH)) u_wb (
    .clk(clk), .rst_n(rst_n), .push(wb_push), .din({c_addr, wdata_lane, strb}),
    .pop(wb_pop), .head(wb_head), .empty(wb_fempty), .full(wb_full));
  assign {wb_addr, wb_data, wb_strb} = wb_head;
  assign wb_empty = wb_fempty && !wb_busy;

  // ---- read data selection ----
  logic [LINE_BITS-1:0] sel_line;
  logic [XLEN-1:0]      word, size_mask;
  logic [WSEL_W-1:0]    wsel;
  assign wsel      = (WPL > 1) ? s2_addr[OFF_W-1:LANE_W] : '0;
  assign size_mask = (c_size == 2'd3) ? '1 : XLEN'((XLEN'(1) << (8 << c_size)) - 1);
  always_comb begin
    sel_line = (st == S_MRESP) ? m_resp_data : data_q[hit_idx];
    word     = s2_unc ? m_resp_data[XLEN-1:0] : sel_line[XLEN*wsel +: XLEN];
    c_rdata  = (word >> {s2_addr[LANE_W-1:0], 3'b000}) & size_mask;
  end

  // ---- control ----
  logic fsm_req;
  always_comb begin
    arr_rd = 1'b0; arr_idx = idx_of(c_addr); tag_we = '0; data_we = '0;
    data_mask = '0; data_wdata = {WPL{wdata_lane}};
    c_done = 1'b0; c_err = 1'b0; wb_push = 1'b0;
    stat_hit = 1'b0; stat_miss = 1'b0;
    fsm_req = (st == S_MREQ);
    unique case (st)
      S_IDLE:  if (c_valid && c_commit && misaligned) begin c_done = 1'b1; c_err = 1'b1; end
               else if (c_valid && cacheable && !misaligned) arr_rd = 1'b1;
      S_LOOK:  if (same_req && c_commit) begin
                 if (!c_we && hit) begin c_done = 1'b1; stat_hit = 1'b1; end
                 else if (!c_we) stat_miss = 1'b1;
                 else if (!wb_full) begin
                   c_done = 1'b1; wb_push = 1'b1;
                   if (hit) begin
                     stat_hit = 1'b1;
                     arr_idx = s2_idx; data_we[hit_idx] = 1'b1;
                     data_mask = LINE_BYTES'(strb) << (NB * int'(wsel));
                   end else stat_miss = 1'b1;
                 end
               end
      S_MRESP: if (m_resp_valid && !wb_busy) begin
                 c_done = same_req;
                 c_err  = m_resp_err;
                 if (!s2_unc && !m_resp_err) begin       // line refill: install
                   arr_idx = s2_idx; tag_we[victim] = 1'b1; data_we[victim] = 1'b1;
                   data_mask = '1; data_wdata = m_resp_data;
                 end
               end
      default: ;
    endcase
  end

  // L2 port: the FSM (refill / uncached) only issues with the write buffer empty, so the two
  // users never overlap; the write buffer drains whenever the FSM is not on the port.
  always_comb begin
    m_req_valid = 1'b0; m_req_op = L2_WR; m_req_addr = wb_addr; m_req_size = SIZE_FULL;
    m_req_wdata = wb_data; m_req_wstrb = wb_strb; wb_pop = 1'b0;
    if (fsm_req) begin
      m_req_valid = 1'b1;
      m_req_op    = s2_unc ? (c_we ? L2_WR : L2_RD) : L2_RD_LINE;
      m_req_addr  = s2_unc ? s2_addr : {s2_addr[PA_W-1:OFF_W], {OFF_W{1'b0}}};
      m_req_size  = {1'b0, c_size};
      m_req_wdata = wdata_lane;
      m_req_wstrb = strb;
    end else if (!wb_fempty && !wb_busy && st != S_MRESP) begin
      m_req_valid = 1'b1;
    end
    if (wb_busy && m_resp_valid) wb_pop = 1'b1;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= S_IDLE; s2_addr <= '0; s2_unc <= 1'b0; wb_busy <= 1'b0; wb_err <= 1'b0;
      for (int s = 0; s < SETS; s++) begin
        valid_q[s] <= '0; repl_q[s] <= '0;
        for (int w = 0; w < WAYS; w++) ptag_q[s][w] <= '0;
      end
    end else begin
      wb_err <= 1'b0;
      if (!fsm_req && !wb_fempty && !wb_busy && st != S_MRESP && m_req_ready) wb_busy <= 1'b1;
      if (wb_busy && m_resp_valid) begin wb_busy <= 1'b0; wb_err <= m_resp_err; end
      unique case (st)
        S_IDLE:  if (c_valid && !misaligned) begin
                   if (cacheable) begin
                     s2_addr <= c_addr; s2_unc <= 1'b0; st <= S_LOOK;
                   end else if (c_commit) begin
                     s2_addr <= c_addr; s2_unc <= 1'b1; st <= S_WAIT_WB;
                   end
                 end
        S_LOOK:  if (!same_req) st <= S_IDLE;
                 else if (c_commit) begin
                   if (!c_we && hit) begin
                     st <= S_IDLE;
                     if (WAYS == 2) repl_q[s2_idx] <= WAY_W'(~hit_idx);
                   end else if (!c_we) st <= S_WAIT_WB;
                   else if (!wb_full) st <= S_IDLE;
                 end
        S_WAIT_WB: if (wb_empty) st <= S_MREQ;
        S_MREQ:  if (m_req_ready) st <= S_MRESP;
        S_MRESP: if (m_resp_valid && !wb_busy) begin
                   st <= S_IDLE;
                   if (!s2_unc && !m_resp_err) begin
                     valid_q[s2_idx][victim] <= 1'b1;
                     ptag_q[s2_idx][victim]  <= ptag_of(s2_addr);
                     repl_q[s2_idx] <= (WAYS == 2) ? WAY_W'(~victim) : WAY_W'(victim + 1'b1);
                   end
                 end
        default: st <= S_IDLE;
      endcase
      // Invalidate last, so it never loses against a fill in the same cycle. Tags live in SRAM;
      // a flop copy of their low INV_TAG_BITS selects the ways to clear (a superset of the exact
      // match: an extra invalidate only costs a miss, a missing one would break coherence).
      if (inv_valid)
        for (int w = 0; w < WAYS; w++)
          if (ptag_q[idx_of(inv_addr)][w] == ptag_of(inv_addr))
            valid_q[idx_of(inv_addr)][w] <= 1'b0;
      if (inv_all)
        for (int s = 0; s < SETS; s++) valid_q[s] <= '0;
    end
  end
endmodule
`default_nettype wire
