// cx_reset_sync.sv: chip reset (Ferrite SPEC 3: RST_N asynchronous assert, synchronous
// deassert). The only asynchronous reset on CX-1: everything downstream resets synchronously
// from rst_n_o. A soft reset request (sys_ctrl 0x7777) holds the output low for STRETCH clocks.
`default_nettype none
module cx_reset_sync #(
  parameter int STAGES  = 2,
  parameter int STRETCH = 8
) (
  input  logic clk,
  input  logic rst_n_i,        // pad, asynchronous
  input  logic soft_rst,       // one-cycle request, synchronous
  output logic rst_n_o
);
  localparam int CW = $clog2(STRETCH + 1);
  logic [STAGES-1:0] sync;
  logic [CW-1:0]     hold;
  always_ff @(posedge clk or negedge rst_n_i) begin
    if (!rst_n_i) sync <= '0;
    else          sync <= {sync[STAGES-2:0], 1'b1};
  end
  always_ff @(posedge clk or negedge rst_n_i) begin
    if (!rst_n_i)      hold <= '0;
    else if (soft_rst) hold <= CW'(STRETCH);
    else if (hold != '0) hold <= hold - 1'b1;
  end
  always_ff @(posedge clk or negedge rst_n_i) begin
    if (!rst_n_i) rst_n_o <= 1'b0;
    else          rst_n_o <= sync[STAGES-1] && (hold == '0) && !soft_rst;
  end
endmodule
`default_nettype wire
