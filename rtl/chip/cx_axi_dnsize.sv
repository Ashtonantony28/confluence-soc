// cx_axi_dnsize.sv: AXI4 data-width halving bridge (UDW-bit upstream master -> UDW/2-bit
// downstream), for NanoXL's 128-bit masters on the 64-bit CX-1 crossbar (ADR 0010).
// - Full-width beats (AxSIZE = log2(UDW/8)) become two downstream beats each, low half first;
//   bursts longer than MAX_UP_BEATS upstream beats are cut into several downstream bursts (an
//   AXI4 burst holds at most 256 beats), whose responses are merged (worst response wins, one B,
//   RLAST only on the last beat). Each piece stays inside the original 4 KiB-safe burst.
// - Narrower beats pass through unsplit: read data is replicated on both upstream halves and
//   write data comes from the half that carries the strobes.
// - One read and one write in flight at a time (NanoXL's DMA is throughput-bound by the SDRAM,
//   not by this bridge); full-width bursts must start UDW/8-aligned, as NanoXL's always do.
`default_nettype none
module cx_axi_dnsize #(
  parameter int AW  = 32,
  parameter int UDW = 128,
  parameter int IDW = 4,
  parameter int MAX_UP_BEATS = 128,
  localparam int DDW = UDW / 2
) (
  input  logic               clk,
  input  logic               rst_n,
  // ---- upstream (from the wide master)
  input  logic [IDW-1:0]     u_awid,
  input  logic [AW-1:0]      u_awaddr,
  input  logic [7:0]         u_awlen,
  input  logic [2:0]         u_awsize,
  input  logic [1:0]         u_awburst,
  input  logic               u_awlock,
  input  logic [3:0]         u_awcache,
  input  logic [2:0]         u_awprot,
  input  logic               u_awvalid,
  output logic               u_awready,
  input  logic [UDW-1:0]     u_wdata,
  input  logic [UDW/8-1:0]   u_wstrb,
  input  logic               u_wlast,
  input  logic               u_wvalid,
  output logic               u_wready,
  output logic [IDW-1:0]     u_bid,
  output logic [1:0]         u_bresp,
  output logic               u_bvalid,
  input  logic               u_bready,
  input  logic [IDW-1:0]     u_arid,
  input  logic [AW-1:0]      u_araddr,
  input  logic [7:0]         u_arlen,
  input  logic [2:0]         u_arsize,
  input  logic [1:0]         u_arburst,
  input  logic               u_arlock,
  input  logic [3:0]         u_arcache,
  input  logic [2:0]         u_arprot,
  input  logic               u_arvalid,
  output logic               u_arready,
  output logic [IDW-1:0]     u_rid,
  output logic [UDW-1:0]     u_rdata,
  output logic [1:0]         u_rresp,
  output logic               u_rlast,
  output logic               u_rvalid,
  input  logic               u_rready,
  // ---- downstream (to the crossbar)
  output logic [IDW-1:0]     d_awid,
  output logic [AW-1:0]      d_awaddr,
  output logic [7:0]         d_awlen,
  output logic [2:0]         d_awsize,
  output logic [1:0]         d_awburst,
  output logic               d_awlock,
  output logic [3:0]         d_awcache,
  output logic [2:0]         d_awprot,
  output logic               d_awvalid,
  input  logic               d_awready,
  output logic [DDW-1:0]     d_wdata,
  output logic [DDW/8-1:0]   d_wstrb,
  output logic               d_wlast,
  output logic               d_wvalid,
  input  logic               d_wready,
  input  logic [IDW-1:0]     d_bid,
  input  logic [1:0]         d_bresp,
  input  logic               d_bvalid,
  output logic               d_bready,
  output logic [IDW-1:0]     d_arid,
  output logic [AW-1:0]      d_araddr,
  output logic [7:0]         d_arlen,
  output logic [2:0]         d_arsize,
  output logic [1:0]         d_arburst,
  output logic               d_arlock,
  output logic [3:0]         d_arcache,
  output logic [2:0]         d_arprot,
  output logic               d_arvalid,
  input  logic               d_arready,
  input  logic [IDW-1:0]     d_rid,
  input  logic [DDW-1:0]     d_rdata,
  input  logic [1:0]         d_rresp,
  input  logic               d_rlast,
  input  logic               d_rvalid,
  output logic               d_rready
);
  localparam logic [2:0] USIZE = 3'($clog2(UDW / 8));
  localparam logic [2:0] DSIZE = 3'($clog2(DDW / 8));
  localparam int         CNTW  = 9;                       // up to 256 upstream beats
  localparam logic [AW-1:0] PIECE_BYTES = AW'(MAX_UP_BEATS * UDW / 8);

  initial if (UDW != 2 * DDW || MAX_UP_BEATS > 128) $fatal(1, "cx_axi_dnsize: bad parameters");

  function automatic logic [1:0] worst(input logic [1:0] a, input logic [1:0] b);
    return (b > a) ? b : a;                                // DECERR > SLVERR > EXOKAY > OKAY
  endfunction

  // =================================================================== read
  typedef enum logic [1:0] {R_IDLE, R_AR, R_DATA} rst_e;
  rst_e            rs;
  logic [IDW-1:0]  r_id;
  logic [AW-1:0]   r_addr;
  logic [2:0]      r_size;
  logic [1:0]      r_burst;
  logic            r_lock;
  logic [3:0]      r_cache;
  logic [2:0]      r_prot;
  logic            r_full;                                 // full-width (split) burst
  logic [CNTW-1:0] r_rem;                                  // upstream beats left (whole burst)
  logic [CNTW-1:0] r_piece;                                // upstream beats in this piece
  logic            r_half;
  logic [DDW-1:0]  r_lo;
  logic [1:0]      r_lo_resp;

  always_comb begin
    r_piece = (r_full && r_rem > CNTW'(MAX_UP_BEATS)) ? CNTW'(MAX_UP_BEATS) : r_rem;
  end

  assign u_arready = (rs == R_IDLE);
  assign d_arvalid = (rs == R_AR);
  assign d_arid    = r_id;
  assign d_araddr  = r_addr;
  assign d_arlen   = r_full ? 8'(2 * r_piece - 1) : 8'(r_rem - 1);
  assign d_arsize  = r_full ? DSIZE : r_size;
  assign d_arburst = r_burst;
  assign d_arlock  = r_lock;
  assign d_arcache = r_cache;
  assign d_arprot  = r_prot;

  // upstream R: a full beat appears with the downstream high half; narrow beats pass through
  logic r_up_beat;                                          // this downstream beat completes an upstream one
  assign r_up_beat = (rs == R_DATA) && d_rvalid && (!r_full || r_half);
  assign u_rvalid  = r_up_beat;
  assign u_rid     = r_id;
  assign u_rdata   = r_full ? {d_rdata, r_lo} : {d_rdata, d_rdata};
  assign u_rresp   = r_full ? worst(r_lo_resp, d_rresp) : d_rresp;
  assign u_rlast   = (r_rem == CNTW'(1));
  assign d_rready  = (rs == R_DATA) && (r_up_beat ? u_rready : 1'b1);

  logic unused_r;
  assign unused_r = ^{d_rid, d_rlast};

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rs <= R_IDLE; r_half <= 1'b0; r_rem <= '0; r_full <= 1'b0;
      r_id <= '0; r_addr <= '0; r_size <= '0; r_burst <= '0; r_lock <= 1'b0; r_cache <= '0;
      r_prot <= '0; r_lo <= '0; r_lo_resp <= '0;
    end else begin
      case (rs)
        R_IDLE: if (u_arvalid) begin
          rs <= R_AR; r_id <= u_arid; r_addr <= u_araddr; r_size <= u_arsize;
          r_burst <= u_arburst; r_lock <= u_arlock; r_cache <= u_arcache; r_prot <= u_arprot;
          r_full <= (u_arsize == USIZE); r_rem <= CNTW'(u_arlen) + 1'b1; r_half <= 1'b0;
        end
        R_AR: if (d_arready) begin
          rs <= R_DATA;
          r_addr <= r_addr + PIECE_BYTES;                  // next piece (full bursts only)
        end
        default: if (d_rvalid && d_rready) begin
          if (r_full && !r_half) begin
            r_half <= 1'b1; r_lo <= d_rdata; r_lo_resp <= d_rresp;
          end else begin
            r_half <= 1'b0;
            r_rem  <= r_rem - 1'b1;
            if (r_rem == CNTW'(1)) rs <= R_IDLE;
            else if (d_rlast) rs <= R_AR;                  // piece done, more to come
          end
        end
      endcase
    end
  end

  // =================================================================== write
  typedef enum logic [1:0] {W_IDLE, W_AW, W_DATA, W_RESP} wst_e;
  wst_e            ws;
  logic [IDW-1:0]  w_id;
  logic [AW-1:0]   w_addr;
  logic [2:0]      w_size;
  logic [1:0]      w_burst;
  logic            w_lock;
  logic [3:0]      w_cache;
  logic [2:0]      w_prot;
  logic            w_full, w_half, w_bdone;
  logic [CNTW-1:0] w_rem, w_piece, w_left;                 // w_left: upstream beats left in this piece
  logic [1:0]      w_resp;

  always_comb begin
    w_piece = (w_full && w_rem > CNTW'(MAX_UP_BEATS)) ? CNTW'(MAX_UP_BEATS) : w_rem;
  end

  assign u_awready = (ws == W_IDLE);
  assign d_awvalid = (ws == W_AW);
  assign d_awid    = w_id;
  assign d_awaddr  = w_addr;
  assign d_awlen   = w_full ? 8'(2 * w_piece - 1) : 8'(w_rem - 1);
  assign d_awsize  = w_full ? DSIZE : w_size;
  assign d_awburst = w_burst;
  assign d_awlock  = w_lock;
  assign d_awcache = w_cache;
  assign d_awprot  = w_prot;

  logic w_hi_sel;                                           // narrow beat: strobes in the upper half
  assign w_hi_sel = |u_wstrb[UDW/8-1:DDW/8];
  assign d_wvalid = (ws == W_DATA) && u_wvalid;
  assign d_wdata  = (w_full ? w_half : w_hi_sel) ? u_wdata[UDW-1:DDW] : u_wdata[DDW-1:0];
  assign d_wstrb  = (w_full ? w_half : w_hi_sel) ? u_wstrb[UDW/8-1:DDW/8] : u_wstrb[DDW/8-1:0];
  assign d_wlast  = (w_left == CNTW'(1)) && (!w_full || w_half);
  assign u_wready = (ws == W_DATA) && d_wready && (!w_full || w_half);
  assign d_bready = (ws == W_RESP);
  assign u_bvalid = (ws == W_RESP) && w_bdone;
  assign u_bid    = w_id;
  assign u_bresp  = w_resp;

  logic unused_w;
  assign unused_w = ^{u_wlast, d_bid};

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ws <= W_IDLE; w_half <= 1'b0; w_rem <= '0; w_left <= '0; w_full <= 1'b0; w_resp <= '0;
      w_bdone <= 1'b0; w_id <= '0; w_addr <= '0; w_size <= '0; w_burst <= '0; w_lock <= 1'b0;
      w_cache <= '0; w_prot <= '0;
    end else begin
      case (ws)
        W_IDLE: if (u_awvalid) begin
          ws <= W_AW; w_id <= u_awid; w_addr <= u_awaddr; w_size <= u_awsize;
          w_burst <= u_awburst; w_lock <= u_awlock; w_cache <= u_awcache; w_prot <= u_awprot;
          w_full <= (u_awsize == USIZE); w_rem <= CNTW'(u_awlen) + 1'b1; w_resp <= '0;
          w_half <= 1'b0; w_bdone <= 1'b0;
        end
        W_AW: if (d_awready) begin
          ws <= W_DATA; w_left <= w_piece; w_addr <= w_addr + PIECE_BYTES;
        end
        W_DATA: if (d_wvalid && d_wready) begin
          if (w_full && !w_half) w_half <= 1'b1;
          else begin
            w_half <= 1'b0;
            w_left <= w_left - 1'b1;
            w_rem  <= w_rem - 1'b1;
            if (w_left == CNTW'(1)) ws <= W_RESP;
          end
        end
        default: begin                                     // W_RESP
          if (!w_bdone && d_bvalid) begin
            w_resp <= worst(w_resp, d_bresp);
            if (w_rem == '0) w_bdone <= 1'b1;
            else ws <= W_AW;                               // next piece
          end
          if (w_bdone && u_bready) ws <= W_IDLE;
        end
      endcase
    end
  end
endmodule
`default_nettype wire
