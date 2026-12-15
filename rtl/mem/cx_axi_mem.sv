// cx_axi_mem.sv: AXI4 slave in front of one synchronous on-chip memory (CX-1 on-chip SRAM and
// boot ROM, ADR 0007). One burst at a time, reads and writes alternate; INCR, FIXED and WRAP
// bursts, narrow sizes, byte strobes. A read beat takes two clocks (synchronous array read,
// then the beat is offered and held until RREADY); a write beat one clock. The window is
// BYTES long from BASE and aliased modulo BYTES (the crossbar decodes the window). ROM=1: initialised from
// INIT_FILE, every write is accepted and answered SLVERR without changing the contents.
`default_nettype none
module cx_axi_mem #(
  parameter int    AW        = 32,
  parameter int    DW        = 64,
  parameter int    IDW       = 6,
  parameter int    BYTES     = 65536,
  parameter logic [AW-1:0] BASE = '0,  // window base: byte BASE is array byte 0
  parameter bit    ROM       = 1'b0,
  parameter string INIT_FILE = ""
) (
  input  logic            clk,
  input  logic            rst_n,
  input  logic [IDW-1:0]  s_awid,
  input  logic [AW-1:0]   s_awaddr,
  input  logic [7:0]      s_awlen,
  input  logic [2:0]      s_awsize,
  input  logic [1:0]      s_awburst,
  input  logic            s_awvalid,
  output logic            s_awready,
  input  logic [DW-1:0]   s_wdata,
  input  logic [DW/8-1:0] s_wstrb,
  input  logic            s_wlast,
  input  logic            s_wvalid,
  output logic            s_wready,
  output logic [IDW-1:0]  s_bid,
  output logic [1:0]      s_bresp,
  output logic            s_bvalid,
  input  logic            s_bready,
  input  logic [IDW-1:0]  s_arid,
  input  logic [AW-1:0]   s_araddr,
  input  logic [7:0]      s_arlen,
  input  logic [2:0]      s_arsize,
  input  logic [1:0]      s_arburst,
  input  logic            s_arvalid,
  output logic            s_arready,
  output logic [IDW-1:0]  s_rid,
  output logic [DW-1:0]   s_rdata,
  output logic [1:0]      s_rresp,
  output logic            s_rlast,
  output logic            s_rvalid,
  input  logic            s_rready
);
  localparam int NB    = DW / 8;
  localparam int DEPTH = BYTES / NB;
  localparam int IW    = $clog2(DEPTH);
  localparam int OW    = $clog2(NB);
  localparam logic [1:0] BURST_FIXED = 2'b00, BURST_WRAP = 2'b10;
  localparam logic [1:0] RESP_OKAY = 2'b00, RESP_SLVERR = 2'b10;

  initial if (DEPTH * NB != BYTES || (DEPTH & (DEPTH - 1)) != 0)
    $fatal(1, "cx_axi_mem: BYTES must be a power of 2 multiple of DW/8");

  typedef enum logic [2:0] { S_IDLE, S_RADDR, S_RDATA, S_WDATA, S_BRESP } state_e;
  state_e st;
  logic           rd_turn;
  logic [IDW-1:0] b_id;
  logic [AW-1:0]  b_addr;
  logic [7:0]     b_len, b_cnt;
  logic [2:0]     b_size;
  logic [1:0]     b_burst;

  // next beat address (AXI A3.4.1)
  logic [AW-1:0] incr, wrap_mask, next_addr;
  always_comb begin
    incr      = (b_addr & ~((AW'(1) << b_size) - AW'(1))) + (AW'(1) << b_size);
    wrap_mask = ((AW'(b_len) + AW'(1)) << b_size) - AW'(1);
    unique case (b_burst)
      BURST_FIXED: next_addr = b_addr;
      BURST_WRAP:  next_addr = (b_addr & ~wrap_mask) | (incr & wrap_mask);
      default:     next_addr = incr;
    endcase
  end

  // memory
  logic          m_en, m_we;
  logic [DW-1:0] m_rdata;
  logic [IW-1:0] m_idx;
  logic [AW-1:0] b_off;
  assign b_off = b_addr - BASE;
  assign m_idx = b_off[OW +: IW];
  if (ROM) begin : g_rom
    cx_rom_1r #(.DEPTH(DEPTH), .WIDTH(DW), .INIT_FILE(INIT_FILE)) u_mem (
      .clk(clk), .en(m_en && !m_we), .addr(m_idx), .rdata(m_rdata));
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_w;                                  // write data is discarded (SLVERR)
    assign unused_w = ^{s_wdata, s_wstrb};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_ram
    cx_sram_1rw #(.DEPTH(DEPTH), .WIDTH(DW), .MASK_W(NB)) u_mem (
      .clk(clk), .en(m_en), .we(m_we), .addr(m_idx), .wmask(s_wstrb), .wdata(s_wdata),
      .rdata(m_rdata));
  end

  logic take_ar, take_aw;
  assign take_ar   = (st == S_IDLE) && s_arvalid && (rd_turn || !s_awvalid);
  assign take_aw   = (st == S_IDLE) && s_awvalid && !take_ar;
  assign s_arready = take_ar;
  assign s_awready = take_aw;
  assign s_wready  = (st == S_WDATA);
  assign s_rvalid  = (st == S_RDATA);
  assign s_rdata   = m_rdata;
  assign s_rresp   = RESP_OKAY;
  assign s_rlast   = (b_cnt == b_len);
  assign s_rid     = b_id;
  assign s_bvalid  = (st == S_BRESP);
  assign s_bid     = b_id;
  assign s_bresp   = ROM ? RESP_SLVERR : RESP_OKAY;
  assign m_en      = (st == S_RADDR) || (st == S_WDATA && s_wvalid);
  assign m_we      = (st == S_WDATA) && !ROM;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      st <= S_IDLE; rd_turn <= 1'b1; b_id <= '0; b_addr <= '0; b_len <= '0; b_cnt <= '0;
      b_size <= '0; b_burst <= '0;
    end else begin
      unique case (st)
        S_IDLE:  if (take_ar) begin
                   b_id <= s_arid; b_addr <= s_araddr; b_len <= s_arlen; b_size <= s_arsize;
                   b_burst <= s_arburst; b_cnt <= '0; rd_turn <= 1'b0; st <= S_RADDR;
                 end else if (take_aw) begin
                   b_id <= s_awid; b_addr <= s_awaddr; b_len <= s_awlen; b_size <= s_awsize;
                   b_burst <= s_awburst; b_cnt <= '0; rd_turn <= 1'b1; st <= S_WDATA;
                 end
        S_RADDR: st <= S_RDATA;
        S_RDATA: if (s_rready) begin
                   b_cnt <= b_cnt + 1'b1; b_addr <= next_addr;
                   st <= (b_cnt == b_len) ? S_IDLE : S_RADDR;
                 end
        S_WDATA: if (s_wvalid) begin
                   b_cnt <= b_cnt + 1'b1; b_addr <= next_addr;
                   if (s_wlast) st <= S_BRESP;
                 end
        S_BRESP: if (s_bready) st <= S_IDLE;
        default: st <= S_IDLE;
      endcase
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{b_off[OW-1:0], b_off[AW-1:OW+IW]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
`default_nettype wire
