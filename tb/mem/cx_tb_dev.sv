// cx_tb_dev.sv: AXI4-Lite device with read side effects, for the issued-exactly-once checks of
// the uncached path (like a UART RX FIFO: every read of POPn returns the next number of a
// per-hart sequence). Offsets: 0x00 POP0, 0x04 POP1 (read: seq++), 0x08 PUSH0, 0x0C PUSH1
// (write: count++, sum += data). Counters are outputs for the testbench.
`default_nettype none
module cx_tb_dev (
  input  logic        clk,
  input  logic        rst_n,
  input  logic [31:0] awaddr,
  input  logic        awvalid,
  output logic        awready,
  input  logic [31:0] wdata,
  input  logic [3:0]  wstrb,
  input  logic        wvalid,
  output logic        wready,
  output logic [1:0]  bresp,
  output logic        bvalid,
  input  logic        bready,
  input  logic [31:0] araddr,
  input  logic        arvalid,
  output logic        arready,
  output logic [31:0] rdata,
  output logic [1:0]  rresp,
  output logic        rvalid,
  input  logic        rready,
  output logic [31:0] pop_cnt0,
  output logic [31:0] pop_cnt1,
  output logic [31:0] push_cnt0,
  output logic [31:0] push_cnt1,
  output logic [31:0] push_sum0,
  output logic [31:0] push_sum1
);
  localparam logic [11:0] POP0 = 12'h000, POP1 = 12'h004, PUSH0 = 12'h008, PUSH1 = 12'h00C;
  localparam logic [31:0] SEQ_BASE0 = 32'h1000_0000, SEQ_BASE1 = 32'h2000_0000;
  assign awready = awvalid && wvalid && !bvalid;
  assign wready  = awready;
  assign arready = arvalid && !rvalid;
  assign bresp = 2'b00; assign rresp = 2'b00;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      bvalid <= 1'b0; rvalid <= 1'b0; rdata <= '0;
      pop_cnt0 <= '0; pop_cnt1 <= '0; push_cnt0 <= '0; push_cnt1 <= '0; push_sum0 <= '0; push_sum1 <= '0;
    end else begin
      if (bvalid && bready) bvalid <= 1'b0;
      if (rvalid && rready) rvalid <= 1'b0;
      if (awready) begin
        bvalid <= 1'b1;
        if (awaddr[11:0] == PUSH0) begin push_cnt0 <= push_cnt0 + 1; push_sum0 <= push_sum0 + wdata; end
        if (awaddr[11:0] == PUSH1) begin push_cnt1 <= push_cnt1 + 1; push_sum1 <= push_sum1 + wdata; end
      end
      if (arready) begin
        rvalid <= 1'b1;
        rdata  <= '0;
        if (araddr[11:0] == POP0) begin rdata <= SEQ_BASE0 + pop_cnt0; pop_cnt0 <= pop_cnt0 + 1; end
        if (araddr[11:0] == POP1) begin rdata <= SEQ_BASE1 + pop_cnt1; pop_cnt1 <= pop_cnt1 + 1; end
      end
    end
  end
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{awaddr[31:12], araddr[31:12], wstrb};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule
`default_nettype wire
