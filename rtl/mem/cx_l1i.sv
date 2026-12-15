// cx_l1i.sv: CX-1 L1 instruction cache (ADR 0007). Blocking, set-associative, read-only.
//
// Lookup interface (driven by cx_l1_port): while c_valid is high the request c_addr is held
// stable. Cycle 1 reads the tag and data arrays (synchronous SRAMs, cx_sram_1rw); cycle 2
// compares and, on a hit, raises c_done with the word at c_addr (and the next word of the same
// line on c_rdata_nxt when c_nxt_ok, for a two-wide fetch). A miss refills the line from the L2
// port (L2_RD_LINE) and answers from the refill data. Addresses outside the cacheable windows
// (cx_mem_pkg::is_cacheable) bypass the arrays with one uncached L2_RD. Bus errors answer
// c_done with c_err and install nothing. `flush` (fence.i) clears every valid bit in one cycle
// (valid bits are flops, so this never touches the SRAMs).
`default_nettype none
module cx_l1i
  import cx_mem_pkg::*;
#(
  parameter int SIZE_BYTES = 8192,
  parameter int WAYS       = 2,
  parameter int LINE_BYTES = 32,
  parameter int BEAT_BYTES = 8          // L2 port uncached beat width (AXI data width)
) (
  input  logic                    clk,
  input  logic                    rst_n,
  // lookup side
  input  logic                    c_valid,
  input  logic [PA_W-1:0]         c_addr,
  output logic                    c_done,
  output logic [31:0]             c_rdata,
  output logic [31:0]             c_rdata_nxt,
  output logic                    c_nxt_ok,
  output logic                    c_err,
  input  logic                    flush,
  // L2 port
  output logic                    m_req_valid,
  input  logic                    m_req_ready,
  output l2_op_e                  m_req_op,
  output logic [PA_W-1:0]         m_req_addr,
  output logic [2:0]              m_req_size,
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
  localparam int IWORDS    = LINE_BYTES / 4;
  localparam int BOFF_W    = $clog2(BEAT_BYTES);
  localparam logic [2:0] SIZE_WORD = 3'd2;

  initial begin
    if (SETS * WAYS * LINE_BYTES != SIZE_BYTES || (SETS & (SETS - 1)) != 0)
      $fatal(1, "cx_l1i: SIZE_BYTES / (WAYS*LINE_BYTES) must be a power of 2");
    if (LINE_BYTES < BEAT_BYTES) $fatal(1, "cx_l1i: LINE_BYTES must be >= BEAT_BYTES");
  end

  typedef enum logic [2:0] { S_IDLE, S_LOOK, S_MREQ, S_MRESP } state_e;
  state_e st;

  logic [PA_W-1:0]  s2_addr;
  logic             s2_unc;
  logic [WAYS-1:0]  valid_q [SETS];
  logic [WAY_W-1:0] repl_q  [SETS];
  logic             fill_kill;               // flush during a refill: do not install

  /* verilator lint_off UNUSEDSIGNAL */   // helpers slice address fields
  function automatic logic [IDX_W-1:0] idx_of(input logic [PA_W-1:0] a);
    return a[OFF_W +: IDX_W];
  endfunction
  function automatic logic [TAG_W-1:0] tag_of(input logic [PA_W-1:0] a);
    return a[PA_W-1 -: TAG_W];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- arrays ----
  logic                 arr_rd;
  logic [IDX_W-1:0]     arr_idx;
  logic [WAYS-1:0]      way_we;
  logic [TAG_W-1:0]     tag_q  [WAYS];
  logic [LINE_BITS-1:0] data_q [WAYS];

  for (genvar w = 0; w < WAYS; w++) begin : g_way
    cx_sram_1rw #(.DEPTH(SETS), .WIDTH(TAG_W), .MASK_W(1)) u_tag (
      .clk(clk), .en(arr_rd || way_we[w]), .we(way_we[w]), .addr(arr_idx), .wmask(1'b1),
      .wdata(tag_of(s2_addr)), .rdata(tag_q[w]));
    cx_sram_1rw #(.DEPTH(SETS), .WIDTH(LINE_BITS), .MASK_W(1)) u_data (
      .clk(clk), .en(arr_rd || way_we[w]), .we(way_we[w]), .addr(arr_idx), .wmask(1'b1),
      .wdata(m_resp_data), .rdata(data_q[w]));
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
    for (int w = WAYS - 1; w >= 0; w--)           // an invalid way first
      if (!valid_q[s2_idx][w]) victim = WAY_W'(w);
  end

  logic same_req;
  assign same_req = c_valid && (c_addr == s2_addr);

  // ---- word selection ----
  logic [LINE_BITS-1:0] sel_line;
  logic [$clog2(IWORDS)-1:0] wsel;
  assign wsel = s2_addr[OFF_W-1:2];
  always_comb begin
    sel_line = data_q[hit_idx];
    if (st == S_MRESP) sel_line = m_resp_data;
  end
  logic [31:0] unc_word;
  assign unc_word = 32'(m_resp_data[BEAT_BYTES*8-1:0] >> {s2_addr[BOFF_W-1:0], 3'b000});

  always_comb begin
    c_rdata     = sel_line[32*wsel +: 32];
    c_nxt_ok    = !s2_unc && (wsel != '1);
    c_rdata_nxt = c_nxt_ok ? sel_line[32*(int'(wsel) + 1) +: 32] : '0;
    if (s2_unc) c_rdata = unc_word;
  end

  // ---- control ----
  logic misaligned;
  assign misaligned = (c_addr[1:0] != 2'b00);

  always_comb begin
    arr_rd = 1'b0; arr_idx = idx_of(c_addr); way_we = '0;
    c_done = 1'b0; c_err = 1'b0;
    m_req_valid = (st == S_MREQ);
    m_req_op    = s2_unc ? L2_RD : L2_RD_LINE;
    m_req_addr  = s2_unc ? s2_addr : {s2_addr[PA_W-1:OFF_W], {OFF_W{1'b0}}};
    m_req_size  = SIZE_WORD;
    stat_hit = 1'b0; stat_miss = 1'b0;
    unique case (st)
      S_IDLE:  begin
                 if (c_valid && misaligned) begin c_done = 1'b1; c_err = 1'b1; end
                 else if (c_valid && is_cacheable(c_addr)) arr_rd = 1'b1;
               end
      S_LOOK:  if (same_req && hit) begin c_done = 1'b1; stat_hit = 1'b1; end
               else if (same_req) stat_miss = 1'b1;
      S_MRESP: if (m_resp_valid) begin
                 c_done = same_req;
                 c_err  = m_resp_err;
                 if (!s2_unc && !m_resp_err && !fill_kill) begin
                   arr_idx = s2_idx;
                   way_we[victim] = 1'b1;
                 end
               end
      default: ;
    endcase
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= S_IDLE; s2_addr <= '0; s2_unc <= 1'b0; fill_kill <= 1'b0;
      for (int s = 0; s < SETS; s++) begin valid_q[s] <= '0; repl_q[s] <= '0; end
    end else begin
      unique case (st)
        S_IDLE:  if (c_valid && !misaligned) begin
                   s2_addr <= c_addr;
                   s2_unc  <= !is_cacheable(c_addr);
                   st      <= is_cacheable(c_addr) ? S_LOOK : S_MREQ;
                   fill_kill <= 1'b0;
                 end
        S_LOOK:  if (!same_req || hit) begin
                   st <= S_IDLE;
                   if (same_req && WAYS == 2) repl_q[s2_idx] <= WAY_W'(~hit_idx);   // LRU
                 end else st <= S_MREQ;
        S_MREQ:  if (m_req_ready) st <= S_MRESP;
        S_MRESP: if (m_resp_valid) begin
                   st <= S_IDLE;
                   if (!s2_unc && !m_resp_err && !fill_kill) begin
                     valid_q[s2_idx][victim] <= 1'b1;
                     repl_q[s2_idx] <= (WAYS == 2) ? WAY_W'(~victim) : WAY_W'(victim + 1'b1);
                   end
                 end
        default: st <= S_IDLE;
      endcase
      if (flush) begin
        for (int s = 0; s < SETS; s++) valid_q[s] <= '0;
        if (st == S_MREQ || st == S_MRESP) fill_kill <= 1'b1;
      end
    end
  end
endmodule
`default_nettype wire
