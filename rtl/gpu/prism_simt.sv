// prism_simt.sv: one warp's SIMT reconvergence stack and scheduling state (Prism ISA v1 sec.
// "Divergence"): entries {pc, rpc, mask}, the pending SYNC target, the barrier flag and `done`.
// The algorithm is tiny-gpu-extended's ADR-011 / ADR-015 stack (simt_stack.sv there) plus the
// Prism change of ADR P-0002 (a divergent branch whose reconvergence PC equals the top entry's
// reuses that entry, so loops that shed lanes do not grow the stack).
//
// The core commits one instruction per call (`commit` + `cmd`); the cycle after any commit the
// stack pops, combinationally and all at once, every non-bottom top entry with pc == rpc (the
// model's "pop while" loop). The core never reads the top in that cycle (it is the warp-select
// cycle), so the pop costs no issue slot. Overflow (more than DEPTH entries above the bottom) is
// detected by the core before it commits (fault cause 4), using `depth` and `top_rpc`.
`default_nettype none
module prism_simt
  import prism_pkg::*;
#(
  parameter int LANES = 4,
  parameter int DEPTH = 16,
  parameter int PC_W  = 16
) (
  input  logic              clk,
  input  logic              rst_n,
  input  logic              init,
  input  logic [PC_W-1:0]   init_pc,
  input  logic [LANES-1:0]  init_mask,
  input  logic              commit,
  input  simt_cmd_e         cmd,
  input  logic [PC_W-1:0]   target,      // JMP/branch target, SYNC target
  input  logic [LANES-1:0]  taken,       // SC_DIV: lanes that branch
  input  logic              bar_clr,
  output logic [PC_W-1:0]   top_pc,
  output logic [PC_W-1:0]   top_rpc,
  output logic [LANES-1:0]  top_mask,
  output logic [$clog2(DEPTH+2)-1:0] depth,   // entries in use (1 .. DEPTH+1)
  output logic              sync_v,
  output logic [PC_W-1:0]   sync_pc,
  output logic              bar,
  output logic              done
);
  localparam int N  = DEPTH + 1;
  localparam int SW = $clog2(DEPTH + 2);

  logic [PC_W-1:0]  e_pc   [N];
  logic [PC_W-1:0]  e_rpc  [N];
  logic [LANES-1:0] e_mask [N];
  logic [SW-1:0]    sp;                      // number of entries

  logic [SW-1:0] top;
  assign top      = sp - 1'b1;
  assign top_pc   = e_pc[top];
  assign top_rpc  = e_rpc[top];
  assign top_mask = e_mask[top];
  assign depth    = sp;

  logic [PC_W-1:0] pc1;
  assign pc1 = top_pc + 1'b1;

  // reuse of the top entry (ADR P-0002): only above the bottom (whose rpc is "none")
  logic reuse;
  assign reuse = (sp > SW'(1)) && (top_rpc == sync_pc);

  // combinational multi-pop
  logic [SW-1:0] pop_sp;
  logic          popping;
  always_comb begin
    pop_sp  = sp;
    popping = 1'b1;
    for (int k = N - 1; k >= 1; k--) begin
      if (popping && int'(pop_sp) == k + 1) begin
        if (e_pc[k] == e_rpc[k]) pop_sp = SW'(k);
        else popping = 1'b0;
      end
    end
  end

  // RET: remove the active lanes from every entry, drop empty entries (order kept)
  logic [PC_W-1:0]  r_pc   [N];
  logic [PC_W-1:0]  r_rpc  [N];
  logic [LANES-1:0] r_mask [N];
  logic [SW-1:0]    r_sp;
  always_comb begin
    r_sp = '0;
    for (int k = 0; k < N; k++) begin
      r_pc[k] = '0; r_rpc[k] = '0; r_mask[k] = '0;
    end
    for (int k = 0; k < N; k++) begin
      if (SW'(k) < sp && (e_mask[k] & ~top_mask) != '0) begin
        r_pc[r_sp]   = e_pc[k];
        r_rpc[r_sp]  = e_rpc[k];
        r_mask[r_sp] = e_mask[k] & ~top_mask;
        r_sp = r_sp + 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sp <= SW'(1); sync_v <= 1'b0; sync_pc <= '0; bar <= 1'b0; done <= 1'b1;
      for (int k = 0; k < N; k++) begin
        e_pc[k] <= '0; e_rpc[k] <= '0; e_mask[k] <= '0;
      end
    end else if (init) begin
      sp <= SW'(1); sync_v <= 1'b0; sync_pc <= '0; bar <= 1'b0; done <= (init_mask == '0);
      e_pc[0] <= init_pc; e_rpc[0] <= '0; e_mask[0] <= init_mask;
    end else if (commit) begin
      unique case (cmd)
        SC_NEXT: e_pc[top] <= pc1;
        SC_JUMP: e_pc[top] <= target;
        SC_SYNC: begin e_pc[top] <= pc1; sync_pc <= target; sync_v <= 1'b1; end
        SC_BAR:  begin e_pc[top] <= pc1; bar <= 1'b1; end
        SC_DIV: begin
          sync_v <= 1'b0;
          if (reuse) begin
            e_pc[top] <= pc1; e_rpc[top] <= sync_pc; e_mask[top] <= top_mask & ~taken;
            e_pc[sp] <= target; e_rpc[sp] <= sync_pc; e_mask[sp] <= taken;
            sp <= sp + 1'b1;
          end else begin
            e_pc[top] <= sync_pc;
            e_pc[sp] <= pc1; e_rpc[sp] <= sync_pc; e_mask[sp] <= top_mask & ~taken;
            e_pc[sp + 1'b1] <= target; e_rpc[sp + 1'b1] <= sync_pc; e_mask[sp + 1'b1] <= taken;
            sp <= sp + SW'(2);
          end
        end
        SC_RET: begin
          for (int k = 0; k < N; k++) begin
            e_pc[k] <= r_pc[k]; e_rpc[k] <= r_rpc[k]; e_mask[k] <= r_mask[k];
          end
          if (r_sp == '0) begin
            done <= 1'b1; bar <= 1'b0; sp <= SW'(1);
          end else begin
            sp <= r_sp;
          end
        end
        default: ;
      endcase
    end else begin
      if (bar_clr) bar <= 1'b0;
      if (!done) sp <= pop_sp;
    end
  end
endmodule
`default_nettype wire
