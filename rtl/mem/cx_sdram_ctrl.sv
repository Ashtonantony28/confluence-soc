// cx_sdram_ctrl.sv: AXI4 slave -> 32-bit SDR SDRAM controller for CX-1 (ADR 0007,
// docs/computer/MEMORY.md). Default geometry and timings: two ISSI IS42S16320D (8M x 16 x 4
// banks, -7 speed grade) side by side = 32-bit, 128 MiB, at the 25 MHz system clock with CAS
// latency 2. Timing values are the -7 column of the datasheet AC table (IS42/45S16320D Rev. B,
// 05/12/2015, p.19-20); nothing here is measured.
//
// - Closed-row: every access is ACTIVE, column commands back to back, PRECHARGE. At 25 MHz
//   tRCD and tRP are one clock each, so an open-row policy would save at most 2 of the ~13
//   clocks of a line refill and the L2 already absorbs the locality; closed-row keeps refresh
//   scheduling, bank bookkeeping and the timing proof trivial (ADR 0007).
// - Burst length 1 in the mode register; an AXI burst becomes one column command per 32-bit
//   word on consecutive clocks (tCCD = 1), so any AXI length and narrow size works without
//   burst-terminate. AXI INCR bursts never cross 4 KiB = one SDRAM row (row/bank/column map:
//   offset[26:14] row, [13:12] bank, [11:2] column), so one ACTIVE serves a whole burst.
//   Long bursts are served in chunks of up to CHUNK beats (one ACTIVE..PRECHARGE each).
// - Writes: a chunk's W beats are collected first, then written without gaps. Reads: a chunk
//   starts only when the R FIFO is empty, so read data never waits inside the device.
// - Refresh: one AUTO REFRESH every tREFI = 64 ms / 8192, issued between chunks.
// - Power-up: >= T_INIT_PS of NOP with CKE high and DQM high, PRECHARGE ALL, INIT_REFRESHES
//   AUTO REFRESH, LOAD MODE REGISTER (datasheet p.22).
// - INCR and FIXED bursts; WRAP is served as INCR (nothing in CX-1 issues WRAP). Responses OKAY.
// The pads: DQ is split into dq_o / dq_oe / dq_i; sdram_clk is the system clock (the pad ring
// drives it through a delay-matched output so CL2 data is captured with margin).
`default_nettype none
module cx_sdram_ctrl #(
  parameter int AW       = 32,
  parameter int DW       = 64,           // AXI data width (2 SDRAM words)
  parameter int IDW      = 6,
  parameter int ROW_W    = 13,
  parameter int COL_W    = 10,
  parameter int BANK_W   = 2,
  parameter int CHUNK    = 8,            // max AXI beats per ACTIVE (also W/R FIFO depth)
  // timing (ps) and clock: IS42S16320D -7, Rev. B AC table
  parameter longint CLK_PS   = 40_000,       // 25 MHz
  parameter int CAS_LAT  = 2,
  parameter longint T_RCD_PS = 15_000,
  parameter longint T_RP_PS  = 15_000,
  parameter longint T_RC_PS  = 60_000,       // also the AUTO REFRESH period
  parameter longint T_RAS_PS = 37_000,
  parameter longint T_RRD_PS = 14_000,       // one bank open at a time: met by construction
  parameter longint T_DPL_PS = 14_000,       // write recovery (tWR)
  parameter longint T_MRD_PS = 14_000,
  parameter longint T_DPL_MIN_CK = 2,        // "operating frequency" table: tDPL, tMRD >= 2 clocks
  parameter longint T_MRD_MIN_CK = 2,
  parameter longint T_REF_PS = 64'd64_000_000_000,   // 64 ms for all rows
  parameter longint REF_ROWS = 8192,
  parameter longint T_INIT_PS = 64'd100_000_000,     // 100 us power-up wait
  parameter int INIT_REFRESHES = 2
) (
  input  logic              clk,
  input  logic              rst_n,
  // AXI4 slave
  input  logic [IDW-1:0]    s_awid,
  input  logic [AW-1:0]     s_awaddr,
  input  logic [7:0]        s_awlen,
  input  logic [2:0]        s_awsize,
  input  logic [1:0]        s_awburst,
  input  logic              s_awvalid,
  output logic              s_awready,
  input  logic [DW-1:0]     s_wdata,
  input  logic [DW/8-1:0]   s_wstrb,
  input  logic              s_wlast,
  input  logic              s_wvalid,
  output logic              s_wready,
  output logic [IDW-1:0]    s_bid,
  output logic [1:0]        s_bresp,
  output logic              s_bvalid,
  input  logic              s_bready,
  input  logic [IDW-1:0]    s_arid,
  input  logic [AW-1:0]     s_araddr,
  input  logic [7:0]        s_arlen,
  input  logic [2:0]        s_arsize,
  input  logic [1:0]        s_arburst,
  input  logic              s_arvalid,
  output logic              s_arready,
  output logic [IDW-1:0]    s_rid,
  output logic [DW-1:0]     s_rdata,
  output logic [1:0]        s_rresp,
  output logic              s_rlast,
  output logic              s_rvalid,
  input  logic              s_rready,
  // SDRAM pins
  output logic              sdram_clk,
  output logic              sdram_cke,
  output logic              sdram_cs_n,
  output logic              sdram_ras_n,
  output logic              sdram_cas_n,
  output logic              sdram_we_n,
  output logic [BANK_W-1:0] sdram_ba,
  output logic [ROW_W-1:0]  sdram_a,
  output logic [3:0]        sdram_dqm,
  output logic [31:0]       sdram_dq_o,
  output logic              sdram_dq_oe,
  input  logic [31:0]       sdram_dq_i,
  // status
  output logic              init_done
);
  localparam int SDW = 32;
  localparam int SNB = SDW / 8;
  localparam int NB  = DW / 8;

  function automatic int ck(input longint ps, input longint min_ck);
    longint c;
    c = (ps + CLK_PS - 1) / CLK_PS;
    return int'((c < min_ck) ? min_ck : c);
  endfunction
  localparam int TRCD  = ck(T_RCD_PS, 1);
  localparam int TRP   = ck(T_RP_PS, 1);
  localparam int TRC   = ck(T_RC_PS, 1);
  localparam int TRAS  = ck(T_RAS_PS, 1);
  localparam int TDPL  = ck(T_DPL_PS, T_DPL_MIN_CK);
  localparam int TMRD  = ck(T_MRD_PS, T_MRD_MIN_CK);
  localparam int TREFI = int'(T_REF_PS / REF_ROWS / CLK_PS);   // rounded down: never late
  localparam int TINIT = ck(T_INIT_PS, 1);
  localparam int TW    = $clog2(TINIT + 1) + 1;
  // mode register: burst length 1, sequential, CAS latency, standard operation
  localparam logic [ROW_W-1:0] MODE_REG = ROW_W'(CAS_LAT << 4);
  localparam int AP_BIT = 10;                          // A10: all banks (PRECHARGE)

  initial begin
    if (DW != 64) $fatal(1, "cx_sdram_ctrl: DW must be 64 (two SDRAM words per beat)");
    if (CAS_LAT != 2 && CAS_LAT != 3) $fatal(1, "cx_sdram_ctrl: CAS latency 2 or 3");
    // one bank is open at a time, so ACTIVEs are >= tRC apart, which covers tRRD
    if (ck(T_RRD_PS, 1) > ck(T_RC_PS, 1)) $fatal(1, "cx_sdram_ctrl: tRRD > tRC not supported");
  end

  // command encodings {cs_n, ras_n, cas_n, we_n}
  typedef enum logic [3:0] {
    CMD_NOP = 4'b0111, CMD_ACT = 4'b0011, CMD_RD = 4'b0101, CMD_WR = 4'b0100,
    CMD_PRE = 4'b0010, CMD_REF = 4'b0001, CMD_MRS = 4'b0000
  } cmd_e;

  typedef enum logic [3:0] {
    S_INIT_WAIT, S_INIT_PRE, S_INIT_REF, S_INIT_MRS, S_IDLE, S_GATHER, S_ACT, S_CMD, S_PRE,
    S_REF, S_RDRAIN, S_BRESP
  } state_e;
  state_e st;

  // ---- timers ----
  logic [TW-1:0] tmr;            // until the next command of any kind may issue
  logic [7:0]    rc_tmr, ras_tmr;
  logic [15:0]   ref_cnt;
  logic [3:0]    ref_pend;
  logic [3:0]    init_refs;

  // ---- burst being served ----
  logic           b_wr, b_fixed;
  logic [IDW-1:0] b_id;
  logic [AW-1:0]  b_addr;        // address of the next beat to command
  logic [8:0]     b_rem;         // beats not yet commanded
  logic [2:0]     b_size;
  logic [4:0]     c_beats;       // beats in the current chunk (left to command)
  logic           c_half;        // next word within a full beat
  logic           rd_turn;       // alternate read / write bursts
  logic [BANK_W-1:0] act_bank;   // bank opened by the last ACTIVE (b_addr has moved on by PRE)

  // ---- W FIFO (one chunk) and R FIFO ----
  localparam int FW_W = DW + NB;
  logic          wf_push, wf_pop, wf_empty, wf_full;
  logic [FW_W-1:0] wf_head;
  logic [DW-1:0] wf_data;
  logic [NB-1:0] wf_strb;
  logic [4:0]    gathered;
  cf_fifo #(.W(FW_W), .DEPTH(CHUNK)) u_wf (
    .clk(clk), .rst_n(rst_n), .push(wf_push), .din({s_wdata, s_wstrb}), .pop(wf_pop),
    .head(wf_head), .empty(wf_empty), .full(wf_full));
  assign {wf_data, wf_strb} = wf_head;

  // R FIFO entry {id, last, data}: a new burst may start while the previous one drains
  logic          rf_push, rf_pop, rf_empty, rf_full;
  logic [IDW+DW:0] rf_din, rf_head;
  cf_fifo #(.W(IDW + DW + 1), .DEPTH(CHUNK)) u_rf (
    .clk(clk), .rst_n(rst_n), .push(rf_push), .din(rf_din), .pop(rf_pop),
    .head(rf_head), .empty(rf_empty), .full(rf_full));

  // ---- read capture pipeline: a tag per READ, captured CAS_LAT+1 clocks later ----
  typedef struct packed { logic v; logic hi; logic beat_end; logic last; } rtag_t;
  rtag_t         rd_sr [CAS_LAT + 1];
  logic [DW-1:0] rbeat;
  logic          rd_inflight;
  always_comb begin
    rd_inflight = 1'b0;
    for (int i = 0; i <= CAS_LAT; i++) rd_inflight |= rd_sr[i].v;
  end

  // ---- address decode of the next beat ----
  logic [COL_W-1:0]  col;
  logic [BANK_W-1:0] bank;
  logic [ROW_W-1:0]  row;
  logic              full_beat, word_hi, beat_end;
  assign row       = b_addr[2 + COL_W + BANK_W +: ROW_W];
  assign bank      = b_addr[2 + COL_W +: BANK_W];
  assign full_beat = (b_size == 3'($clog2(NB)));
  assign word_hi   = full_beat ? c_half : b_addr[2];
  assign col       = {b_addr[2 + 1 +: COL_W - 1], word_hi};
  assign beat_end  = !full_beat || c_half;

  logic [AW-1:0] next_addr;
  assign next_addr = b_fixed ? b_addr : ((b_addr & ~((AW'(1) << b_size) - AW'(1))) + (AW'(1) << b_size));

  // ---- command register ----
  cmd_e              cmd;
  logic [BANK_W-1:0] cmd_ba;
  logic [ROW_W-1:0]  cmd_a;
  logic [3:0]        cmd_dqm;
  logic [31:0]       cmd_dq;
  logic              cmd_oe;
  assign sdram_clk = clk;
  assign sdram_cke = 1'b1;                             // high from power-up (datasheet p.22)
  assign {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_we_n} = cmd;
  assign sdram_ba = cmd_ba; assign sdram_a = cmd_a; assign sdram_dqm = cmd_dqm;
  assign sdram_dq_o = cmd_dq; assign sdram_dq_oe = cmd_oe;

  // ---- AXI handshakes ----
  logic idle_free, take_ar, take_aw;
  assign idle_free = (st == S_IDLE) && (ref_pend == '0) && (b_rem == '0);
  assign take_ar   = idle_free && s_arvalid && (rd_turn || !s_awvalid);
  assign take_aw   = idle_free && s_awvalid && !take_ar;
  assign s_arready = take_ar;
  assign s_awready = take_aw;
  assign s_wready  = (st == S_GATHER) && !wf_full && (gathered < c_beats);
  assign wf_push   = s_wvalid && s_wready;
  assign s_rvalid  = !rf_empty;
  assign s_rdata   = rf_head[DW-1:0];
  assign s_rlast   = rf_head[DW];
  assign s_rresp   = 2'b00;
  assign s_rid     = rf_head[IDW+DW:DW+1];
  assign rf_pop    = s_rvalid && s_rready;
  assign s_bvalid  = (st == S_BRESP);
  assign s_bid     = b_id;
  assign s_bresp   = 2'b00;
  assign rf_push   = rd_sr[CAS_LAT].v && rd_sr[CAS_LAT].beat_end;
  always_comb begin
    rf_din = {b_id, rd_sr[CAS_LAT].last, rbeat};
    if (rd_sr[CAS_LAT].hi) rf_din[DW-1:SDW] = sdram_dq_i;
    else                   rf_din[SDW-1:0]  = sdram_dq_i;
  end

  // chunk size for the burst remainder
  logic [4:0] chunk_n;
  assign chunk_n = (b_rem > 9'(CHUNK)) ? 5'(CHUNK) : 5'(b_rem);

`ifdef MUTANT_CX_SDRAM_TRCD
  localparam int TRCD_USED = 0;                        // mutant: column command right after ACTIVE
`else
  localparam int TRCD_USED = TRCD;
`endif

  // in S_CMD: is this the last column command of the chunk?
  logic last_cmd;
  assign last_cmd = beat_end && (c_beats == 5'd1);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= S_INIT_WAIT; tmr <= TW'(TINIT); rc_tmr <= '0; ras_tmr <= '0;
      ref_cnt <= 16'(TREFI); ref_pend <= '0; init_refs <= '0; init_done <= 1'b0;
      b_wr <= 1'b0; b_fixed <= 1'b0; b_id <= '0; b_addr <= '0; b_rem <= '0; b_size <= '0;
      c_beats <= '0; c_half <= 1'b0; rd_turn <= 1'b1; gathered <= '0; rbeat <= '0; act_bank <= '0;
      cmd <= CMD_NOP; cmd_ba <= '0; cmd_a <= '0; cmd_dqm <= '1; cmd_dq <= '0; cmd_oe <= 1'b0;
      for (int i = 0; i <= CAS_LAT; i++) rd_sr[i] <= '0;
    end else begin
      // defaults: NOP, bus released
      cmd <= CMD_NOP; cmd_oe <= 1'b0;
      if (tmr != '0) tmr <= tmr - 1'b1;
      if (rc_tmr != '0) rc_tmr <= rc_tmr - 1'b1;
      if (ras_tmr != '0) ras_tmr <= ras_tmr - 1'b1;
      // refresh interval counter (starts with the mode register programmed)
      if (init_done) begin
`ifndef MUTANT_CX_SDRAM_NOREF
        if (ref_cnt == 16'd1) begin
          ref_cnt <= 16'(TREFI);
          ref_pend <= ref_pend + 1'b1;
        end else ref_cnt <= ref_cnt - 1'b1;
`endif
      end
      // read capture
      rd_sr[0] <= '0;
      for (int i = 1; i <= CAS_LAT; i++) rd_sr[i] <= rd_sr[i-1];
      if (rd_sr[CAS_LAT].v) begin
        if (rd_sr[CAS_LAT].hi) rbeat[DW-1:SDW] <= sdram_dq_i;
        else                   rbeat[SDW-1:0]  <= sdram_dq_i;
      end

      unique case (st)
        // ---------------- power-up ----------------
        S_INIT_WAIT: if (tmr == '0) st <= S_INIT_PRE;
        S_INIT_PRE:  begin
                       cmd <= CMD_PRE; cmd_a <= ROW_W'(1 << AP_BIT);   // all banks
                       tmr <= TW'(TRP - 1); st <= S_INIT_REF;
                     end
        S_INIT_REF:  if (tmr == '0 && rc_tmr == '0) begin
                       cmd <= CMD_REF; tmr <= TW'(TRC - 1); rc_tmr <= 8'(TRC - 1);
                       init_refs <= init_refs + 1'b1;
                       if (init_refs == 4'(INIT_REFRESHES - 1)) st <= S_INIT_MRS;
                     end
        S_INIT_MRS:  if (tmr == '0) begin
                       cmd <= CMD_MRS; cmd_a <= MODE_REG; cmd_ba <= '0; cmd_dqm <= '0;
                       tmr <= TW'(TMRD - 1); init_done <= 1'b1; st <= S_IDLE;
                     end
        // ---------------- service ----------------
        S_IDLE: begin
                  if (ref_pend != '0) st <= S_REF;
                  else if (b_rem != '0) begin                 // next chunk of the burst
                    c_beats <= chunk_n; c_half <= 1'b0; gathered <= '0;
                    st <= b_wr ? S_GATHER : (rf_empty && !rd_inflight ? S_ACT : S_IDLE);
                  end else if (take_ar) begin
                    b_wr <= 1'b0; b_id <= s_arid; b_addr <= s_araddr; b_size <= s_arsize;
                    b_rem <= 9'(s_arlen) + 9'd1; b_fixed <= (s_arburst == 2'b00);
                    rd_turn <= 1'b0;
                  end else if (take_aw) begin
                    b_wr <= 1'b1; b_id <= s_awid; b_addr <= s_awaddr; b_size <= s_awsize;
                    b_rem <= 9'(s_awlen) + 9'd1; b_fixed <= (s_awburst == 2'b00);
                    rd_turn <= 1'b1;
                  end
                end
        S_GATHER: begin
                    if (wf_push) gathered <= gathered + 1'b1;
                    if (gathered + 5'(wf_push) == c_beats) st <= S_ACT;
                  end
        S_ACT:  if (tmr == '0 && rc_tmr == '0) begin
                  cmd <= CMD_ACT; cmd_ba <= bank; cmd_a <= row; act_bank <= bank;
                  tmr <= TW'((TRCD_USED > 0) ? TRCD_USED - 1 : 0);
                  rc_tmr <= 8'(TRC - 1); ras_tmr <= 8'(TRAS - 1);
                  st <= S_CMD;
                end
        S_CMD:  if (tmr == '0) begin
                  cmd_ba <= bank; cmd_a <= ROW_W'(col);       // A10 = 0: no auto-precharge
                  if (b_wr) begin
                    cmd <= CMD_WR; cmd_oe <= 1'b1;
                    cmd_dq  <= word_hi ? wf_data[DW-1:SDW] : wf_data[SDW-1:0];
                    cmd_dqm <= ~(word_hi ? wf_strb[NB-1:SNB] : wf_strb[SNB-1:0]);
                  end else begin
                    cmd <= CMD_RD; cmd_dqm <= '0;
                    rd_sr[0] <= '{v: 1'b1, hi: word_hi, beat_end: beat_end,
                                  last: beat_end && (b_rem == 9'd1)};
                  end
                  if (full_beat && !c_half) c_half <= 1'b1;
                  else begin
                    c_half <= 1'b0; c_beats <= c_beats - 1'b1; b_rem <= b_rem - 1'b1;
                    b_addr <= next_addr;
                  end
                  if (last_cmd) begin
`ifdef MUTANT_CX_SDRAM_TDPL
                    tmr <= '0;                         // mutant: no write recovery before PRECHARGE
`else
                    tmr <= b_wr ? TW'(TDPL - 1) : '0;
`endif
                    st  <= S_PRE;
                  end
                end
        S_PRE:  if (tmr == '0 && ras_tmr == '0) begin
                  cmd <= CMD_PRE; cmd_ba <= act_bank; cmd_a <= '0;
                  tmr <= TW'(TRP - 1);
                  st  <= (b_wr && b_rem == '0) ? S_BRESP : (b_wr ? S_IDLE : S_RDRAIN);
                end
        S_RDRAIN: if (!rd_inflight) st <= S_IDLE;     // chunk captured (R FIFO may still drain)
        S_BRESP:  if (s_bready) st <= S_IDLE;
        S_REF:  if (tmr == '0 && rc_tmr == '0) begin
                  cmd <= CMD_REF; tmr <= TW'(TRC - 1); rc_tmr <= 8'(TRC - 1);
                  ref_pend <= ref_pend - 1'b1;
                  st <= S_IDLE;
                end
        default: st <= S_IDLE;
      endcase
    end
  end
  assign wf_pop = (st == S_CMD) && (tmr == '0) && b_wr && beat_end;

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{s_wlast, rf_full, wf_empty, b_addr[1:0], b_addr[AW-1:2+COL_W+BANK_W+ROW_W]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
`default_nettype wire
