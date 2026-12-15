// prism_cache.sv: direct-mapped line store used as a Prism core's I$ and D$ (ADR 0009).
// Lookup is combinational (tag compare + one 64-bit beat out). The owner (prism_core) drives line
// fills beat by beat from the AXI read data; `fill_first` drops the line's valid bit, `fill_last`
// sets it with the new tag unless the fill got a bus error. The D$ is write-through with
// update-on-hit (`upd_*`, byte strobes): stores never allocate. `inv` clears every valid bit in one
// cycle (each LAUNCH, COMMANDS.md). Valid bits are flops; the data/tag arrays are plain memories
// that map to distributed RAM or a register file (no vendor primitives). Like tiny-gpu-extended's
// I-cache (its ADR-004) and l1d_cache.sv, generalised to 32-byte lines on a 64-bit bus.
`default_nettype none
module prism_cache
  import prism_pkg::*;
#(
  parameter int LINES = 64
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  inv,
  // lookup
  input  logic [ADDR_W-1:0]     addr,
  output logic                  hit,
  output logic [BEAT_W-1:0]     rbeat,       // the 64-bit beat holding addr
  // fill (one beat per call, beats in order 0..LINE_BEATS-1)
  input  logic                  fill_we,
  input  logic                  fill_first,
  input  logic                  fill_last,
  input  logic                  fill_ok,     // with fill_last: install the line
  input  logic [ADDR_W-1:0]     fill_addr,   // any address in the line
  input  logic [$clog2(LINE_BEATS)-1:0] fill_beat,
  input  logic [BEAT_W-1:0]     fill_data,
  // write-through update on hit
  input  logic                  upd_we,
  input  logic [ADDR_W-1:0]     upd_addr,
  input  logic [BEAT_W-1:0]     upd_data,
  input  logic [BEAT_BYTES-1:0] upd_strb
);
  localparam int IDX_W  = $clog2(LINES);
  localparam int BIDX_W = $clog2(LINE_BEATS);
  localparam int TAG_W  = ADDR_W - IDX_W - LINE_OFF_W;

  logic [LINES-1:0]        valid;
  logic [TAG_W-1:0]        tags [LINES];
  logic [BEAT_W-1:0]       data [LINES * LINE_BEATS];

  logic [IDX_W-1:0] l_idx, f_idx, u_idx;
  logic [TAG_W-1:0] l_tag, f_tag, u_tag;
  logic [BIDX_W-1:0] l_bt, u_bt;
  assign l_idx = addr[LINE_OFF_W +: IDX_W];
  assign l_tag = addr[ADDR_W-1 -: TAG_W];
  assign l_bt  = addr[BEAT_OFF_W +: BIDX_W];
  assign f_idx = fill_addr[LINE_OFF_W +: IDX_W];
  assign f_tag = fill_addr[ADDR_W-1 -: TAG_W];
  assign u_idx = upd_addr[LINE_OFF_W +: IDX_W];
  assign u_tag = upd_addr[ADDR_W-1 -: TAG_W];
  assign u_bt  = upd_addr[BEAT_OFF_W +: BIDX_W];

  assign hit   = valid[l_idx] && (tags[l_idx] == l_tag);
  assign rbeat = data[{l_idx, l_bt}];

  logic upd_hit;
  assign upd_hit = upd_we && valid[u_idx] && (tags[u_idx] == u_tag);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid <= '0;
    end else if (inv) begin
      valid <= '0;
    end else if (fill_we && fill_first) begin
      valid[f_idx] <= 1'b0;
    end else if (fill_we && fill_last && fill_ok) begin
      valid[f_idx] <= 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (fill_we) begin
      data[{f_idx, fill_beat}] <= fill_data;
      if (fill_last) tags[f_idx] <= f_tag;
    end else if (upd_hit) begin
      for (int i = 0; i < BEAT_BYTES; i++)
        if (upd_strb[i]) data[{u_idx, u_bt}][8*i +: 8] <= upd_data[8*i +: 8];
    end
  end

  // low address bits only select bytes inside the beat (used by the owner)
  logic unused_lo;
  assign unused_lo = ^{addr[BEAT_OFF_W-1:0], fill_addr[LINE_OFF_W-1:0], upd_addr[BEAT_OFF_W-1:0]};
endmodule
`default_nettype wire
