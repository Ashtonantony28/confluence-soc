// cx_sram_1rw.sv: single-port synchronous SRAM wrapper (one read or write per cycle, read data
// registered: valid the cycle after en && !we, held until the next read). Behavioural model;
// a layout build replaces the body with OpenRAM / Engram sky130 macros of the same shape (a
// wide array is several macros side by side on one address). Write mask granularity is
// WIDTH / MASK_W bits (MASK_W = WIDTH/8 gives byte enables, 1 gives whole-word writes).
`default_nettype none
module cx_sram_1rw #(
  parameter int DEPTH  = 128,
  parameter int WIDTH  = 64,
  parameter int MASK_W = 1,
  localparam int AW = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
  input  logic              clk,
  input  logic              en,
  input  logic              we,
  input  logic [AW-1:0]     addr,
  input  logic [MASK_W-1:0] wmask,
  input  logic [WIDTH-1:0]  wdata,
  output logic [WIDTH-1:0]  rdata
);
  localparam int GW = WIDTH / MASK_W;
  initial if (GW * MASK_W != WIDTH) $fatal(1, "cx_sram_1rw: WIDTH must be a multiple of MASK_W");

  logic [WIDTH-1:0] mem [DEPTH];

  always_ff @(posedge clk) begin
    if (en) begin
      if (we) begin
        for (int g = 0; g < MASK_W; g++)
          if (wmask[g]) mem[addr][g*GW +: GW] <= wdata[g*GW +: GW];
      end else begin
        rdata <= mem[addr];
      end
    end
  end
endmodule
`default_nettype wire
