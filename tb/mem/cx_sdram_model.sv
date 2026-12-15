// cx_sdram_model.sv: behavioural 32-bit SDR SDRAM for simulation (two IS42S16320D side by side;
// vendor models are licensed, so this one is written from the datasheet, Rev. B 05/12/2015).
// It stores data and checks, at every clock:
//   - power-up: nothing but NOP for T_INIT, then PRECHARGE ALL, >= INIT_REFRESHES AUTO REFRESH,
//     LOAD MODE REGISTER before any ACTIVE/READ/WRITE; CKE high throughout;
//   - command legality: ACTIVE to an idle bank, READ/WRITE to an active bank, REFRESH and MODE
//     with every bank idle, burst length 1 and no auto-precharge (what cx_sdram_ctrl uses);
//   - timing: tRCD, tRP, tRC, tRAS (min and max), tRRD, tDPL, tMRD, tRFC (= tRC);
//   - refresh deadline: one AUTO REFRESH per tREFI = 64 ms / 8192 on average, at most
//     MAX_POSTPONE behind (JEDEC allows 8);
//   - DQ contention (controller and device both driving).
// Every violation prints "SDRAM-VIOL" and increments viol_count; the testbench fails on any.
// Read data appears CAS-latency clocks after the READ (mode register CL), for one clock.
// bd_* is a backdoor for test setup and checks (word address = {bank,row,col}); bd_rdata is
// combinational and a write happens on each rising edge of bd_we, both without a clock.
`default_nettype none
module cx_sdram_model #(
  parameter int ROW_W = 13,
  parameter int COL_W = 10,
  parameter int BANK_W = 2,
  parameter longint CLK_PS   = 40_000,
  parameter longint T_RCD_PS = 15_000,
  parameter longint T_RP_PS  = 15_000,
  parameter longint T_RC_PS  = 60_000,
  parameter longint T_RAS_PS = 37_000,
  parameter longint T_RAS_MAX_PS = 64'd100_000_000,
  parameter longint T_RRD_PS = 14_000,
  parameter longint T_DPL_PS = 14_000,
  parameter longint T_MRD_PS = 14_000,
  parameter longint T_DPL_MIN_CK = 2,
  parameter longint T_MRD_MIN_CK = 2,
  parameter longint T_REF_PS = 64'd64_000_000_000,
  parameter longint REF_ROWS = 8192,
  parameter longint T_INIT_PS = 64'd100_000_000,
  parameter int INIT_REFRESHES = 2,
  parameter longint MAX_POSTPONE = 8,
  localparam int NBANK = 1 << BANK_W,
  localparam int WA_W = BANK_W + ROW_W + COL_W
) (
  input  logic              clk,
  input  logic              pwr_ok,    // board: CS# pulled high until the controller is out of reset
  input  logic              cke,
  input  logic              cs_n,
  input  logic              ras_n,
  input  logic              cas_n,
  input  logic              we_n,
  input  logic [BANK_W-1:0] ba,
  input  logic [ROW_W-1:0]  a,
  input  logic [3:0]        dqm,
  input  logic [31:0]       dq_i,      // from the controller
  input  logic              dq_i_oe,   // controller drives DQ
  output logic [31:0]       dq_o,
  output logic              dq_oe,
  output int unsigned       viol_count,
  output int unsigned       ref_count,
  output int unsigned       rd_count,
  output int unsigned       wr_count,
  output logic              mode_set,
  // backdoor
  input  logic              bd_we,
  input  logic [WA_W-1:0]   bd_addr,
  input  logic [31:0]       bd_wdata,
  output logic [31:0]       bd_rdata
);
  function automatic longint ck(input longint ps, input longint min_ck);
    longint c;
    c = (ps + CLK_PS - 1) / CLK_PS;
    return (c < min_ck) ? min_ck : c;
  endfunction
  localparam longint TRCD = ck(T_RCD_PS, 1), TRP = ck(T_RP_PS, 1), TRC = ck(T_RC_PS, 1),
                     TRAS = ck(T_RAS_PS, 1), TRRD = ck(T_RRD_PS, 1),
                     TDPL = ck(T_DPL_PS, T_DPL_MIN_CK), TMRD = ck(T_MRD_PS, T_MRD_MIN_CK),
                     TRASMAX = T_RAS_MAX_PS / CLK_PS, TINIT = ck(T_INIT_PS, 1),
                     TREFI = T_REF_PS / REF_ROWS / CLK_PS;
  localparam longint NEVER = -64'sd1000000;

  logic [31:0] mem [bit [WA_W-1:0]];

  longint cyc;
  logic             act   [NBANK];
  logic [ROW_W-1:0] arow  [NBANK];
  longint           t_act [NBANK], t_pre [NBANK], t_wr [NBANK];
  longint           t_act_any, t_ref, t_mrs, debt, next_refi;
  int               init_refs;
  logic             pre_all_done;
  int               cl;
  logic [31:0]      rp_d [4];
  logic             rp_v [4];

  assign bd_rdata = mem.exists(bd_addr) ? mem[bd_addr] : 32'h0;
  always_comb begin
    dq_o  = rp_d[cl - 1];
    dq_oe = rp_v[cl - 1];
  end

  initial begin
    cyc = 0; t_act_any = NEVER; t_ref = NEVER; t_mrs = NEVER; debt = 0; next_refi = 0;
    init_refs = 0; pre_all_done = 1'b0; mode_set = 1'b0; cl = 2;
    viol_count = 0; ref_count = 0; rd_count = 0; wr_count = 0;
    for (int b = 0; b < NBANK; b++) begin
      act[b] = 1'b0; arow[b] = '0; t_act[b] = NEVER; t_pre[b] = NEVER; t_wr[b] = NEVER;
    end
    for (int i = 0; i < 4; i++) begin rp_v[i] = 1'b0; rp_d[i] = '0; end
  end

  task automatic viol(input string what);
    $display("SDRAM-VIOL @%0d (clk %0d): %s", $time, cyc, what);
    viol_count++;
  endtask

  // command decode
  typedef enum logic [3:0] {
    C_NOP = 4'b0111, C_ACT = 4'b0011, C_RD = 4'b0101, C_WR = 4'b0100,
    C_PRE = 4'b0010, C_REF = 4'b0001, C_MRS = 4'b0000, C_BST = 4'b0110
  } c_e;

  // backdoor write: one word per rising edge of bd_we (no clock needed, so the testbench can
  // load or inspect memory between two clock edges)
  /* verilator lint_off BLKSEQ */
  always @(posedge bd_we) mem[bd_addr] = bd_wdata;
  /* verilator lint_on BLKSEQ */

  logic [WA_W-1:0] waddr;
  // Testbench process: the store and the refresh debt use blocking updates (only this process
  // reads them); everything the controller can see (DQ) is updated with nonblocking ones.
  /* verilator lint_off BLKSEQ */
  always @(posedge clk) begin
    c_e c;
    c = (cs_n || !pwr_ok) ? C_NOP : c_e'({1'b0, ras_n, cas_n, we_n});
    if (pwr_ok) cyc <= cyc + 1;   // the power-up wait counts from here
    // read pipe
    rp_v[0] <= 1'b0;
    for (int i = 1; i < 4; i++) begin rp_v[i] <= rp_v[i-1]; rp_d[i] <= rp_d[i-1]; end

    if (pwr_ok && !cke) viol("CKE low (power-down / self refresh not supported)");
    if (dq_i_oe && dq_oe) viol("DQ contention: controller and SDRAM both drive");
    for (int b = 0; b < NBANK; b++)
      if (act[b] && cyc - t_act[b] > TRASMAX) viol($sformatf("bank %0d open longer than tRAS max", b));
    // refresh deadline (from the mode register write on)
    if (mode_set && cyc >= next_refi) begin
      debt = debt + 1;
      next_refi = next_refi + TREFI;
      if (debt > MAX_POSTPONE) viol($sformatf("refresh deadline missed: %0d refreshes owed", debt));
    end

    if (c != C_NOP) begin
      if (cyc < TINIT) viol($sformatf("command %s during the power-up wait", c.name()));
      if (cyc - t_mrs < TMRD) viol("tMRD: command too soon after LOAD MODE REGISTER");
      if (cyc - t_ref < TRC)  viol("tRFC: command too soon after AUTO REFRESH");
      unique case (c)
        C_ACT: begin
          if (!mode_set) viol("ACTIVE before the mode register is programmed");
          if (act[ba]) viol($sformatf("ACTIVE to active bank %0d", ba));
          if (cyc - t_pre[ba] < TRP) viol("tRP: ACTIVE too soon after PRECHARGE");
          if (cyc - t_act[ba] < TRC) viol("tRC: ACTIVE too soon after ACTIVE (same bank)");
          if (cyc - t_act_any < TRRD) viol("tRRD: ACTIVE too soon after ACTIVE");
          act[ba] <= 1'b1; arow[ba] <= a; t_act[ba] <= cyc; t_act_any <= cyc;
        end
        C_RD, C_WR: begin
          waddr = {ba, arow[ba], a[COL_W-1:0]};
          if (!act[ba]) viol($sformatf("%s to idle bank %0d", c.name(), ba));
          if (cyc - t_act[ba] < TRCD) viol($sformatf("tRCD: %s too soon after ACTIVE", c.name()));
          if (a[10]) viol("auto-precharge not supported by this model");
          if (c == C_WR) begin
            logic [31:0] old;
            if (!dq_i_oe) viol("WRITE without the controller driving DQ");
            old = mem.exists(waddr) ? mem[waddr] : 32'h0;
            for (int bb = 0; bb < 4; bb++) if (!dqm[bb]) old[8*bb +: 8] = dq_i[8*bb +: 8];
            mem[waddr] = old;
            t_wr[ba] <= cyc;
            wr_count <= wr_count + 1;
          end else begin
            rp_v[0] <= 1'b1;
            rp_d[0] <= mem.exists(waddr) ? mem[waddr] : 32'h0;
            rd_count <= rd_count + 1;
          end
        end
        C_PRE: begin
          for (int b = 0; b < NBANK; b++)
            if (a[10] || b == int'(ba)) begin
              if (act[b] && cyc - t_act[b] < TRAS) viol($sformatf("tRAS: PRECHARGE bank %0d too soon", b));
              if (act[b] && cyc - t_wr[b] < TDPL)  viol($sformatf("tDPL: PRECHARGE bank %0d too soon after WRITE", b));
              act[b] <= 1'b0; t_pre[b] <= cyc;
            end
          if (a[10]) pre_all_done <= 1'b1;
        end
        C_REF: begin
          for (int b = 0; b < NBANK; b++) begin
            if (act[b]) viol($sformatf("AUTO REFRESH with bank %0d active", b));
            if (cyc - t_pre[b] < TRP) viol("tRP: AUTO REFRESH too soon after PRECHARGE");
          end
          if (!pre_all_done) viol("AUTO REFRESH before the power-up PRECHARGE ALL");
          if (cyc - t_ref < TRC) viol("tRC: AUTO REFRESH too soon after AUTO REFRESH");
          t_ref <= cyc;
          if (!mode_set) init_refs <= init_refs + 1;
          else begin
            ref_count <= ref_count + 1;
            debt = debt - 1;
            if (debt < -MAX_POSTPONE) debt = -MAX_POSTPONE;
          end
        end
        C_MRS: begin
          for (int b = 0; b < NBANK; b++) if (act[b]) viol("LOAD MODE REGISTER with a bank active");
          if (init_refs < INIT_REFRESHES) viol("LOAD MODE REGISTER before the power-up refreshes");
          if (a[2:0] != 3'b000) viol("burst length other than 1 not supported by this model");
          if (a[6:4] != 3'd2 && a[6:4] != 3'd3) viol("CAS latency must be 2 or 3");
          cl <= int'(a[6:4]);
          if (!mode_set) next_refi = cyc + TREFI;
          mode_set <= 1'b1;
          t_mrs <= cyc;
        end
        default: viol($sformatf("unsupported command %b", c));
      endcase
    end
  end
  /* verilator lint_on BLKSEQ */
endmodule
`default_nettype wire
