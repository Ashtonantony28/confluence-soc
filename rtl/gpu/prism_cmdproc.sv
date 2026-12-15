// prism_cmdproc.sv: Prism command processor and block dispatcher (docs/computer/gpu/COMMANDS.md,
// ADR 0009). Owns the CSR state that hardware drives (STATUS, RING_HEAD, FENCE, FAULT_*, CYCLES,
// INSTRET, IRQ_STATUS events) and walks the command ring:
//
//   while CTRL.enable && HEAD != TAIL && !STATUS.fault:
//     fetch 32 bytes at RING_BASE + HEAD over the memory port (one 4-beat burst)
//     LAUNCH: check it (fault 7), invalidate every core's I$/D$, hand blocks in linear order
//             y * grid_x + x to free cores, wait until every core is idle (all stores answered)
//     FENCE:  (all earlier work is complete by construction) store value to MEM32[write_addr]
//             when write_addr != 0, then FENCE = value, then the fence IRQ if w0[8]
//     NOP;    anything else faults with cause 7
//     HEAD = (HEAD + 32) mod RING_SIZE           (also after a faulting command, like the model)
//
// The first core fault (lowest core index on a tie) is recorded in FAULT_*; every other core stops
// at its next instruction boundary. Soft reset waits for the cores to stop, then clears HEAD,
// TAIL, STATUS.fault, FAULT_* and IRQ_STATUS. Like tiny-gpu-extended's dispatch.sv + dcr.sv, with
// a memory-resident command ring in place of the device control register.
`default_nettype none
module prism_cmdproc
  import prism_isa_pkg::*;
  import prism_pkg::*;
  import cx_prism_regs_pkg::*;
#(
  parameter int NUM_CORES   = 4,
  parameter int THREADS     = 8,
  parameter int WARPS       = 2,
  parameter int NUM_REGS    = 32,
  parameter int SMEM_BYTES  = 1024,
  parameter int STACK_DEPTH = 16,
  parameter bit ATOMICS     = 1'b1
) (
  input  logic                   clk,
  input  logic                   rst_n,
  input  cx_prism_regs__out_t    hwif_out,
  output cx_prism_regs__in_t     hwif_in,
  output logic                   irq,
  // cores
  output logic [NUM_CORES-1:0]   core_start,
  output logic [WORD_W-1:0]      blk_x,
  output logic [WORD_W-1:0]      blk_y,
  output logic [WORD_W-1:0]      blk_lin,
  output logic [ADDR_W-1:0]      prog_base,
  output logic [PC_W-1:0]        entry_pc,
  output logic [WORD_W-1:0]      grid_x,
  output logic [WORD_W-1:0]      grid_y,
  output logic [WORD_W-1:0]      block_dim,
  output logic [ADDR_W-1:0]      arg_base,
  output logic                   core_inv,
  output logic                   core_halt,
  input  logic [NUM_CORES-1:0]   core_busy,
  input  logic [NUM_CORES-1:0]   core_issue,
  input  logic [NUM_CORES-1:0]   flt_valid,
  input  logic [7:0]             flt_cause [NUM_CORES],
  input  logic [PC_W-1:0]        flt_pc    [NUM_CORES],
  input  logic [ADDR_W-1:0]      flt_addr  [NUM_CORES],
  input  logic [7:0]             flt_warp  [NUM_CORES],
  input  logic [WORD_W-1:0]      flt_block [NUM_CORES],
  // memory port
  output logic                   m_req_valid,
  input  logic                   m_req_ready,
  output logic                   m_req_write,
  output logic [ADDR_W-1:0]      m_req_addr,
  output logic [LEN_W-1:0]       m_req_len,
  output logic [BEAT_W-1:0]      m_req_wdata,
  output logic [BEAT_BYTES-1:0]  m_req_wstrb,
  input  logic                   m_resp_valid,
  input  logic [BEAT_W-1:0]      m_resp_data,
  input  logic                   m_resp_last,
  input  logic                   m_resp_err,
  input  logic                   arb_idle
);
  localparam int CI_W = (NUM_CORES > 1) ? $clog2(NUM_CORES) : 1;
  localparam int CW_W = $clog2(CMD_WORDS);
  localparam int BLK_CTX_W = 16;
  localparam logic [LEN_W-1:0] CMD_LEN = LEN_W'(CMD_BYTES / BEAT_BYTES - 1);
  localparam int WPB = BEAT_BYTES / 4;          // 32-bit words per beat

  typedef enum logic [3:0] {
    C_IDLE, C_FREQ, C_FDATA, C_DECODE, C_INV, C_RUN, C_WREQ, C_WRESP, C_ADVANCE, C_DRAIN
  } cstate_e;
  cstate_e st;

  logic [WORD_W-1:0] cmd [CMD_WORDS];
  logic [CW_W-1:0]   wi;                         // next command word to fill
  logic              ferr;
  logic [ADDR_W-1:0] head, fence_val;
  logic              fault, busy_q, sr_pend;
  logic [ADDR_W-1:0] f_addr_q;
  logic [7:0]        f_cause_q;
  logic [PC_W-1:0]   f_pc_q;
  logic [7:0]        f_core_q, f_warp_q;
  logic [BLK_CTX_W-1:0] f_blk_q;
  logic [WORD_W-1:0] cycles, instret;
  logic [WORD_W-1:0] total, next_lin, bx, by;
  logic              set_fence_irq, set_fault_irq, clr_ring;

  logic [ADDR_W-1:0] ring_base, ring_size, tail;
  logic              enable;
  assign ring_base = hwif_out.RING_BASE.addr.value;
  assign ring_size = hwif_out.RING_SIZE.bytes.value;
  assign tail      = hwif_out.RING_TAIL.offset.value;
  assign enable    = hwif_out.CTRL.enable.value;

  // ---- CSR outputs
  always_comb begin
    hwif_in = '{default: '0};
    hwif_in.CAPS0.cores.next      = 8'(NUM_CORES);
    hwif_in.CAPS0.threads.next    = 8'(THREADS);
    hwif_in.CAPS0.warps.next      = 8'(WARPS);
    hwif_in.CAPS0.regs.next       = 8'(NUM_REGS);
    hwif_in.CAPS1.smem_bytes.next = 16'(SMEM_BYTES);
    hwif_in.CAPS1.atom.next       = ATOMICS;
    hwif_in.CAPS1.fp32.next       = 1'b0;
    hwif_in.CAPS1.log2_stack.next = 4'($clog2(STACK_DEPTH));
    hwif_in.STATUS.busy.next      = busy_q;
    hwif_in.STATUS.fault.next     = fault;
    hwif_in.STATUS.empty.next     = (head == tail);
    hwif_in.IRQ_STATUS.fence.hwset = set_fence_irq;
    hwif_in.IRQ_STATUS.fault.hwset = set_fault_irq;
    hwif_in.IRQ_STATUS.fence.hwclr = clr_ring;
    hwif_in.IRQ_STATUS.fault.hwclr = clr_ring;
    hwif_in.RING_HEAD.offset.next  = head;
    hwif_in.RING_TAIL.offset.hwclr = clr_ring;
    hwif_in.FENCE.value.next       = fence_val;
    hwif_in.FAULT_ADDR.addr.next   = f_addr_q;
    hwif_in.FAULT_INFO.cause.next  = f_cause_q;
    hwif_in.FAULT_INFO.pc.next     = f_pc_q;
    hwif_in.FAULT_CTX.core.next    = f_core_q;
    hwif_in.FAULT_CTX.warp.next    = f_warp_q;
    hwif_in.FAULT_CTX.block.next   = f_blk_q;
    hwif_in.CYCLES.count.next      = cycles;
    hwif_in.INSTRET.count.next     = instret;
  end

  assign irq = (hwif_out.IRQ_STATUS.fence.value && hwif_out.IRQ_EN.fence.value) ||
               (hwif_out.IRQ_STATUS.fault.value && hwif_out.IRQ_EN.fault.value);

  // ---- command fields
  logic [7:0]  c_op;
  logic        c_fence_irq;
  assign c_op        = cmd[0][7:0];
  assign c_fence_irq = cmd[0][CMD_FENCE_IRQ_BIT];
  logic launch_bad;
  assign launch_bad = (cmd[5] == '0) || (cmd[5] > WORD_W'(THREADS)) || (cmd[3] == '0) || (cmd[4] == '0);

  // ---- dispatcher: lowest-index idle core takes the next block
  logic              any_free;
  logic [CI_W-1:0]   free_idx;
  always_comb begin
    any_free = 1'b0; free_idx = '0;
    for (int c = NUM_CORES - 1; c >= 0; c--)
      if (!core_busy[c] && !flt_valid[c]) begin any_free = 1'b1; free_idx = CI_W'(c); end
  end
  logic dispatch;
  assign dispatch = (st == C_RUN) && !core_halt && (next_lin != total) && any_free && !(|flt_valid);
  always_comb begin
    core_start = '0;
    if (dispatch) core_start[free_idx] = 1'b1;
  end
  assign blk_x   = bx;
  assign blk_y   = by;
  assign blk_lin = next_lin;

  // ---- first core fault
  logic            cf_any;
  logic [CI_W-1:0] cf_idx;
  always_comb begin
    cf_any = 1'b0; cf_idx = '0;
    for (int c = NUM_CORES - 1; c >= 0; c--)
      if (flt_valid[c]) begin cf_any = 1'b1; cf_idx = CI_W'(c); end
  end

  // ---- instret: warp instructions issued this cycle
  logic [CI_W:0] n_issue;
  always_comb begin
    n_issue = '0;
    for (int c = 0; c < NUM_CORES; c++) n_issue = n_issue + (CI_W+1)'(core_issue[c]);
  end

  // ---- fence store
  logic [ADDR_W-1:0] wr_addr;
  assign wr_addr = cmd[2];

  logic quiet;
  assign quiet = !(|core_busy) && arb_idle;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= C_IDLE; wi <= '0; ferr <= 1'b0; head <= '0; fence_val <= '0; fault <= 1'b0; busy_q <= 1'b0;
      sr_pend <= 1'b0; f_addr_q <= '0; f_cause_q <= '0; f_pc_q <= '0; f_core_q <= '0; f_warp_q <= '0;
      f_blk_q <= '0; cycles <= '0; instret <= '0; total <= '0; next_lin <= '0; bx <= '0; by <= '0;
      prog_base <= '0; entry_pc <= '0; grid_x <= '0; grid_y <= '0; block_dim <= '0; arg_base <= '0;
      core_halt <= 1'b0;
      for (int i = 0; i < CMD_WORDS; i++) cmd[i] <= '0;
    end else begin
      if (hwif_out.CTRL.soft_reset.value) sr_pend <= 1'b1;
      if (busy_q) cycles <= cycles + 1'b1;
      instret <= instret + WORD_W'(n_issue);

      unique case (st)
        C_IDLE: begin
          busy_q <= 1'b0;
          if (sr_pend) begin
            st <= C_DRAIN; core_halt <= 1'b1;
          end else if (enable && head != tail && !fault) begin
            st <= C_FREQ; busy_q <= 1'b1;
          end
        end
        C_FREQ: if (m_req_ready) begin st <= C_FDATA; wi <= '0; ferr <= 1'b0; end
        C_FDATA: if (m_resp_valid) begin
          for (int k = 0; k < WPB; k++) cmd[int'(wi) + k] <= m_resp_data[32*k +: 32];
          wi   <= wi + CW_W'(WPB);
          ferr <= ferr | m_resp_err;
          if (m_resp_last) begin
            if (ferr || m_resp_err) begin
              // the ring itself is unreadable: bus error at the command address
              fault <= 1'b1; f_cause_q <= FAULT_BUS; f_pc_q <= '0; f_addr_q <= m_req_addr_q;
              f_core_q <= '0; f_warp_q <= '0; f_blk_q <= '0;
              st <= C_ADVANCE;
            end else st <= C_DECODE;
          end
        end
        C_DECODE: begin
          unique case (c_op)
            CMD_NOP: st <= C_ADVANCE;
            CMD_LAUNCH: begin
              if (launch_bad) begin
                fault <= 1'b1; f_cause_q <= FAULT_LAUNCH; f_pc_q <= '0; f_addr_q <= '0;
                f_core_q <= '0; f_warp_q <= '0; f_blk_q <= '0;
                st <= C_ADVANCE;
              end else begin
                prog_base <= cmd[1]; entry_pc <= cmd[2][PC_W-1:0]; grid_x <= cmd[3]; grid_y <= cmd[4];
                block_dim <= cmd[5]; arg_base <= cmd[6];
                total <= cmd[3] * cmd[4]; next_lin <= '0; bx <= '0; by <= '0;
                st <= C_INV;
              end
            end
            CMD_FENCE: begin
              if (wr_addr == '0) st <= C_WRESP;     // nothing to store: complete below
              else if (wr_addr[1:0] != 2'b00) begin
                fault <= 1'b1; f_cause_q <= FAULT_MISALIGNED; f_pc_q <= '0; f_addr_q <= wr_addr;
                f_core_q <= '0; f_warp_q <= '0; f_blk_q <= '0;
                st <= C_ADVANCE;
              end else st <= C_WREQ;
            end
            default: begin
              fault <= 1'b1; f_cause_q <= FAULT_LAUNCH; f_pc_q <= '0; f_addr_q <= '0;
              f_core_q <= '0; f_warp_q <= '0; f_blk_q <= '0;
              st <= C_ADVANCE;
            end
          endcase
        end
        C_INV: st <= C_RUN;
        C_RUN: begin
          if (cf_any && !core_halt) begin
            fault <= 1'b1; f_cause_q <= flt_cause[cf_idx]; f_pc_q <= flt_pc[cf_idx];
            f_addr_q <= flt_addr[cf_idx]; f_core_q <= 8'(cf_idx); f_warp_q <= flt_warp[cf_idx];
            f_blk_q <= flt_block[cf_idx][BLK_CTX_W-1:0];
            core_halt <= 1'b1;
          end
          if (sr_pend) core_halt <= 1'b1;
          if (dispatch) begin
            next_lin <= next_lin + 1'b1;
            if (bx == grid_x - 1'b1) begin bx <= '0; by <= by + 1'b1; end
            else bx <= bx + 1'b1;
          end
          if ((core_halt || next_lin == total) && !dispatch && quiet) begin
            core_halt <= 1'b0;
            st <= C_ADVANCE;
          end
        end
        C_WREQ: if (m_req_ready) st <= C_WRESP;
        C_WRESP: begin
          if (wr_addr == '0 || m_resp_valid) begin
            if (wr_addr != '0 && m_resp_err) begin
              fault <= 1'b1; f_cause_q <= FAULT_BUS; f_pc_q <= '0; f_addr_q <= wr_addr;
              f_core_q <= '0; f_warp_q <= '0; f_blk_q <= '0;
            end else begin
              fence_val <= cmd[1];
            end
            st <= C_ADVANCE;
          end
        end
        C_ADVANCE: begin
          head <= (head + ADDR_W'(CMD_BYTES)) & (ring_size - 1'b1);
          busy_q <= 1'b0;
          st <= C_IDLE;
        end
        C_DRAIN: if (quiet) begin
          // soft reset: the cores have stopped; clear the ring and the fault state
          head <= '0; fault <= 1'b0; f_addr_q <= '0; f_cause_q <= '0; f_pc_q <= '0; f_core_q <= '0;
          f_warp_q <= '0; f_blk_q <= '0; sr_pend <= 1'b0; core_halt <= 1'b0;
          st <= C_IDLE;
        end
        default: st <= C_IDLE;
      endcase
    end
  end

  // event pulses
  assign set_fence_irq = (st == C_WRESP) && (wr_addr == '0 || (m_resp_valid && !m_resp_err)) && c_fence_irq;
  logic fault_rise;
  logic fault_d;
  always_ff @(posedge clk) begin
    if (!rst_n) fault_d <= 1'b0;
    else        fault_d <= fault;
  end
  assign fault_rise    = fault && !fault_d;
  assign set_fault_irq = fault_rise;
  assign clr_ring      = (st == C_DRAIN) && quiet;
  // caches are invalidated (and core faults cleared) at each LAUNCH and at soft reset
  assign core_inv      = (st == C_INV) || clr_ring;

  // ---- memory requests
  logic [ADDR_W-1:0] m_req_addr_q;
  assign m_req_addr_q = ring_base + (head & (ring_size - 1'b1));
  always_comb begin
    m_req_valid = 1'b0; m_req_write = 1'b0; m_req_addr = '0; m_req_len = '0;
    m_req_wdata = {(BEAT_W/WORD_W){cmd[1]}};
    m_req_wstrb = BEAT_BYTES'(4'b1111) << wr_addr[BEAT_OFF_W-1:0];
    unique case (st)
      C_FREQ: begin
        m_req_valid = 1'b1; m_req_addr = {m_req_addr_q[ADDR_W-1:LINE_OFF_W], {LINE_OFF_W{1'b0}}};
        m_req_len = CMD_LEN;
      end
      C_WREQ: begin
        m_req_valid = 1'b1; m_req_write = 1'b1; m_req_addr = {wr_addr[ADDR_W-1:BEAT_OFF_W], {BEAT_OFF_W{1'b0}}};
      end
      default: ;
    endcase
  end
endmodule
`default_nettype wire
