// cx_axil_decerr.sv: AXI4-Lite completer that answers every access with DECERR. Fills the CSR
// window of a block left out of a build (cx1_chip GPU = 0 / NPU = 0), so software probing the
// window gets an access fault, exactly as for an unmapped address (Ferrite SPEC sec. 4).
`default_nettype none
module cx_axil_decerr (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        awvalid,
  output logic        awready,
  input  logic        wvalid,
  output logic        wready,
  output logic [1:0]  bresp,
  output logic        bvalid,
  input  logic        bready,
  input  logic        arvalid,
  output logic        arready,
  output logic [31:0] rdata,
  output logic [1:0]  rresp,
  output logic        rvalid,
  input  logic        rready
);
  localparam logic [1:0] RESP_DECERR = 2'b11;
  logic aw_got, w_got;
  assign awready = !aw_got && !bvalid;
  assign wready  = !w_got && !bvalid;
  assign bresp   = RESP_DECERR;
  assign arready = !rvalid;
  assign rresp   = RESP_DECERR;
  assign rdata   = '0;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_got <= 1'b0; w_got <= 1'b0; bvalid <= 1'b0; rvalid <= 1'b0;
    end else begin
      if (awvalid && awready) aw_got <= 1'b1;
      if (wvalid && wready)   w_got  <= 1'b1;
      if (aw_got && w_got) begin aw_got <= 1'b0; w_got <= 1'b0; bvalid <= 1'b1; end
      if (bvalid && bready) bvalid <= 1'b0;
      if (arvalid && arready)     rvalid <= 1'b1;
      else if (rvalid && rready)  rvalid <= 1'b0;
    end
  end
endmodule
`default_nettype wire
