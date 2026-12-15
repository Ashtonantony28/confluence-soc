// cx_l1_port.sv: CX-1 core <-> L1 caches adapter, one per hart (ADR 0007).
//
// Core contract (Vortex-V "M2 interface"): the core presents combinational requests (imem_addr,
// imem_addr1 for a two-wide fetch, dmem_req/we/addr/size/wdata, fencei) and takes imem_rdata*,
// dmem_rdata and the error flags at the clock edge of any cycle where `stall` is low. While
// `stall` is high the core changes no state. Hart 1 (vortex_ooo_core) has no stall input: it
// runs on a gated clock (cf_clk_gate, ADR 0006) whose enable is core_clk_en = !stall.
//
// One core cycle, as seen from here:
//   1. the I-cache looks up imem_addr (and imem_addr1 when it is in another line); the
//      D-cache reads its arrays speculatively at whatever dmem_addr shows (side-effect free);
//   2. once every fetch word is final the data request is "committed": its address can no
//      longer change, so only now may it miss, store, or touch a device. Words and results
//      are captured in registers as they arrive and held until the core takes them;
//   3. fencei (once committed) waits until the write buffer has drained to the L2, then
//      invalidates the whole I-cache;
//   4. stall drops (core_clk_en rises) for exactly one cycle with everything held stable.
// imem_req low means the core does not use port 0's fetch this cycle (hart 0 taking an interrupt,
// sleeping in WFI, walking a page table): no lookup is made, imem_addr is ignored, and a cycle
// with no fetch, no data request and no fence.i is released at once (stall stays low). The
// Vortex-V priv core takes an interrupt only after an unstalled cycle, so a port that stalled
// every request-free cycle would never let it trap (ADR 0010).
// A core whose data request does not depend on the word fetched in the same cycle (a pipelined
// core) therefore takes 2 clocks per instruction on hits; one whose does takes 3 (docs/computer/
// MEMORY.md). Addresses above 32 bits are access faults (err, no bus access).
`default_nettype none
module cx_l1_port
  import cx_mem_pkg::*;
#(
  parameter int XLEN        = 64,
  parameter int FETCH_PORTS = 1,         // 2: also serve imem_addr1 (vortex_ooo_core WIDTH=2)
  parameter int L1I_BYTES   = 8192,
  parameter int L1D_BYTES   = 8192,
  parameter int L1_WAYS     = 2,
  parameter int LINE_BYTES  = 32,
  parameter int WB_DEPTH    = 4,
  parameter int INV_TAG_BITS = 4
) (
  input  logic                    clk,
  input  logic                    rst_n,
  // ---- core side
  input  logic                    imem_req,      // port 0 fetch wanted (tie 1 if always)
  input  logic [XLEN-1:0]         imem_addr,
  output logic [31:0]             imem_rdata,
  output logic                    imem_err,
  input  logic [XLEN-1:0]         imem_addr1,
  output logic [31:0]             imem_rdata1,
  output logic                    imem_err1,
  input  logic                    dmem_req,
  input  logic                    dmem_we,
  input  logic [XLEN-1:0]         dmem_addr,
  input  logic [1:0]              dmem_size,
  input  logic [XLEN-1:0]         dmem_wdata,
  output logic [XLEN-1:0]         dmem_rdata,
  output logic                    dmem_err,
  input  logic                    fencei,
  output logic                    stall,
  output logic                    core_clk_en,
  output logic                    wb_err,        // pulse: a posted store got a bus error
  // ---- coherence: invalidate from the L2 (other hart's writes, maintenance)
  input  logic                    inv_valid,
  input  logic [PA_W-1:0]         inv_addr,
  input  logic                    inv_all,
  // ---- L2 upstream port
  output logic                    l2_req_valid,
  input  logic                    l2_req_ready,
  output l2_op_e                  l2_req_op,
  output logic [PA_W-1:0]         l2_req_addr,
  output logic [2:0]              l2_req_size,
  output logic [XLEN-1:0]         l2_req_wdata,
  output logic [XLEN/8-1:0]       l2_req_wstrb,
  output logic                    l2_req_inst,
  input  logic                    l2_resp_valid,
  input  logic [LINE_BYTES*8-1:0] l2_resp_data,
  input  logic                    l2_resp_err,
  // ---- statistics (one-cycle pulses)
  output logic                    stat_ihit,
  output logic                    stat_imiss,
  output logic                    stat_dhit,
  output logic                    stat_dmiss
);
  localparam int IBYTES    = 4;

  initial if (FETCH_PORTS != 1 && FETCH_PORTS != 2) $fatal(1, "cx_l1_port: FETCH_PORTS must be 1 or 2");

  // ---- per-core-cycle capture registers ----
  logic            i_have0, i_have1, d_have, f_done;
  logic [31:0]     ir0, ir1;
  logic            ie0, ie1, de;
  logic [XLEN-1:0] dr;

  // ---- I-cache ----
  logic             ic_valid, ic_done, ic_nxt_ok, ic_err, ic_flush;
  logic [PA_W-1:0]  ic_addr;
  logic [31:0]      ic_rdata, ic_rdata_nxt;
  logic             icm_valid, icm_ready, icm_resp;
  l2_op_e           icm_op;
  logic [PA_W-1:0]  icm_addr;
  logic [2:0]       icm_size;

  logic bad0, bad1, two, sel1;
  assign bad0 = (imem_addr[XLEN-1:PA_W] != '0);
  assign bad1 = (imem_addr1[XLEN-1:PA_W] != '0);
  assign two  = (FETCH_PORTS == 2);
  assign sel1 = two && i_have0;                       // port 0 is in: look up port 1
  assign ic_addr  = sel1 ? imem_addr1[PA_W-1:0] : imem_addr[PA_W-1:0];
  assign ic_valid = !i_have0 ? (imem_req && !bad0) : (two && !i_have1 && !bad1);

  cx_l1i #(.SIZE_BYTES(L1I_BYTES), .WAYS(L1_WAYS), .LINE_BYTES(LINE_BYTES), .BEAT_BYTES(XLEN/8)) u_l1i (
    .clk(clk), .rst_n(rst_n),
    .c_valid(ic_valid), .c_addr(ic_addr), .c_done(ic_done), .c_rdata(ic_rdata),
    .c_rdata_nxt(ic_rdata_nxt), .c_nxt_ok(ic_nxt_ok), .c_err(ic_err), .flush(ic_flush),
    .m_req_valid(icm_valid), .m_req_ready(icm_ready), .m_req_op(icm_op), .m_req_addr(icm_addr),
    .m_req_size(icm_size), .m_resp_valid(icm_resp), .m_resp_data(l2_resp_data),
    .m_resp_err(l2_resp_err), .stat_hit(stat_ihit), .stat_miss(stat_imiss));

  // fetch words that become final in this cycle
  logic now0, now1, nxt_used, fin_i;
  assign now0     = !i_have0 && (!imem_req || bad0 || ic_done);
  // port 1 rides along with port 0 when it is the next word of the same line
  assign nxt_used = two && now0 && imem_req && !bad0 && !ic_err && ic_nxt_ok
                 && (imem_addr1 == imem_addr + XLEN'(IBYTES));
  assign now1     = two && !i_have1 && (nxt_used || (i_have0 && (bad1 || ic_done)));
  assign fin_i    = (i_have0 || now0) && (!two || i_have1 || now1);

  always_comb begin
    imem_rdata  = i_have0 ? ir0 : ((bad0 || !imem_req) ? '0 : ic_rdata);
    imem_err    = i_have0 ? ie0 : (imem_req && (bad0 || ic_err));
    imem_rdata1 = '0; imem_err1 = 1'b0;
    if (two) begin
      if (i_have1)       begin imem_rdata1 = ir1;          imem_err1 = ie1; end
      else if (nxt_used) begin imem_rdata1 = ic_rdata_nxt; imem_err1 = 1'b0; end
      else if (bad1)     begin imem_rdata1 = '0;           imem_err1 = 1'b1; end
      else               begin imem_rdata1 = ic_rdata;     imem_err1 = ic_err; end
    end
  end

  // ---- D-cache ----
  logic             dc_valid, dc_done, dc_err, dc_wb_empty;
  logic [XLEN-1:0]  dc_rdata;
  logic             dcm_valid, dcm_ready, dcm_resp;
  l2_op_e           dcm_op;
  logic [PA_W-1:0]  dcm_addr;
  logic [2:0]       dcm_size;
  logic [XLEN-1:0]  dcm_wdata;
  logic [XLEN/8-1:0] dcm_wstrb;
  logic dbad, commit;
  assign dbad     = (dmem_addr[XLEN-1:PA_W] != '0);
`ifdef MUTANT_CX_EARLY_COMMIT
  assign commit   = 1'b1;                    // mutant: act on requests before the fetch is final
`else
  assign commit   = fin_i;
`endif
  assign dc_valid = dmem_req && !d_have && !dbad;

  cx_l1d #(.SIZE_BYTES(L1D_BYTES), .WAYS(L1_WAYS), .LINE_BYTES(LINE_BYTES), .WB_DEPTH(WB_DEPTH),
           .INV_TAG_BITS(INV_TAG_BITS), .XLEN(XLEN)) u_l1d (
    .clk(clk), .rst_n(rst_n),
    .c_valid(dc_valid), .c_commit(commit), .c_we(dmem_we), .c_addr(dmem_addr[PA_W-1:0]),
    .c_size(dmem_size), .c_wdata(dmem_wdata), .c_done(dc_done), .c_rdata(dc_rdata), .c_err(dc_err),
    .wb_empty(dc_wb_empty), .wb_err(wb_err), .inv_valid(inv_valid), .inv_addr(inv_addr),
    .inv_all(inv_all),
    .m_req_valid(dcm_valid), .m_req_ready(dcm_ready), .m_req_op(dcm_op), .m_req_addr(dcm_addr),
    .m_req_size(dcm_size), .m_req_wdata(dcm_wdata), .m_req_wstrb(dcm_wstrb),
    .m_resp_valid(dcm_resp), .m_resp_data(l2_resp_data), .m_resp_err(l2_resp_err),
    .stat_hit(stat_dhit), .stat_miss(stat_dmiss));

  logic nowd, fin_d;
  assign nowd  = !d_have && dmem_req && commit && (dbad || dc_done);
  assign fin_d = !dmem_req || d_have || nowd;
  always_comb begin
    dmem_rdata = d_have ? dr : (dbad ? '0 : dc_rdata);
    dmem_err   = d_have ? de : (dbad || dc_err);
  end

  // ---- fence.i: drain the write buffer into the L2, then drop every I-cache line ----
  logic fin_f;
  assign ic_flush = fencei && commit && !f_done && dc_wb_empty;
  assign fin_f    = !fencei || f_done || ic_flush;

  // ---- release ----
  logic release_now;
  assign release_now = fin_i && fin_d && fin_f;
  assign stall       = !release_now;
  assign core_clk_en = release_now;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      i_have0 <= 1'b0; i_have1 <= 1'b0; d_have <= 1'b0; f_done <= 1'b0;
      ir0 <= '0; ir1 <= '0; ie0 <= 1'b0; ie1 <= 1'b0; dr <= '0; de <= 1'b0;
    end else if (release_now) begin
      i_have0 <= 1'b0; i_have1 <= 1'b0; d_have <= 1'b0; f_done <= 1'b0;
    end else begin
      if (now0) begin i_have0 <= 1'b1; ir0 <= imem_rdata; ie0 <= imem_err; end
      if (now1) begin i_have1 <= 1'b1; ir1 <= imem_rdata1; ie1 <= imem_err1; end
      if (nowd) begin d_have <= 1'b1; dr <= dmem_rdata; de <= dmem_err; end
      if (ic_flush) f_done <= 1'b1;
    end
  end

  // ---- one L2 port shared by the two caches: round robin, one request outstanding ----
  logic       busy, owner_d;
  logic [1:0] arb_req, arb_gnt;
  assign arb_req = {dcm_valid, icm_valid} & {2{!busy}};
  cf_rr_arb #(.N(2)) u_arb (
    .clk(clk), .rst_n(rst_n), .req(arb_req),
    .hold(l2_req_valid && !l2_req_ready), .advance(l2_req_valid && l2_req_ready), .gnt(arb_gnt));

  assign l2_req_valid = |arb_gnt;
  assign l2_req_inst  = arb_gnt[0];
  assign l2_req_op    = arb_gnt[1] ? dcm_op    : icm_op;
  assign l2_req_addr  = arb_gnt[1] ? dcm_addr  : icm_addr;
  assign l2_req_size  = arb_gnt[1] ? dcm_size  : icm_size;
  assign l2_req_wdata = dcm_wdata;
  assign l2_req_wstrb = arb_gnt[1] ? dcm_wstrb : '0;
  assign icm_ready    = arb_gnt[0] && l2_req_ready;
  assign dcm_ready    = arb_gnt[1] && l2_req_ready;
  assign icm_resp     = l2_resp_valid && busy && !owner_d;
  assign dcm_resp     = l2_resp_valid && busy &&  owner_d;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      busy <= 1'b0; owner_d <= 1'b0;
    end else begin
      if (l2_req_valid && l2_req_ready) begin busy <= 1'b1; owner_d <= arb_gnt[1]; end
      else if (l2_resp_valid) busy <= 1'b0;
    end
  end

endmodule
`default_nettype wire
