// cx_apb_decoder.sv: one APB requester to NS completers. Completer s owns the addresses with
// (paddr & MASK[s]) == BASE[s] (first match wins); an address no completer owns gets an
// immediate PSLVERR with zero data (an access fault at the CPU). PADDR, PWRITE, PENABLE,
// PWDATA, PSTRB and PPROT are shared; only PSEL is decoded.
`default_nettype none
module cx_apb_decoder #(
  parameter int NS = 2,
  parameter int AW = 32,
  parameter int DW = 32,
  parameter logic [NS-1:0][AW-1:0] BASE = '0,
  parameter logic [NS-1:0][AW-1:0] MASK = '0,
  localparam int SW = (NS > 1) ? $clog2(NS) : 1
) (
  input  logic                   psel,
  input  logic [AW-1:0]          paddr,
  output logic                   pready,
  output logic [DW-1:0]          prdata,
  output logic                   pslverr,
  output logic [NS-1:0]          s_psel,
  input  logic [NS-1:0]          s_pready,
  input  logic [NS-1:0][DW-1:0]  s_prdata,
  input  logic [NS-1:0]          s_pslverr
);
  logic          hit;
  logic [SW-1:0] idx;
  always_comb begin
    hit = 1'b0; idx = '0;
    for (int s = NS - 1; s >= 0; s--)
      if ((paddr & MASK[s]) == BASE[s]) begin hit = 1'b1; idx = SW'(s); end
  end
  always_comb begin
    s_psel = '0;
    s_psel[idx] = psel && hit;
  end
  assign pready  = hit ? s_pready[idx]  : 1'b1;
  assign prdata  = hit ? s_prdata[idx]  : '0;
  assign pslverr = hit ? s_pslverr[idx] : 1'b1;
endmodule
`default_nettype wire
