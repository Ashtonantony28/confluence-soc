// prism_mem_arb.sv: Prism's single AXI4 master (ADR 0009). N requesters (the cores' I$/D$/LSU
// ports and the command processor) share it round-robin, one transaction at a time:
// a read burst (I$/D$ line refill, ring fetch, atomic read) or a single-beat write (write-through
// store, atomic write, FENCE write). One transaction in flight keeps ordering trivial: a store's B
// response arrives before the core continues, so when every core is idle every store is in memory
// (what LAUNCH and FENCE ordering need, COMMANDS.md).
//
// Atomics: a request with `lock` keeps the grant on its requester after it completes OK, until that
// requester's next transaction (the atomic write) completes, so ATOMADD's read-modify-write is
// indivisible with respect to every other GPU requester. This is atomic at the GPU's memory port;
// other AXI masters (CPU) must not write the location meanwhile (SPEC sec. 5.3 ownership rule).
`default_nettype none
module prism_mem_arb
  import prism_pkg::*;
#(
  parameter int N    = 5,
  parameter int ID_W = 4
) (
  input  logic                  clk,
  input  logic                  rst_n,
  // requesters
  input  logic [N-1:0]          req_valid,
  output logic [N-1:0]          req_ready,
  input  logic [N-1:0]          req_write,
  input  logic [N-1:0]          req_lock,
  input  logic [ADDR_W-1:0]     req_addr  [N],
  input  logic [LEN_W-1:0]      req_len   [N],
  input  logic [BEAT_W-1:0]     req_wdata [N],
  input  logic [BEAT_BYTES-1:0] req_wstrb [N],
  output logic [N-1:0]          resp_valid,
  output logic [BEAT_W-1:0]     resp_data,
  output logic                  resp_last,
  output logic                  resp_err,
  output logic                  idle,
  // AXI4 master
  output logic [ID_W-1:0]       m_axi_awid,
  output logic [ADDR_W-1:0]     m_axi_awaddr,
  output logic [7:0]            m_axi_awlen,
  output logic [2:0]            m_axi_awsize,
  output logic [1:0]            m_axi_awburst,
  output logic                  m_axi_awlock,
  output logic [3:0]            m_axi_awcache,
  output logic [2:0]            m_axi_awprot,
  output logic [3:0]            m_axi_awqos,
  output logic                  m_axi_awvalid,
  input  logic                  m_axi_awready,
  output logic [BEAT_W-1:0]     m_axi_wdata,
  output logic [BEAT_BYTES-1:0] m_axi_wstrb,
  output logic                  m_axi_wlast,
  output logic                  m_axi_wvalid,
  input  logic                  m_axi_wready,
  input  logic [ID_W-1:0]       m_axi_bid,
  input  logic [1:0]            m_axi_bresp,
  input  logic                  m_axi_bvalid,
  output logic                  m_axi_bready,
  output logic [ID_W-1:0]       m_axi_arid,
  output logic [ADDR_W-1:0]     m_axi_araddr,
  output logic [7:0]            m_axi_arlen,
  output logic [2:0]            m_axi_arsize,
  output logic [1:0]            m_axi_arburst,
  output logic                  m_axi_arlock,
  output logic [3:0]            m_axi_arcache,
  output logic [2:0]            m_axi_arprot,
  output logic [3:0]            m_axi_arqos,
  output logic                  m_axi_arvalid,
  input  logic                  m_axi_arready,
  input  logic [ID_W-1:0]       m_axi_rid,
  input  logic [BEAT_W-1:0]     m_axi_rdata,
  input  logic [1:0]            m_axi_rresp,
  input  logic                  m_axi_rlast,
  input  logic                  m_axi_rvalid,
  output logic                  m_axi_rready
);
  localparam int IW = (N > 1) ? $clog2(N) : 1;
  localparam logic [ID_W-1:0] GPU_ID = '0;

  typedef enum logic [2:0] {A_IDLE, A_AR, A_R, A_AW, A_B} astate_e;
  astate_e st;

  logic [IW-1:0]         own, last, pick;
  logic                  pick_ok;
  logic                  locked;
  logic                  lock_q;           // current transaction asked for the lock
  logic                  aw_done, w_done;
  logic [ADDR_W-1:0]     a_q;
  logic [LEN_W-1:0]      len_q;
  logic [BEAT_W-1:0]     wd_q;
  logic [BEAT_BYTES-1:0] ws_q;

  always_comb begin
    pick_ok = 1'b0;
    pick    = '0;
    if (locked) begin
      pick_ok = req_valid[own];
      pick    = own;
    end else begin
      for (int k = 1; k <= N; k++) begin
        if (!pick_ok && req_valid[(int'(last) + k) % N]) begin
          pick_ok = 1'b1;
          pick    = IW'((int'(last) + k) % N);
        end
      end
    end
  end

  always_comb begin
    req_ready = '0;
    if (st == A_IDLE && pick_ok) req_ready[pick] = 1'b1;
  end

  logic r_beat, b_beat;
  assign r_beat = (st == A_R) && m_axi_rvalid;
  assign b_beat = (st == A_B) && m_axi_bvalid;
  always_comb begin
    resp_valid = '0;
    if (r_beat || b_beat) resp_valid[own] = 1'b1;
  end
  assign resp_data = m_axi_rdata;
  assign resp_last = b_beat ? 1'b1 : m_axi_rlast;
  assign resp_err  = b_beat ? (m_axi_bresp != AXI_RESP_OKAY) : (m_axi_rresp != AXI_RESP_OKAY);
  assign idle      = (st == A_IDLE) && !locked;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= A_IDLE; own <= '0; last <= IW'(N - 1); locked <= 1'b0; lock_q <= 1'b0;
      aw_done <= 1'b0; w_done <= 1'b0; a_q <= '0; len_q <= '0; wd_q <= '0; ws_q <= '0;
    end else begin
      unique case (st)
        A_IDLE: if (pick_ok) begin
          own <= pick; last <= pick;
          a_q <= req_addr[pick]; len_q <= req_write[pick] ? '0 : req_len[pick];
          wd_q <= req_wdata[pick]; ws_q <= req_wstrb[pick];
          lock_q <= req_lock[pick];
          aw_done <= 1'b0; w_done <= 1'b0;
          st <= req_write[pick] ? A_AW : A_AR;
        end
        A_AR: if (m_axi_arready) st <= A_R;
        A_R: if (m_axi_rvalid && m_axi_rlast) begin
          st <= A_IDLE;
          locked <= lock_q && (m_axi_rresp == AXI_RESP_OKAY);
        end
        A_AW: begin
          if (m_axi_awready) aw_done <= 1'b1;
          if (m_axi_wready)  w_done  <= 1'b1;
          if ((aw_done || m_axi_awready) && (w_done || m_axi_wready)) st <= A_B;
        end
        A_B: if (m_axi_bvalid) begin
          st <= A_IDLE;
          locked <= lock_q && (m_axi_bresp == AXI_RESP_OKAY);
        end
        default: st <= A_IDLE;
      endcase
    end
  end

  // AXI channel drive
  assign m_axi_awid    = GPU_ID;
  assign m_axi_awaddr  = a_q;
  assign m_axi_awlen   = '0;
  assign m_axi_awsize  = AXI_SIZE_BEAT;
  assign m_axi_awburst = AXI_BURST_INCR;
  assign m_axi_awlock  = 1'b0;
  assign m_axi_awcache = AXI_CACHE_NC;
  assign m_axi_awprot  = AXI_PROT_DATA;
  assign m_axi_awqos   = '0;
  assign m_axi_awvalid = (st == A_AW) && !aw_done;
  assign m_axi_wdata   = wd_q;
  assign m_axi_wstrb   = ws_q;
  assign m_axi_wlast   = 1'b1;
  assign m_axi_wvalid  = (st == A_AW) && !w_done;
  assign m_axi_bready  = (st == A_B);
  assign m_axi_arid    = GPU_ID;
  assign m_axi_araddr  = a_q;
  assign m_axi_arlen   = len_q;
  assign m_axi_arsize  = AXI_SIZE_BEAT;
  assign m_axi_arburst = AXI_BURST_INCR;
  assign m_axi_arlock  = 1'b0;
  assign m_axi_arcache = AXI_CACHE_NC;
  assign m_axi_arprot  = AXI_PROT_DATA;
  assign m_axi_arqos   = '0;
  assign m_axi_arvalid = (st == A_AR);
  assign m_axi_rready  = (st == A_R);

  logic unused_ids;
  assign unused_ids = ^{m_axi_bid, m_axi_rid};
endmodule
`default_nettype wire
