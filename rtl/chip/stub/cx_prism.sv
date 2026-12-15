// cx_prism.sv (STUB): placeholder for the Prism GPU (docs/computer/gpu/COMMANDS.md) until the
// real block lands in rtl/gpu/. Same ports as the real cx_prism (ADR 0010): AXI4-Lite CSR slave,
// AXI4 master (64-bit data, 4-bit ID, never used here), irq (always 0). ID reads "PRSM" so that
// software probes find the block; VERSION and CAPS read 0 ("no cores"), every other register
// reads 0 and ignores writes. Hand-written rather than generated from SystemRDL because it is a
// stand-in with no real registers, deleted when rtl/gpu/cx_prism.sv exists.
`default_nettype none
module cx_prism #(
  parameter int AW  = 32,
  parameter int DW  = 64,
  parameter int IDW = 4
) (
  input  logic              clk,
  input  logic              rst_n,
  input  logic [AW-1:0]     s_axil_awaddr,
  input  logic [2:0]        s_axil_awprot,
  input  logic              s_axil_awvalid,
  output logic              s_axil_awready,
  input  logic [31:0]       s_axil_wdata,
  input  logic [3:0]        s_axil_wstrb,
  input  logic              s_axil_wvalid,
  output logic              s_axil_wready,
  output logic [1:0]        s_axil_bresp,
  output logic              s_axil_bvalid,
  input  logic              s_axil_bready,
  input  logic [AW-1:0]     s_axil_araddr,
  input  logic [2:0]        s_axil_arprot,
  input  logic              s_axil_arvalid,
  output logic              s_axil_arready,
  output logic [31:0]       s_axil_rdata,
  output logic [1:0]        s_axil_rresp,
  output logic              s_axil_rvalid,
  input  logic              s_axil_rready,
  output logic [IDW-1:0]    m_axi_awid,
  output logic [AW-1:0]     m_axi_awaddr,
  output logic [7:0]        m_axi_awlen,
  output logic [2:0]        m_axi_awsize,
  output logic [1:0]        m_axi_awburst,
  output logic              m_axi_awlock,
  output logic [3:0]        m_axi_awcache,
  output logic [2:0]        m_axi_awprot,
  output logic [3:0]        m_axi_awqos,
  output logic              m_axi_awvalid,
  input  logic              m_axi_awready,
  output logic [DW-1:0]     m_axi_wdata,
  output logic [DW/8-1:0]   m_axi_wstrb,
  output logic              m_axi_wlast,
  output logic              m_axi_wvalid,
  input  logic              m_axi_wready,
  input  logic [IDW-1:0]    m_axi_bid,
  input  logic [1:0]        m_axi_bresp,
  input  logic              m_axi_bvalid,
  output logic              m_axi_bready,
  output logic [IDW-1:0]    m_axi_arid,
  output logic [AW-1:0]     m_axi_araddr,
  output logic [7:0]        m_axi_arlen,
  output logic [2:0]        m_axi_arsize,
  output logic [1:0]        m_axi_arburst,
  output logic              m_axi_arlock,
  output logic [3:0]        m_axi_arcache,
  output logic [2:0]        m_axi_arprot,
  output logic [3:0]        m_axi_arqos,
  output logic              m_axi_arvalid,
  input  logic              m_axi_arready,
  input  logic [IDW-1:0]    m_axi_rid,
  input  logic [DW-1:0]     m_axi_rdata,
  input  logic [1:0]        m_axi_rresp,
  input  logic              m_axi_rlast,
  input  logic              m_axi_rvalid,
  output logic              m_axi_rready,
  output logic              irq
);
  localparam logic [31:0] ID_PRSM   = 32'h5052_534D;   // "PRSM" (COMMANDS.md 0x000)
  localparam logic [11:0] OFF_ID    = 12'h000;
  localparam logic [1:0]  RESP_OKAY = 2'b00;

  // ---- AXI4-Lite: one read and one write at a time
  logic aw_got, w_got;
  assign s_axil_awready = !aw_got && !s_axil_bvalid;
  assign s_axil_wready  = !w_got && !s_axil_bvalid;
  assign s_axil_bresp   = RESP_OKAY;
  assign s_axil_arready = !s_axil_rvalid;
  assign s_axil_rresp   = RESP_OKAY;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_got <= 1'b0; w_got <= 1'b0; s_axil_bvalid <= 1'b0; s_axil_rvalid <= 1'b0;
      s_axil_rdata <= '0;
    end else begin
      if (s_axil_awvalid && s_axil_awready) aw_got <= 1'b1;
      if (s_axil_wvalid && s_axil_wready)   w_got  <= 1'b1;
      if (aw_got && w_got) begin aw_got <= 1'b0; w_got <= 1'b0; s_axil_bvalid <= 1'b1; end
      if (s_axil_bvalid && s_axil_bready) s_axil_bvalid <= 1'b0;
      if (s_axil_arvalid && s_axil_arready) begin
        s_axil_rvalid <= 1'b1;
        s_axil_rdata  <= (s_axil_araddr[11:0] == OFF_ID) ? ID_PRSM : '0;
      end else if (s_axil_rvalid && s_axil_rready) s_axil_rvalid <= 1'b0;
    end
  end

  // ---- the master never issues a transaction
  assign m_axi_awid = '0;  assign m_axi_awaddr = '0; assign m_axi_awlen = '0;
  assign m_axi_awsize = '0; assign m_axi_awburst = '0; assign m_axi_awlock = 1'b0;
  assign m_axi_awcache = '0; assign m_axi_awprot = '0; assign m_axi_awqos = '0;
  assign m_axi_awvalid = 1'b0; assign m_axi_wdata = '0; assign m_axi_wstrb = '0;
  assign m_axi_wlast = 1'b0; assign m_axi_wvalid = 1'b0; assign m_axi_bready = 1'b1;
  assign m_axi_arid = '0;  assign m_axi_araddr = '0; assign m_axi_arlen = '0;
  assign m_axi_arsize = '0; assign m_axi_arburst = '0; assign m_axi_arlock = 1'b0;
  assign m_axi_arcache = '0; assign m_axi_arprot = '0; assign m_axi_arqos = '0;
  assign m_axi_arvalid = 1'b0; assign m_axi_rready = 1'b1;
  assign irq = 1'b0;

  logic unused;
  assign unused = ^{s_axil_awaddr, s_axil_awprot, s_axil_wdata, s_axil_wstrb, s_axil_araddr[AW-1:12],
                    s_axil_arprot, m_axi_awready, m_axi_wready, m_axi_bid, m_axi_bresp, m_axi_bvalid,
                    m_axi_arready, m_axi_rid, m_axi_rdata, m_axi_rresp, m_axi_rlast, m_axi_rvalid};
endmodule
`default_nettype wire
