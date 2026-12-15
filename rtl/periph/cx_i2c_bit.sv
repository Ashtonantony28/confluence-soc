// cx_i2c_bit.sv: I2C bit controller for cx_i2c. Executes one bus condition or bit per command:
// START (also a repeated start), STOP, WRITE (one bit) and READ (one bit). Each command takes
// five phases of (prescale + 1) clocks, so f_SCL = f_clk / (5 * (prescale + 1)), the formula of
// the OpenCores I2C core (i2c_specs.pdf rev 0.9, sec. 3.2.1) that Linux's i2c-ocores uses, plus
// a two-clock hand-off between commands: SCL runs at most 1 % slow at 400 kHz, never fast.
// Lines are open-drain: *_oe = 1 pulls the line low, *_oe = 0 releases it. A released SCL that
// stays low (clock stretching) holds the phase. Driving SDA high (released) and sampling it low
// while SCL is high is lost arbitration: the command ends with al = 1.
`default_nettype none
module cx_i2c_bit
  import cx_periph_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        ena,
  input  logic [15:0] prescale,
  input  logic        cmd_valid,
  input  logic [1:0]  cmd,          // I2C_START, I2C_STOP, I2C_WRITE, I2C_READ
  input  logic        din,
  output logic        done,         // one-cycle pulse at the end of a command
  output logic        dout,
  output logic        al,
  input  logic        scl_i,        // synchronised line levels
  input  logic        sda_i,
  output logic        scl_oe,
  output logic        sda_oe
);
  localparam int NPH = 5;
  localparam logic [2:0] LAST_PH = 3'(NPH - 1);

  logic [15:0] pcnt;
  logic [2:0]  ph;
  logic        busy, tick;
  logic [1:0]  c;
  logic        d;
  logic        scl_wait;             // released SCL not yet high (stretching)

  assign scl_wait = !scl_oe && !scl_i;
  assign tick     = busy && (pcnt == prescale) && !scl_wait;

  always_ff @(posedge clk) begin
    if (!rst_n || !ena) begin
      pcnt <= '0; ph <= '0; busy <= 1'b0; c <= I2C_START; d <= 1'b0; done <= 1'b0;
      dout <= 1'b0; al <= 1'b0; scl_oe <= 1'b0; sda_oe <= 1'b0;
    end else begin
      done <= 1'b0;
      if (!busy) begin
        pcnt <= '0;
        if (cmd_valid) begin busy <= 1'b1; ph <= '0; c <= cmd; d <= din; al <= 1'b0; end
      end else begin
        pcnt <= (pcnt == prescale) ? (scl_wait ? pcnt : '0) : pcnt + 16'd1;
        if (tick) begin
          ph <= ph + 3'd1;
          case (c)
            // START: SDA released, SCL released, SDA low while SCL high, SCL low
            I2C_START: case (ph)
              3'd0: sda_oe <= 1'b0;
              3'd1: scl_oe <= 1'b0;
              3'd2: begin
                if (!sda_i) begin al <= 1'b1; done <= 1'b1; busy <= 1'b0; end
                else sda_oe <= 1'b1;
              end
              3'd3: ;
              default: scl_oe <= 1'b1;
            endcase
            // STOP: SDA low, SCL released, then SDA released while SCL high
            I2C_STOP: case (ph)
              3'd0: sda_oe <= 1'b1;
              3'd1: scl_oe <= 1'b0;
              3'd2: ;
              3'd3: sda_oe <= 1'b0;
              default: ;
            endcase
            // WRITE / READ: data while SCL low, SCL high for phases 2..3, sample in phase 3
            default: case (ph)
              3'd0: begin scl_oe <= 1'b1; sda_oe <= (c == I2C_WRITE) ? !d : 1'b0; end
              3'd1: scl_oe <= 1'b0;
              3'd2: ;
              3'd3: begin
                dout <= sda_i;
                if (c == I2C_WRITE && d && !sda_i) begin
                  al <= 1'b1; done <= 1'b1; busy <= 1'b0; sda_oe <= 1'b0;
                end
              end
              default: scl_oe <= 1'b1;
            endcase
          endcase
          if (ph == LAST_PH) begin done <= 1'b1; busy <= 1'b0; end
        end
      end
    end
  end
endmodule
`default_nettype wire
