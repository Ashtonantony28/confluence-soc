// cx_periph_pkg.sv: CX-1 peripheral subsystem constants (docs/computer/ARCHITECTURE.md sec. 3,
// docs/computer/PERIPHERALS.md, ADR 0007). The memory map, the PLIC source numbers and the
// display timing live here once; every block and the subsystem top read them from this package.
`default_nettype none
package cx_periph_pkg;
  localparam int AW = 32;                    // physical address width
  localparam int RW = 32;                    // register (APB / AXI-Lite) data width

  // ---- memory map (ARCHITECTURE.md sec. 3)
  localparam int NSLV = 13;                  // APB slaves behind the subsystem decoder
  typedef enum int unsigned {
    S_CLINT = 0, S_PLIC = 1, S_UART0 = 2, S_UART1 = 3, S_SPI0 = 4, S_SPI1 = 5, S_SPI2 = 6,
    S_I2C0 = 7, S_GPIO = 8, S_SYSCTL = 9, S_DISP = 10, S_HART1 = 11, S_I2S = 12
  } slv_e;
  localparam logic [AW-1:0] CLINT_BASE  = 32'h0200_0000, CLINT_MASK  = 32'hFFFF_0000; // 64 KiB
  localparam logic [AW-1:0] PLIC_BASE   = 32'h0C00_0000, PLIC_MASK   = 32'hFC00_0000; // 64 MiB
  localparam logic [AW-1:0] UART0_BASE  = 32'h1000_0000, UART1_BASE  = 32'h1000_1000;
  localparam logic [AW-1:0] SPI0_BASE   = 32'h1001_0000, SPI1_BASE   = 32'h1001_1000;
  localparam logic [AW-1:0] SPI2_BASE   = 32'h1001_2000, I2C0_BASE   = 32'h1002_0000;
  localparam logic [AW-1:0] GPIO_BASE   = 32'h1003_0000, SYSCTL_BASE = 32'h1004_0000;
  localparam logic [AW-1:0] DISP_BASE   = 32'h1005_0000, HART1_BASE  = 32'h1007_0000;
  localparam logic [AW-1:0] I2S_BASE    = 32'h1008_0000;                               // SPEC 6.4
  localparam logic [AW-1:0] PAGE_MASK   = 32'hFFFF_F000;                               // 4 KiB
  localparam int CLINT_AW = 16;              // offset bits decoded inside each block
  localparam int PLIC_AW  = 26;
  localparam int PAGE_AW  = 12;

  localparam logic [NSLV-1:0][AW-1:0] SLV_BASE = {
    I2S_BASE, HART1_BASE, DISP_BASE, SYSCTL_BASE, GPIO_BASE, I2C0_BASE, SPI2_BASE, SPI1_BASE, SPI0_BASE,
    UART1_BASE, UART0_BASE, PLIC_BASE, CLINT_BASE };
  localparam logic [NSLV-1:0][AW-1:0] SLV_MASK = {
    PAGE_MASK, PAGE_MASK, PAGE_MASK, PAGE_MASK, PAGE_MASK, PAGE_MASK, PAGE_MASK, PAGE_MASK, PAGE_MASK,
    PAGE_MASK, PAGE_MASK, PLIC_MASK, CLINT_MASK };

  // ---- harts and PLIC (ARCHITECTURE.md sec. 3; GPIO pins 1..15 extension: ADR 0008, moved to
  //      16..30 by Ferrite SPEC v0.4 / ADR 0010)
  localparam int NHART    = 2;
  localparam int PLIC_NSRC = 31;             // sources 1..31 (0 = "no interrupt")
  localparam int PLIC_NCTX = 3;              // 0: hart 0 M, 1: hart 0 S, 2: hart 1 M
  localparam int PLIC_PRIO_W = 3;            // 7 priority levels, as the FU540 PLIC
  localparam int CTX_H0_M = 0, CTX_H0_S = 1, CTX_H1_M = 2;
  localparam int SRC_UART0 = 1, SRC_UART1 = 2, SRC_SPI0 = 3, SRC_SPI1 = 4, SRC_SPI2 = 5;
  localparam int SRC_I2C0 = 6, SRC_GPIO0 = 7, SRC_DISP = 8, SRC_GPU = 9, SRC_NPU = 10;
  localparam int SRC_MBOX = 11, SRC_USB = 12, SRC_ETH = 13;
  localparam int SRC_I2S = 14, SRC_DMAERR = 15;   // Ferrite SPEC v0.4 sec. 4
  localparam int SRC_GPIO1 = 16;             // GPIO pin p (1..15) -> source SRC_GPIO1 + p - 1

  // ---- DMA masters whose bus errors raise SRC_DMAERR (sys_ctrl DMA_ERR bits)
  localparam int NDMA = 3;
  localparam int DMA_GPU = 0, DMA_NPU = 1, DMA_DISP = 2;

  // ---- I2S audio out (SPEC 6.4): 16-bit stereo, 64 fs, BCLK = clk / (2 (DIV + 1))
  localparam int I2S_FIFO_DEPTH = 256;
  localparam int I2S_SLOT_BITS  = 32;        // BCLKs per channel slot
  localparam int I2S_SAMPLE_BITS = 16;
  localparam int I2S_DIV_W      = 8;

  localparam int GPIO_N = 16;
  // I2C bit-controller commands (cx_i2c -> cx_i2c_bit)
  localparam logic [1:0] I2C_START = 2'd0, I2C_STOP = 2'd1, I2C_WRITE = 2'd2, I2C_READ = 2'd3;
  localparam int SPI_FIFO_DEPTH = 8;         // sifive,fifo-depth
  localparam int UART_FIFO_DEPTH = 16;

  // ---- display: VESA/IBM 640x480 "60 Hz" timing (DMT ID 04h) at the 25.000 MHz system clock
  // (59.52 Hz frame rate; 25.175 MHz would give 59.94 Hz). Syncs are active low.
  localparam int H_ACTIVE = 640, H_FP = 16, H_SYNC = 96, H_BP = 48;
  localparam int V_ACTIVE = 480, V_FP = 10, V_SYNC = 2,  V_BP = 33;
  localparam int H_TOTAL = H_ACTIVE + H_FP + H_SYNC + H_BP;   // 800
  localparam int V_TOTAL = V_ACTIVE + V_FP + V_SYNC + V_BP;   // 525
  localparam int PIX_BITS = 16;              // RGB565

  // ---- sys_ctrl test finisher codes (chip ID/version live in regs/cx_sys_ctrl_regs.rdl)
  localparam logic [15:0] TEST_PASS = 16'h5555, TEST_FAIL = 16'h3333, TEST_RESET = 16'h7777;
endpackage
`default_nettype wire
