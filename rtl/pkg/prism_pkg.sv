// prism_pkg.sv: Prism GPU (CX-1) constants that are not ISA opcodes (those are in the generated
// prism_isa_pkg): device identity, command ring encoding, memory-port and AXI attribute constants,
// and the decoded-instruction kind. docs/computer/gpu/COMMANDS.md, ADR 0009.
`default_nettype none
package prism_pkg;
  // ---- identity (COMMANDS.md) ----
  localparam logic [31:0] PRISM_ID       = 32'h5052_534D;   // "PRSM"
  localparam logic [31:0] PRISM_VERSION  = 32'h0001_0000;   // ISA v1.0

  // ---- command ring ----
  localparam int          CMD_WORDS      = 8;
  localparam int          CMD_BYTES      = 32;
  localparam logic [7:0]  CMD_NOP        = 8'h00;
  localparam logic [7:0]  CMD_LAUNCH     = 8'h01;
  localparam logic [7:0]  CMD_FENCE      = 8'h02;
  localparam int          CMD_FENCE_IRQ_BIT = 8;            // w0[8] on FENCE raises the fence IRQ

  // ---- memory port (core/CP -> prism_mem_arb) ----
  localparam int          ADDR_W         = 32;
  localparam int          BEAT_BYTES     = 8;               // 64-bit AXI data
  localparam int          BEAT_W         = BEAT_BYTES * 8;
  localparam int          BEAT_OFF_W     = $clog2(BEAT_BYTES);
  localparam int          LEN_W          = 8;               // AXI4 burst length field
  localparam int          LINE_BYTES     = 32;              // I$ / D$ line and command size
  localparam int          LINE_BEATS     = LINE_BYTES / BEAT_BYTES;
  localparam int          LINE_OFF_W     = $clog2(LINE_BYTES);

  // ---- AXI attributes of every GPU transaction (ADR 0009) ----
  localparam logic [2:0]  AXI_SIZE_BEAT  = 3'($clog2(BEAT_BYTES));
  localparam logic [1:0]  AXI_BURST_INCR = 2'b01;
  // Normal non-cacheable non-bufferable: a B response means the store is in memory, which is what
  // FENCE relies on (the GPU is not coherent with the CPU L2, SPEC sec. 5.3).
  localparam logic [3:0]  AXI_CACHE_NC   = 4'b0010;
  localparam logic [2:0]  AXI_PROT_DATA  = 3'b010;          // unprivileged, non-secure, data
  localparam logic [1:0]  AXI_RESP_OKAY  = 2'b00;

  // ---- warp word / data ----
  localparam int          WORD_W         = 32;

  // ---- decoded instruction kind ----
  typedef enum logic [3:0] {
    K_NOP, K_ALU, K_DIV, K_LD, K_ST, K_LDS, K_STS, K_ATOM,
    K_BR, K_JMP, K_SYNC, K_BAR, K_RET, K_TRAP, K_ILLEGAL
  } kind_e;

  // ---- SIMT stack commit commands (prism_simt) ----
  typedef enum logic [2:0] {
    SC_NEXT,     // top.pc = pc + 1
    SC_JUMP,     // top.pc = target (JMP, uniform taken branch)
    SC_SYNC,     // top.pc = pc + 1, pending reconvergence = target
    SC_BAR,      // top.pc = pc + 1, warp waits at the barrier
    SC_DIV,      // divergent branch (ADR-011 + ADR P-0002), consumes the pending SYNC
    SC_RET       // active lanes finish
  } simt_cmd_e;
endpackage
`default_nettype wire
