// prism_core.sv: one Prism SIMT core (CX-1 GPU, ADR 0009). Runs one block at a time as WARPS warps
// of LANES = THREADS / WARPS consecutive threads; one warp instruction is in flight at a time and
// warps are picked loose-round-robin (LRR) among those not done and not waiting at a barrier,
// exactly the issue order of the golden model's run_ref (so per-block issue traces match).
//
// Structure (from tiny-gpu-extended, the user's GPU: core.sv / scheduler.sv / warp_scheduler.sv /
// simt_stack.sv / lsu.sv / shared_memory.sv / fetcher.sv, credited in ADR 0009), re-built for Prism
// ISA v1: 32-bit instructions, 32 x 32-bit registers per thread, byte-addressed global memory through
// a write-through D$, 16-bit word-index PCs relative to prog_base, Q16.16 ops, S2R, TRAP, faults.
//
//   S_SEL   pick a warp (LRR; release a barrier when every live warp waits at it)
//   S_FETCH I$ lookup at prog_base + 4*pc   (miss: S_IREQ / S_IFILL line refill over the mem port)
//   S_DEC   decode + read operands for the warp's lanes (merged into S_FETCH when PIPELINED)
//   S_EXEC  ALU write-back / branch / SIMT commit, or start the divider / the lane-serial LSU
//   S_DIVW  wait for the per-lane iterative dividers (DIV/REM/QDIV)
//   S_MEM   LSU: active lanes one by one in ascending thread order (so the highest thread wins on
//           equal addresses, ADR-016): D$ hit, D$ refill, write-through store, SMEM access, or
//           an ATOMADD read-modify-write that holds the shared AXI port across read and write.
//
// The first fault (ISA.md "Faults") parks the core in S_FAULT with cause/pc/addr/warp until `inv`.
// `halt` (another core faulted, or soft reset) ends the block at the next instruction boundary.
// Registers and SMEM words carry a valid bit cleared at block start, so both read as zero in a new
// block (the model's per-block zeroed state) without a clearing loop.
`default_nettype none
module prism_core
  import prism_isa_pkg::*;
  import prism_pkg::*;
#(
  parameter int CORE_ID      = 0,
  parameter int THREADS      = 8,
  parameter int WARPS        = 2,
  parameter int NUM_REGS     = 32,
  parameter int SMEM_BYTES   = 1024,
  parameter int STACK_DEPTH  = 16,
  parameter int ICACHE_LINES = 64,
  parameter int DCACHE_LINES = 64,
  parameter bit PIPELINED    = 1'b0,
  parameter bit ATOMICS      = 1'b1
) (
  input  logic                  clk,
  input  logic                  rst_n,
  // control from the command processor
  input  logic                  inv,          // LAUNCH start / soft reset: invalidate I$/D$, leave S_FAULT
  input  logic                  start,        // run block (blk_*) of the current launch
  input  logic [WORD_W-1:0]     blk_x,
  input  logic [WORD_W-1:0]     blk_y,
  input  logic [WORD_W-1:0]     blk_lin,
  input  logic [ADDR_W-1:0]     prog_base,
  input  logic [PC_W-1:0]       entry_pc,
  input  logic [WORD_W-1:0]     grid_x,
  input  logic [WORD_W-1:0]     grid_y,
  input  logic [WORD_W-1:0]     block_dim,
  input  logic [ADDR_W-1:0]     arg_base,
  input  logic                  halt,
  output logic                  busy,
  output logic                  flt_valid,
  output logic [7:0]            flt_cause,
  output logic [PC_W-1:0]       flt_pc,
  output logic [ADDR_W-1:0]     flt_addr,
  output logic [7:0]            flt_warp,
  output logic [WORD_W-1:0]     flt_block,
  output logic                  issue,        // one warp instruction completed
  // memory port (to prism_mem_arb)
  output logic                  m_req_valid,
  input  logic                  m_req_ready,
  output logic                  m_req_write,
  output logic                  m_req_lock,
  output logic [ADDR_W-1:0]     m_req_addr,
  output logic [LEN_W-1:0]      m_req_len,
  output logic [BEAT_W-1:0]     m_req_wdata,
  output logic [BEAT_BYTES-1:0] m_req_wstrb,
  input  logic                  m_resp_valid,
  input  logic [BEAT_W-1:0]     m_resp_data,
  input  logic                  m_resp_last,
  input  logic                  m_resp_err
);
  localparam int LANES    = THREADS / WARPS;
  localparam int WID_W    = (WARPS > 1) ? $clog2(WARPS) : 1;
  localparam int LID_W    = (LANES > 1) ? $clog2(LANES) : 1;
  localparam int TID_W    = (THREADS > 1) ? $clog2(THREADS) : 1;
  localparam int RIDX_W   = $clog2(THREADS * NUM_REGS);
  localparam int SMEM_WORDS = SMEM_BYTES / 4;
  localparam int SIDX_W   = $clog2(SMEM_WORDS);
  localparam int SP_W     = $clog2(STACK_DEPTH + 2);
  localparam int BIDX_W   = $clog2(LINE_BEATS);
  localparam logic [LEN_W-1:0] LINE_LEN = LEN_W'(LINE_BEATS - 1);
  localparam int WORD_BYTES = WORD_W / 8;
  localparam int HALF_W   = WORD_W / 2;
  localparam int BYTE_W   = 8;

  typedef enum logic [4:0] {
    S_IDLE, S_INIT, S_SEL, S_FETCH, S_IREQ, S_IFILL, S_DEC, S_EXEC, S_DIVW, S_MEM,
    S_DREQ, S_DFILL, S_SREQ, S_SRESP, S_AREQ, S_ARESP, S_AWREQ, S_AWRESP, S_FAULT
  } state_e;
  state_e st;

  // ---------------------------------------------------------------- launch / block context
  logic [WORD_W-1:0] bx, by, blin;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      bx <= '0; by <= '0; blin <= '0;
    end else if (start && st == S_IDLE) begin
      bx <= blk_x; by <= blk_y; blin <= blk_lin;
    end
  end

  // ---------------------------------------------------------------- warps (SIMT stacks)
  logic [WID_W-1:0]  cw;                         // current warp
  logic [WID_W-1:0]  rr;                         // LRR pointer (model's `cur`)
  logic [PC_W-1:0]   w_pc   [WARPS];
  logic [PC_W-1:0]   w_rpc  [WARPS];
  logic [LANES-1:0]  w_mask [WARPS];
  logic [SP_W-1:0]   w_depth[WARPS];
  logic [PC_W-1:0]   w_sync [WARPS];
  logic [WARPS-1:0]  w_sync_v, w_bar, w_done;
  logic [WARPS-1:0]  w_init_mask_any;
  logic [LANES-1:0]  w_init_mask [WARPS];
  logic              simt_init, simt_commit, simt_bar_clr;
  simt_cmd_e         simt_cmd;
  logic [PC_W-1:0]   simt_target;
  logic [LANES-1:0]  simt_taken;

  for (genvar w = 0; w < WARPS; w++) begin : g_warp
    always_comb begin
      for (int l = 0; l < LANES; l++)
        w_init_mask[w][l] = (block_dim > WORD_W'(w * LANES + l));
    end
    assign w_init_mask_any[w] = |w_init_mask[w];
    prism_simt #(.LANES(LANES), .DEPTH(STACK_DEPTH), .PC_W(PC_W)) u_simt (
      .clk(clk), .rst_n(rst_n),
      .init(simt_init), .init_pc(entry_pc), .init_mask(w_init_mask[w]),
      .commit(simt_commit && cw == WID_W'(w)), .cmd(simt_cmd), .target(simt_target), .taken(simt_taken),
      .bar_clr(simt_bar_clr),
      .top_pc(w_pc[w]), .top_rpc(w_rpc[w]), .top_mask(w_mask[w]), .depth(w_depth[w]),
      .sync_v(w_sync_v[w]), .sync_pc(w_sync[w]), .bar(w_bar[w]), .done(w_done[w])
    );
  end

  // LRR pick: first warp from rr that is live and not at a barrier (all at the barrier: release)
  logic [WARPS-1:0] live, elig;
  logic             all_bar, pick_ok;
  logic [WID_W-1:0] pick;
  assign live    = ~w_done;
  assign all_bar = &(w_bar | w_done);
  assign elig    = live & (all_bar ? {WARPS{1'b1}} : ~w_bar);
  always_comb begin
    pick_ok = 1'b0;
    pick    = '0;
    for (int k = 0; k < WARPS; k++) begin
      if (!pick_ok && elig[(int'(rr) + k) % WARPS]) begin
        pick_ok = 1'b1;
        pick    = WID_W'((int'(rr) + k) % WARPS);
      end
    end
  end

  // ---------------------------------------------------------------- caches
  logic [ADDR_W-1:0] f_addr;
  logic              ic_hit;
  logic [BEAT_W-1:0] ic_beat;
  logic [WORD_W-1:0] ic_word;
  logic [BIDX_W-1:0] fill_beat;
  logic              fill_err;
  assign f_addr  = prog_base + {{(ADDR_W-PC_W-2){1'b0}}, w_pc[cw], 2'b00};
  assign ic_word = f_addr[2] ? ic_beat[BEAT_W-1:WORD_W] : ic_beat[WORD_W-1:0];

  prism_cache #(.LINES(ICACHE_LINES)) u_icache (
    .clk(clk), .rst_n(rst_n), .inv(inv),
    .addr(f_addr), .hit(ic_hit), .rbeat(ic_beat),
    .fill_we(st == S_IFILL && m_resp_valid), .fill_first(fill_beat == '0), .fill_last(m_resp_last),
    .fill_ok(!fill_err && !m_resp_err), .fill_addr(f_addr), .fill_beat(fill_beat), .fill_data(m_resp_data),
    .upd_we(1'b0), .upd_addr('0), .upd_data('0), .upd_strb('0)
  );

  logic [ADDR_W-1:0] maddr;
  logic              dc_hit;
  logic [BEAT_W-1:0] dc_beat;
  logic              dc_upd;
  logic [BEAT_W-1:0] st_wdata;
  logic [BEAT_BYTES-1:0] st_wstrb;

  logic dc_inv;
`ifdef MUTANT_PRISM_NO_DINV
  assign dc_inv = 1'b0;      // mutant (make mutate-gpu): D$ not invalidated at LAUNCH
`else
  assign dc_inv = inv;
`endif
  prism_cache #(.LINES(DCACHE_LINES)) u_dcache (
    .clk(clk), .rst_n(rst_n), .inv(dc_inv),
    .addr(maddr), .hit(dc_hit), .rbeat(dc_beat),
    .fill_we(st == S_DFILL && m_resp_valid), .fill_first(fill_beat == '0), .fill_last(m_resp_last),
    .fill_ok(!fill_err && !m_resp_err), .fill_addr(maddr), .fill_beat(fill_beat), .fill_data(m_resp_data),
    .upd_we(dc_upd), .upd_addr(maddr), .upd_data(st_wdata), .upd_strb(st_wstrb)
  );

  // ---------------------------------------------------------------- decode
  logic [WORD_W-1:0]    ir;
  logic [WORD_W-1:0]    dec_in;
  kind_e                dk;
  logic [OP_W-1:0]      dop;
  logic [REG_IDX_W-1:0] drd, drs, drt, dru;
  logic [WORD_W-1:0]    dimm;
  logic                 dbimm, dmsigned, dwr;
  logic [1:0]           dmsize;
  assign dec_in = (st == S_FETCH) ? ic_word : ir;

  prism_decode #(.NUM_REGS(NUM_REGS), .ATOMICS(ATOMICS)) u_dec (
    .instr(dec_in), .kind(dk), .op(dop), .rd(drd), .rs(drs), .rt(drt), .ru(dru), .imm(dimm),
    .b_imm(dbimm), .msize(dmsize), .msigned(dmsigned), .wr_rd(dwr)
  );

  // ---------------------------------------------------------------- register file
  // THREADS x NUM_REGS words + a valid bit each (cleared per block: registers start at 0).
  logic [WORD_W-1:0]             rf   [THREADS * NUM_REGS];
  logic [THREADS*NUM_REGS-1:0]   rf_v;

  function automatic logic [RIDX_W-1:0] ridx(input int t, input logic [REG_IDX_W-1:0] r);
    return RIDX_W'(t * NUM_REGS + int'(r));
  endfunction

  // special registers of lane l of the current warp
  function automatic logic [WORD_W-1:0] sreg(input logic [IMM_W-1:0] i, input int l, input logic [WID_W-1:0] w);
    unique case (i)
      SR_TID:      return WORD_W'(int'(w) * LANES + l);
      SR_NTID:     return block_dim;
      SR_CTAID_X:  return bx;
      SR_CTAID_Y:  return by;
      SR_NCTAID_X: return grid_x;
      SR_NCTAID_Y: return grid_y;
      SR_ARGBASE:  return arg_base;
      SR_COREID:   return WORD_W'(CORE_ID);
      SR_WARPID:   return WORD_W'(w);
      SR_LANEID:   return WORD_W'(l);
      default:     return '0;
    endcase
  endfunction

  // latched instruction
  kind_e                k_q;
  logic [OP_W-1:0]      op_q;
  logic [REG_IDX_W-1:0] rd_q;
  logic [WORD_W-1:0]    imm_q;
  logic                 wr_q, msigned_q;
  logic [1:0]           msize_q;
  logic [PC_W-1:0]      pc_q;
  logic [LANES-1:0]     mask_q;
  logic [WORD_W-1:0]    opa [LANES];
  logic [WORD_W-1:0]    opb [LANES];
  logic [WORD_W-1:0]    opc [LANES];
  logic [WORD_W-1:0]    opd [LANES];

  function automatic logic [WORD_W-1:0] rdreg(input int t, input logic [REG_IDX_W-1:0] r);
    if (r == '0 || !rf_v[ridx(t, r)]) return '0;
    return rf[ridx(t, r)];
  endfunction

  logic latch;   // the decode cycle: S_DEC, or an I$ hit in S_FETCH when PIPELINED
  assign latch = (st == S_DEC) || (PIPELINED && st == S_FETCH && ic_hit && f_addr[1:0] == 2'b00);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ir <= '0; k_q <= K_NOP; op_q <= '0; rd_q <= '0; imm_q <= '0; wr_q <= 1'b0; msigned_q <= 1'b0;
      msize_q <= '0; pc_q <= '0; mask_q <= '0;
      for (int l = 0; l < LANES; l++) begin
        opa[l] <= '0; opb[l] <= '0; opc[l] <= '0; opd[l] <= '0;
      end
    end else begin
      if (st == S_FETCH && ic_hit) ir <= ic_word;
      if (latch) begin
        k_q <= dk; op_q <= dop; rd_q <= drd; imm_q <= dimm; wr_q <= dwr; msigned_q <= dmsigned;
        msize_q <= dmsize; pc_q <= w_pc[cw]; mask_q <= w_mask[cw];
        for (int l = 0; l < LANES; l++) begin
          opa[l] <= (dop == OP_S2R) ? sreg(dimm[IMM_W-1:0], l, cw) : rdreg(int'(cw) * LANES + l, drs);
          opb[l] <= dbimm ? dimm : rdreg(int'(cw) * LANES + l, drt);
          opc[l] <= rdreg(int'(cw) * LANES + l, dru);
          opd[l] <= rdreg(int'(cw) * LANES + l, drd);
        end
      end
    end
  end

  // ---------------------------------------------------------------- ALU / dividers
  logic [WORD_W-1:0] alu_y [LANES];
  logic [WORD_W-1:0] div_y [LANES];
  logic [LANES-1:0]  div_done;
  logic              div_start;
  for (genvar l = 0; l < LANES; l++) begin : g_lane
    prism_alu u_alu (.op(op_q), .a(opa[l]), .b(opb[l]), .c(opc[l]), .y(alu_y[l]));
    prism_div u_div (.clk(clk), .rst_n(rst_n), .start(div_start), .op(op_q), .a(opa[l]), .b(opb[l]),
                     .done(div_done[l]), .y(div_y[l]));
  end

  // ---------------------------------------------------------------- branch resolution
  logic [LANES-1:0] taken;
  logic             reuse, ovf;
  logic [SP_W:0]    new_depth;
  always_comb begin
    for (int l = 0; l < LANES; l++)
      taken[l] = mask_q[l] && ((opa[l] == '0) == (op_q == OP_BZ));
  end
  assign reuse     = (w_depth[cw] > SP_W'(1)) && (w_rpc[cw] == w_sync[cw]);
  assign new_depth = {1'b0, w_depth[cw]} + (reuse ? (SP_W+1)'(1) : (SP_W+1)'(2));
  assign ovf       = (new_depth - 1'b1) > (SP_W+1)'(STACK_DEPTH);

  // ---------------------------------------------------------------- LSU address checks
  logic [LANES-1:0]  rem_mask;                   // lanes still to do in S_MEM
  logic [LID_W-1:0]  ml;                         // current LSU lane
  logic              ml_any;
  always_comb begin
    ml = '0; ml_any = 1'b0;
`ifdef MUTANT_PRISM_LANE_ORDER
    // mutant (make mutate-gpu): lanes in descending order, so the lowest thread wins a shared address
    for (int l = 0; l < LANES; l++)
`else
    for (int l = LANES - 1; l >= 0; l--)
`endif
      if (rem_mask[l]) begin ml = LID_W'(l); ml_any = 1'b1; end
  end

  logic [ADDR_W-1:0] lane_addr [LANES];
  always_comb begin
    for (int l = 0; l < LANES; l++)
      lane_addr[l] = opa[l] + ((k_q == K_ATOM) ? '0 : imm_q);
  end
  assign maddr = lane_addr[ml];

  // precheck in S_EXEC: first active lane (ascending) with a misaligned / out-of-SMEM address
  logic             pre_flt;
  logic [7:0]       pre_cause;
  logic [ADDR_W-1:0] pre_addr;
  always_comb begin
    logic [1:0] sz;
    pre_flt = 1'b0; pre_cause = '0; pre_addr = '0;
    sz = (k_q == K_LD || k_q == K_ST) ? msize_q : 2'd2;
    for (int l = 0; l < LANES; l++) begin
      if (!pre_flt && mask_q[l]) begin
        if ((sz == 2'd1 && lane_addr[l][0]) || (sz == 2'd2 && lane_addr[l][1:0] != 2'b00)) begin
          pre_flt = 1'b1; pre_cause = FAULT_MISALIGNED; pre_addr = lane_addr[l];
        end else if ((k_q == K_LDS || k_q == K_STS) &&
                     ({1'b0, lane_addr[l]} + (ADDR_W+1)'(WORD_BYTES) > (ADDR_W+1)'(SMEM_BYTES))) begin
          pre_flt = 1'b1; pre_cause = FAULT_BUS; pre_addr = lane_addr[l];
        end
      end
    end
  end

  // load data extraction (D$ beat or atomic read beat)
  logic [BEAT_W-1:0] ld_sh;
  logic [WORD_W-1:0] ld_val;
  assign ld_sh = dc_beat >> {maddr[BEAT_OFF_W-1:0], 3'b000};
  always_comb begin
    unique case (msize_q)
      2'd0:    ld_val = msigned_q ? {{(WORD_W-BYTE_W){ld_sh[BYTE_W-1]}}, ld_sh[BYTE_W-1:0]}
                                  : {{(WORD_W-BYTE_W){1'b0}}, ld_sh[BYTE_W-1:0]};
      2'd1:    ld_val = msigned_q ? {{(WORD_W-HALF_W){ld_sh[HALF_W-1]}}, ld_sh[HALF_W-1:0]}
                                  : {{(WORD_W-HALF_W){1'b0}}, ld_sh[HALF_W-1:0]};
      default: ld_val = ld_sh[WORD_W-1:0];
    endcase
  end

  // store beat (data replicated over the beat, strobes select the bytes)
  logic [1:0]        st_size;
  logic [WORD_W-1:0] st_data;
  logic [WORD_W-1:0] atom_old, atom_new;
  assign st_size = (k_q == K_ATOM) ? 2'd2 : msize_q;
  assign st_data = (k_q == K_ATOM) ? atom_new : opd[ml];
  always_comb begin
    unique case (st_size)
      2'd0:    st_wdata = {(BEAT_W/BYTE_W){st_data[BYTE_W-1:0]}};
      2'd1:    st_wdata = {(BEAT_W/HALF_W){st_data[HALF_W-1:0]}};
      default: st_wdata = {(BEAT_W/WORD_W){st_data}};
    endcase
    unique case (st_size)
      2'd0:    st_wstrb = BEAT_BYTES'(4'b0001) << maddr[BEAT_OFF_W-1:0];
      2'd1:    st_wstrb = BEAT_BYTES'(4'b0011) << maddr[BEAT_OFF_W-1:0];
      default: st_wstrb = BEAT_BYTES'(4'b1111) << maddr[BEAT_OFF_W-1:0];
    endcase
  end

  // ---------------------------------------------------------------- shared memory
  logic [WORD_W-1:0]     smem [SMEM_WORDS];
  logic [SMEM_WORDS-1:0] smem_v;
  logic [SIDX_W-1:0]     sidx;
  logic [WORD_W-1:0]     smem_rd;
  assign sidx    = maddr[2 +: SIDX_W];
  assign smem_rd = smem_v[sidx] ? smem[sidx] : '0;

  // ---------------------------------------------------------------- main FSM
  logic              rf_we1;                    // one-lane register write (loads, atomics)
  logic [WORD_W-1:0] rf_wd1;
  logic              rf_wall;                   // all active lanes (ALU, DIV)
  logic              do_fault;
  logic [7:0]        nf_cause;
  logic [ADDR_W-1:0] nf_addr;
  logic [PC_W-1:0]   nf_pc;

  always_comb begin
    simt_commit = 1'b0; simt_cmd = SC_NEXT; simt_target = imm_q[PC_W-1:0]; simt_taken = taken;
    div_start = 1'b0; rf_we1 = 1'b0; rf_wd1 = '0; rf_wall = 1'b0; dc_upd = 1'b0;
    do_fault = 1'b0; nf_cause = '0; nf_addr = '0; nf_pc = pc_q;
    unique case (st)
      S_FETCH: if (f_addr[1:0] != 2'b00) begin
        do_fault = 1'b1; nf_cause = FAULT_MISALIGNED; nf_addr = f_addr; nf_pc = w_pc[cw];
      end
      S_IFILL: if (m_resp_valid && m_resp_last && (fill_err || m_resp_err)) begin
        do_fault = 1'b1; nf_cause = FAULT_BUS; nf_addr = f_addr; nf_pc = w_pc[cw];
      end
      S_EXEC: begin
        unique case (k_q)
          K_NOP:  simt_commit = 1'b1;
          K_ALU:  begin rf_wall = 1'b1; simt_commit = 1'b1; end
          K_DIV:  div_start = 1'b1;
          K_SYNC: begin simt_commit = 1'b1; simt_cmd = SC_SYNC; end
          K_BAR:  begin simt_commit = 1'b1; simt_cmd = SC_BAR; end
          K_RET:  begin simt_commit = 1'b1; simt_cmd = SC_RET; end
          K_JMP:  begin simt_commit = 1'b1; simt_cmd = SC_JUMP; end
          K_BR: begin
            if (taken == mask_q) begin
              simt_commit = 1'b1; simt_cmd = SC_JUMP;
            end else if (taken == '0) begin
              simt_commit = 1'b1;
            end else if (!w_sync_v[cw]) begin
              do_fault = 1'b1; nf_cause = FAULT_NOSYNC;
            end else if (ovf) begin
              do_fault = 1'b1; nf_cause = FAULT_STACK;
            end else begin
              simt_commit = 1'b1; simt_cmd = SC_DIV;
            end
          end
          K_TRAP: begin do_fault = 1'b1; nf_cause = FAULT_TRAP; nf_addr = imm_q; end
          K_LD, K_ST, K_LDS, K_STS, K_ATOM:
            if (pre_flt) begin do_fault = 1'b1; nf_cause = pre_cause; nf_addr = pre_addr; end
          default: begin do_fault = 1'b1; nf_cause = FAULT_ILLEGAL; end
        endcase
      end
      S_DIVW: if (&div_done) begin rf_wall = 1'b1; simt_commit = 1'b1; end
      S_MEM: begin
        if (!ml_any) simt_commit = 1'b1;
        else if (k_q == K_LDS) begin rf_we1 = 1'b1; rf_wd1 = smem_rd; end
        else if (k_q == K_LD && dc_hit) begin rf_we1 = 1'b1; rf_wd1 = ld_val; end
      end
      S_DFILL: if (m_resp_valid && m_resp_last && (fill_err || m_resp_err)) begin
        do_fault = 1'b1; nf_cause = FAULT_BUS; nf_addr = maddr;
      end
      S_SRESP: if (m_resp_valid) begin
        if (m_resp_err) begin do_fault = 1'b1; nf_cause = FAULT_BUS; nf_addr = maddr; end
        else dc_upd = 1'b1;
      end
      S_ARESP: if (m_resp_valid && m_resp_err) begin
        do_fault = 1'b1; nf_cause = FAULT_BUS; nf_addr = maddr;
      end
      S_AWRESP: if (m_resp_valid) begin
        if (m_resp_err) begin do_fault = 1'b1; nf_cause = FAULT_BUS; nf_addr = maddr; end
        else begin dc_upd = 1'b1; rf_we1 = 1'b1; rf_wd1 = atom_old; end
      end
      default: ;
    endcase
  end

  assign simt_init    = (st == S_INIT);
  assign simt_bar_clr = (st == S_SEL) && all_bar && pick_ok;
  assign issue        = simt_commit;
  assign busy         = (st != S_IDLE) && (st != S_FAULT);

  // atomic: old value from the read beat, new = old + rt
  logic [BEAT_W-1:0] aread_sh;
  assign aread_sh = m_resp_data >> {maddr[BEAT_OFF_W-1:0], 3'b000};
  assign atom_new = atom_old + opb[ml];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= S_IDLE; cw <= '0; rr <= '0; rem_mask <= '0; fill_beat <= '0; fill_err <= 1'b0;
      atom_old <= '0;
      flt_valid <= 1'b0; flt_cause <= '0; flt_pc <= '0; flt_addr <= '0; flt_warp <= '0; flt_block <= '0;
      rf_v <= '0; smem_v <= '0;
    end else begin
      // register writes
      if (rf_wall && wr_q && rd_q != '0) begin
        for (int l = 0; l < LANES; l++)
          if (mask_q[l]) begin
            rf[ridx(int'(cw) * LANES + l, rd_q)]   <= (k_q == K_DIV) ? div_y[l] : alu_y[l];
            rf_v[ridx(int'(cw) * LANES + l, rd_q)] <= 1'b1;
          end
      end
      if (rf_we1 && rd_q != '0) begin
        rf[ridx(int'(cw) * LANES + int'(ml), rd_q)]   <= rf_wd1;
        rf_v[ridx(int'(cw) * LANES + int'(ml), rd_q)] <= 1'b1;
      end
      if (st == S_MEM && ml_any && k_q == K_STS) begin
        smem[sidx]   <= opd[ml];
        smem_v[sidx] <= 1'b1;
      end

      if (do_fault) begin
        st <= S_FAULT; flt_valid <= 1'b1; flt_cause <= nf_cause; flt_pc <= nf_pc; flt_addr <= nf_addr;
        flt_warp <= 8'(cw); flt_block <= blin;
      end else begin
        unique case (st)
          S_IDLE: if (start) st <= S_INIT;
          S_INIT: begin
            rf_v <= '0; smem_v <= '0; rr <= '0; st <= S_SEL;
          end
          S_SEL: begin
            if (!(|live) || halt) st <= S_IDLE;
            else if (pick_ok) begin
              cw <= pick;
              rr <= WID_W'((int'(pick) + 1) % WARPS);
              st <= S_FETCH;
            end
          end
          S_FETCH: begin
            if (ic_hit) st <= PIPELINED ? S_EXEC : S_DEC;
            else        st <= S_IREQ;
          end
          S_IREQ: if (m_req_ready) begin st <= S_IFILL; fill_beat <= '0; fill_err <= 1'b0; end
          S_IFILL: if (m_resp_valid) begin
            fill_beat <= fill_beat + 1'b1;
            fill_err  <= fill_err | m_resp_err;
            if (m_resp_last) st <= S_FETCH;
          end
          S_DEC: st <= S_EXEC;
          S_EXEC: begin
            unique case (k_q)
              K_DIV: st <= S_DIVW;
              K_LD, K_ST, K_LDS, K_STS, K_ATOM: begin rem_mask <= mask_q; st <= S_MEM; end
              default: st <= S_SEL;
            endcase
          end
          S_DIVW: if (&div_done) st <= S_SEL;
          S_MEM: begin
            if (!ml_any) st <= S_SEL;
            else unique case (k_q)
              K_LDS, K_STS: rem_mask[ml] <= 1'b0;
              K_LD:   if (dc_hit) rem_mask[ml] <= 1'b0; else st <= S_DREQ;
              K_ST:   st <= S_SREQ;
              default: st <= S_AREQ;          // K_ATOM
            endcase
          end
          S_DREQ: if (m_req_ready) begin st <= S_DFILL; fill_beat <= '0; fill_err <= 1'b0; end
          S_DFILL: if (m_resp_valid) begin
            fill_beat <= fill_beat + 1'b1;
            fill_err  <= fill_err | m_resp_err;
            if (m_resp_last) st <= S_MEM;
          end
          S_SREQ: if (m_req_ready) st <= S_SRESP;
          S_SRESP: if (m_resp_valid) begin rem_mask[ml] <= 1'b0; st <= S_MEM; end
          S_AREQ: if (m_req_ready) st <= S_ARESP;
          S_ARESP: if (m_resp_valid) begin atom_old <= aread_sh[WORD_W-1:0]; st <= S_AWREQ; end
          S_AWREQ: if (m_req_ready) st <= S_AWRESP;
          S_AWRESP: if (m_resp_valid) begin rem_mask[ml] <= 1'b0; st <= S_MEM; end
          S_FAULT: ;
          default: st <= S_IDLE;
        endcase
      end
      if (inv) begin
        st <= S_IDLE; flt_valid <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------- memory port requests
  always_comb begin
    m_req_valid = 1'b0; m_req_write = 1'b0; m_req_lock = 1'b0; m_req_addr = '0; m_req_len = '0;
    m_req_wdata = st_wdata; m_req_wstrb = st_wstrb;
    unique case (st)
      S_IREQ: begin
        m_req_valid = 1'b1; m_req_addr = {f_addr[ADDR_W-1:LINE_OFF_W], {LINE_OFF_W{1'b0}}}; m_req_len = LINE_LEN;
      end
      S_DREQ: begin
        m_req_valid = 1'b1; m_req_addr = {maddr[ADDR_W-1:LINE_OFF_W], {LINE_OFF_W{1'b0}}}; m_req_len = LINE_LEN;
      end
      S_SREQ, S_AWREQ: begin
        m_req_valid = 1'b1; m_req_write = 1'b1; m_req_addr = {maddr[ADDR_W-1:BEAT_OFF_W], {BEAT_OFF_W{1'b0}}};
      end
      S_AREQ: begin
        m_req_valid = 1'b1; m_req_lock = 1'b1; m_req_addr = {maddr[ADDR_W-1:BEAT_OFF_W], {BEAT_OFF_W{1'b0}}};
      end
      default: ;
    endcase
  end

`ifdef PRISM_TRACE
  // issue trace for the cocotb tests: "<block> <warp> <pc>" per completed warp instruction
  integer trace_fd;
  initial trace_fd = $fopen($sformatf("prism_trace_core%0d.txt", CORE_ID), "w");
  always_ff @(posedge clk)
    if (rst_n && simt_commit) begin
      $fwrite(trace_fd, "%0d %0d %0d\n", blin, cw, pc_q);
      $fflush(trace_fd);
    end
`endif

  // unused bits: TID_W documents the thread index width
  logic unused;
  assign unused = ^{aread_sh[BEAT_W-1:WORD_W], ld_sh[BEAT_W-1:WORD_W], w_init_mask_any, TID_W[0]};
endmodule
`default_nettype wire
