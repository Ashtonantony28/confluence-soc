// cx_vga_timing.sv: raster counters and sync generation for cx_display. Defaults are the VESA
// DMT 640x480 "60 Hz" timing (cx_periph_pkg); at the 25.000 MHz system clock the frame rate is
// 25e6 / (800 * 525) = 59.52 Hz. Syncs are active low (DMT: negative H and V polarity).
`default_nettype none
module cx_vga_timing
  import cx_periph_pkg::*;
#(
  parameter int HA = H_ACTIVE, parameter int HF = H_FP, parameter int HS = H_SYNC,
  parameter int HB = H_BP,
  parameter int VA = V_ACTIVE, parameter int VF = V_FP, parameter int VS = V_SYNC,
  parameter int VB = V_BP,
  localparam int HT = HA + HF + HS + HB,
  localparam int VT = VA + VF + VS + VB,
  localparam int XW = $clog2(HT),
  localparam int YW = $clog2(VT)
) (
  input  logic          clk,
  input  logic          rst_n,
  output logic [XW-1:0] x,
  output logic [YW-1:0] y,
  output logic          active,
  output logic          hsync_n,
  output logic          vsync_n,
  output logic          vblank,
  output logic          vblank_start   // first pixel clock of the vertical blank
);
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      x <= '0; y <= '0;
    end else if (x == XW'(HT - 1)) begin
      x <= '0;
      y <= (y == YW'(VT - 1)) ? '0 : y + YW'(1);
    end else begin
      x <= x + XW'(1);
    end
  end
  assign active  = (x < XW'(HA)) && (y < YW'(VA));
  assign hsync_n = !((x >= XW'(HA + HF)) && (x < XW'(HA + HF + HS)));
  assign vsync_n = !((y >= YW'(VA + VF)) && (y < YW'(VA + VF + VS)));
  assign vblank  = (y >= YW'(VA));
  assign vblank_start = (x == '0) && (y == YW'(VA));
endmodule
`default_nettype wire
