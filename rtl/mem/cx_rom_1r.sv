// cx_rom_1r.sv: synchronous-read ROM (read data registered, like cx_sram_1rw), initialised from
// a hex file ($readmemh, one WIDTH-bit word per line). Synthesis maps it to logic (sky130 has no
// ROM macro); a later layout build may swap in a mask-ROM or a preloaded SRAM macro.
`default_nettype none
module cx_rom_1r #(
  parameter int    DEPTH     = 2048,
  parameter int    WIDTH     = 64,
  parameter string INIT_FILE = "",
  localparam int AW = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
  input  logic             clk,
  input  logic             en,
  input  logic [AW-1:0]    addr,
  output logic [WIDTH-1:0] rdata
);
  logic [WIDTH-1:0] mem [DEPTH];
  initial begin
    for (int i = 0; i < DEPTH; i++) mem[i] = '0;
    if (INIT_FILE != "") $readmemh(INIT_FILE, mem);
  end
  always_ff @(posedge clk) if (en) rdata <= mem[addr];
endmodule
`default_nettype wire
