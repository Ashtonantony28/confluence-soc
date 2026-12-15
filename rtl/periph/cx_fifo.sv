// cx_fifo.sv: synchronous FIFO with an occupancy count, a flush and a run-time depth limit
// (the 16550's non-FIFO "16450 mode" is a one-entry FIFO). Registered storage, combinational
// head. Push when full and pop when empty are ignored.
`default_nettype none
module cx_fifo #(
  parameter int W     = 8,
  parameter int DEPTH = 16,
  localparam int PW = (DEPTH > 1) ? $clog2(DEPTH) : 1,
  localparam int CW = $clog2(DEPTH + 1)
) (
  input  logic          clk,
  input  logic          rst_n,
  input  logic          flush,
  input  logic [CW-1:0] limit,     // effective depth, 1..DEPTH
  input  logic          push,
  input  logic [W-1:0]  din,
  input  logic          pop,
  output logic [W-1:0]  head,
  output logic [CW-1:0] count,
  output logic          empty,
  output logic          full
);
  logic [W-1:0]  mem [DEPTH];
  logic [PW-1:0] rd, wr;
  logic          do_push, do_pop;

  assign head    = mem[rd];
  assign empty   = (count == '0);
  assign full    = (count >= limit);
  assign do_push = push && !full;
  assign do_pop  = pop && !empty;

  function automatic logic [PW-1:0] inc(logic [PW-1:0] p);
    return (p == PW'(DEPTH - 1)) ? '0 : p + 1'b1;
  endfunction

  always_ff @(posedge clk) begin
    if (do_push) mem[wr] <= din;
  end

  always_ff @(posedge clk) begin
    if (!rst_n || flush) begin
      rd <= '0; wr <= '0; count <= '0;
    end else begin
      if (do_push) wr <= inc(wr);
      if (do_pop)  rd <= inc(rd);
      count <= count + CW'(do_push) - CW'(do_pop);
    end
  end
endmodule
`default_nettype wire
