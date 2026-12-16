// cx1_main.cpp: Verilator driver for the CX-1 chip testbench (tb/chip/cx1_tb.sv, ADR 0010).
//
//   Vcx1_tb +image=sw.bin|sw.hex64 [+max_cycles=N] [+log=console.log] [+uart_in=FILE]
//           [+uart_in_after=STRING] [+uart_in_gap=CLKS] [+uart_div=14] [+boot=3] [+fb=PREFIX]
//           [+trace=N] [+gpio=HEX] [+quiet] [+commit_log=FILE [+commit_log_from=CYCLE]]
//
// - +commit_log writes a Spike / cx1-emu --trace format commit log of both harts (cx1_tb.sv;
//   compare with tb/chip/trace_diff.py, ADR 0011).
//
// - The image is copied into the SDRAM model at 0x8000_0000 before reset is released
//   (.bin: flat bytes; .hex64: one 64-bit little-endian word per line, vortex_ram format).
// - UART0 TX is decoded at the pin (8N1, 16 * uart_div clocks per bit) and printed to stdout
//   and to +log. +uart_in bytes are sent on UART0 RX once +uart_in_after has been printed (or
//   at once), one character every +uart_in_gap clocks.
// - Software controls the bench through console lines (ADR 0010 sec. "bench commands"):
//     "@@FB <name>@@"   dump the next complete display frame to <fb prefix><name>.png
//     "@@GPIO <hex>@@"  drive the GPIO input pins with <hex> (where the chip does not drive)
// - The run ends on the sys_ctrl sifive_test finisher: 0x5555 -> exit 0, 0x3333|code<<16 ->
//   exit code (1 if code is 0); +max_cycles without a finish -> exit 124. SDRAM model
//   violations make a passing run fail with exit 3.
#include <verilated.h>
#include "Vcx1_tb.h"
#include "Vcx1_tb__Dpi.h"
#include "svdpi.h"
#if VM_TRACE
#include <verilated_vcd_c.h>
#endif

#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <string>
#include <vector>

// SIGINT/SIGTERM (e.g. `timeout`) end the run cleanly: summary, CSRs and the log are written.
static volatile std::sig_atomic_t g_stop = 0;
static void on_signal(int) { g_stop = 1; }

namespace {

constexpr uint64_t kSdramBase = 0x80000000ull;
constexpr int kW = 640, kH = 480;

std::string plusarg(const char* name, const std::string& def = "") {
  std::string key = std::string("+") + name + "=";
  const char* m = Verilated::commandArgsPlusMatch(key.c_str() + 1);
  if (m && *m && std::strncmp(m, key.c_str(), key.size()) == 0) return std::string(m + key.size());
  return def;
}
bool plusflag(const char* name) {
  std::string key = std::string("+") + name;
  const char* m = Verilated::commandArgsPlusMatch(name);
  return m && *m && key == m;
}

// ---- PNG (stored deflate, no compression library needed)
uint32_t crc_table[256];
void crc_init() {
  for (uint32_t n = 0; n < 256; n++) {
    uint32_t c = n;
    for (int k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
    crc_table[n] = c;
  }
}
uint32_t crc(const uint8_t* b, size_t n, uint32_t c = 0xFFFFFFFFu) {
  for (size_t i = 0; i < n; i++) c = crc_table[(c ^ b[i]) & 0xFF] ^ (c >> 8);
  return c;
}
void put32(std::vector<uint8_t>& v, uint32_t x) {
  for (int i = 3; i >= 0; i--) v.push_back(uint8_t(x >> (8 * i)));
}
void chunk(std::vector<uint8_t>& out, const char* type, const std::vector<uint8_t>& data) {
  put32(out, uint32_t(data.size()));
  std::vector<uint8_t> td(type, type + 4);
  td.insert(td.end(), data.begin(), data.end());
  out.insert(out.end(), td.begin(), td.end());
  put32(out, crc(td.data(), td.size()) ^ 0xFFFFFFFFu);
}
bool write_png(const std::string& path, const std::vector<uint16_t>& fb) {
  std::vector<uint8_t> raw;
  raw.reserve(kH * (1 + kW * 3));
  for (int y = 0; y < kH; y++) {
    raw.push_back(0);
    for (int x = 0; x < kW; x++) {
      uint16_t p = fb[y * kW + x];
      uint8_t r = (p >> 11) & 31, g = (p >> 5) & 63, b = p & 31;
      raw.push_back(uint8_t((r << 3) | (r >> 2)));
      raw.push_back(uint8_t((g << 2) | (g >> 4)));
      raw.push_back(uint8_t((b << 3) | (b >> 2)));
    }
  }
  std::vector<uint8_t> z = {0x78, 0x01};
  uint32_t a = 1, bsum = 0;
  for (uint8_t c : raw) { a = (a + c) % 65521; bsum = (bsum + a) % 65521; }
  for (size_t off = 0; off < raw.size(); off += 65535) {
    size_t n = std::min<size_t>(65535, raw.size() - off);
    z.push_back(off + n == raw.size() ? 1 : 0);
    z.push_back(uint8_t(n)); z.push_back(uint8_t(n >> 8));
    z.push_back(uint8_t(~n)); z.push_back(uint8_t(~n >> 8));
    z.insert(z.end(), raw.begin() + off, raw.begin() + off + n);
  }
  put32(z, (bsum << 16) | a);
  std::vector<uint8_t> png = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
  std::vector<uint8_t> ihdr;
  put32(ihdr, kW); put32(ihdr, kH);
  ihdr.insert(ihdr.end(), {8, 2, 0, 0, 0});
  chunk(png, "IHDR", ihdr);
  chunk(png, "IDAT", z);
  chunk(png, "IEND", {});
  FILE* f = std::fopen(path.c_str(), "wb");
  if (!f) return false;
  std::fwrite(png.data(), 1, png.size(), f);
  std::fclose(f);
  return true;
}

// ---- image loading through the SDRAM model's backdoor
bool load_image(const std::string& path, size_t& bytes) {
  std::vector<uint8_t> img;
  if (path.size() > 6 && path.substr(path.size() - 6) == ".hex64") {
    std::ifstream in(path);
    std::string line;
    while (std::getline(in, line)) {
      if (line.empty()) continue;
      uint64_t w = std::strtoull(line.c_str(), nullptr, 16);
      for (int i = 0; i < 8; i++) img.push_back(uint8_t(w >> (8 * i)));
    }
  } else {
    std::ifstream in(path, std::ios::binary);
    if (!in) return false;
    img.assign(std::istreambuf_iterator<char>(in), {});
  }
  if (img.empty()) return false;
  while (img.size() % 4) img.push_back(0);
  for (size_t o = 0; o < img.size(); o += 4) {
    uint32_t w = img[o] | img[o + 1] << 8 | img[o + 2] << 16 | uint32_t(img[o + 3]) << 24;
    sdram_bd_write(uint32_t(o), w);
  }
  bytes = img.size();
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  auto ctx = std::make_unique<VerilatedContext>();
  ctx->commandArgs(argc, argv);
  ctx->randReset(0);
  auto top = std::make_unique<Vcx1_tb>(ctx.get(), "TOP");
  crc_init();

  const uint64_t max_cycles = std::strtoull(plusarg("max_cycles", "50000000").c_str(), nullptr, 0);
  const std::string image = plusarg("image");
  const std::string logpath = plusarg("log");
  const std::string fbprefix = plusarg("fb", "frame-");
  const std::string uart_in_path = plusarg("uart_in");
  const std::string uart_in_after = plusarg("uart_in_after");
  const uint64_t uart_gap = std::strtoull(plusarg("uart_in_gap", "40000").c_str(), nullptr, 0);
  const int uart_div = std::atoi(plusarg("uart_div", "14").c_str());
  const int bit_clks = 16 * uart_div;
  const size_t trace_n = std::strtoull(plusarg("trace", "0").c_str(), nullptr, 0);
  const bool quiet = plusflag("quiet");
#if VM_TRACE
  // +wave=FILE.vcd [+wave_from=CYCLE] [+wave_to=CYCLE]: VCD dump (debug builds: tb/chip/build.sh DIR --trace)
  const std::string wave = plusarg("wave");
  const uint64_t wave_from = std::strtoull(plusarg("wave_from", "0").c_str(), nullptr, 0);
  const uint64_t wave_to = std::strtoull(plusarg("wave_to", "18446744073709551615").c_str(), nullptr, 0);
  std::unique_ptr<VerilatedVcdC> tfp;
  if (!wave.empty()) {
    ctx->traceEverOn(true);
    tfp = std::make_unique<VerilatedVcdC>();
    top->trace(tfp.get(), 99);
    tfp->open(wave.c_str());
  }
#endif

  FILE* logf = logpath.empty() ? nullptr : std::fopen(logpath.c_str(), "w");
  std::string uart_in;
  if (!uart_in_path.empty()) {
    std::ifstream in(uart_in_path, std::ios::binary);
    uart_in.assign(std::istreambuf_iterator<char>(in), {});
  }

  top->clk = 0;
  top->rst_n = 0;
  top->boot = std::strtoul(plusarg("boot", "3").c_str(), nullptr, 0) & 3;
  top->uart0_rx = 1;
  top->uart1_rx = 1;
  top->gpio_in = std::strtoul(plusarg("gpio", "0").c_str(), nullptr, 16);
  top->eval();

  // the SDRAM model exists after the first eval: load the image through the backdoor
  if (!image.empty()) {
    const svScope sc = svGetScopeFromName("TOP.cx1_tb");
    if (sc) svSetScope(sc);
    size_t n = 0;
    if (!load_image(image, n)) {
      std::fprintf(stderr, "cx1_tb: cannot load %s\n", image.c_str());
      return 2;
    }
    std::fprintf(stderr, "cx1_tb: loaded %zu bytes at 0x%llx from %s\n", n,
                 (unsigned long long)kSdramBase, image.c_str());
  }

  // UART0 TX decoder state
  int rx_state = -1;            // -1 idle, else clocks into the character
  int rx_bits = 0, rx_byte = 0;
  std::string line, console_tail;
  // UART0 RX injector state
  bool inj_armed = uart_in_after.empty();
  size_t inj_pos = 0;
  uint64_t inj_next = 0;
  int inj_bit = -1;
  uint64_t inj_bit_end = 0;
  int inj_char = 0;
  // display capture
  std::vector<uint16_t> fb(kW * kH, 0);
  int px = 0, py = 0, frames = 0;
  bool prev_de = false, prev_vs = true, frame_has_pixels = false;
  std::string fb_pending;
  // retire trace
  std::deque<std::pair<uint64_t, uint64_t>> trace;

  const auto t0 = std::chrono::steady_clock::now();
  uint64_t cyc = 0;
  int exit_code = 124;
  const char* why = "timeout";

  auto on_line = [&](const std::string& l) {
    // bench commands
    size_t a = l.find("@@FB ");
    if (a != std::string::npos) {
      size_t b = l.find("@@", a + 5);
      if (b != std::string::npos) fb_pending = l.substr(a + 5, b - a - 5);
    }
    a = l.find("@@GPIO ");
    if (a != std::string::npos) {
      top->gpio_in = std::strtoul(l.c_str() + a + 7, nullptr, 16);
    }
  };

  std::signal(SIGINT, on_signal);
  std::signal(SIGTERM, on_signal);
  for (; cyc < max_cycles; cyc++) {
    if (g_stop) { why = "stopped by signal"; break; }
    if (cyc == 16) top->rst_n = 1;
    top->clk = 1;
    top->eval();
#if VM_TRACE
    if (tfp && cyc >= wave_from && cyc <= wave_to) tfp->dump(2 * cyc);
#endif

    // ---- sample outputs after the rising edge
    if (top->test_pass) { exit_code = 0; why = "PASS (sifive_test 0x5555)"; break; }
    if (top->test_fail) {
      exit_code = top->test_code ? top->test_code : 1;
      why = "FAIL (sifive_test 0x3333)";
      break;
    }
    if (trace_n && top->h0_retire) {
      trace.emplace_back(cyc, top->h0_pc);
      if (trace.size() > trace_n) trace.pop_front();
    }
    // UART0 TX
    const bool tx = top->uart0_tx;
    if (rx_state < 0) {
      if (!tx) { rx_state = 0; rx_bits = 0; rx_byte = 0; }
    } else {
      rx_state++;
      const int mid = bit_clks / 2 + bit_clks * (rx_bits + 1);
      if (rx_state == mid) {
        if (rx_bits < 8) { rx_byte |= int(tx) << rx_bits; rx_bits++; }
        else {
          rx_state = -1;
          const char c = char(rx_byte);
          if (!quiet) { std::fputc(c, stdout); std::fflush(stdout); }
          if (logf) { std::fputc(c, logf); if (c == '\n') std::fflush(logf); }
          if (c == '\n') { on_line(line); line.clear(); } else if (c != '\r') line += c;
          if (!inj_armed) {
            console_tail += c;
            if (console_tail.size() > 256) console_tail.erase(0, 128);
            if (console_tail.find(uart_in_after) != std::string::npos) {
              inj_armed = true;
              std::fprintf(stderr, "\ncx1_tb: \"%s\" seen at cycle %llu (%.1f s wall)\n",
                           uart_in_after.c_str(), (unsigned long long)cyc,
                           std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count());
              inj_next = cyc + uart_gap;
            }
          }
        }
      }
    }
    // UART0 RX injection
    if (inj_armed && inj_pos < uart_in.size()) {
      if (inj_bit < 0 && cyc >= inj_next) {
        inj_char = uint8_t(uart_in[inj_pos]);
        inj_bit = 0;
        inj_bit_end = cyc + bit_clks;
        top->uart0_rx = 0;
      } else if (inj_bit >= 0 && cyc >= inj_bit_end) {
        inj_bit++;
        inj_bit_end = cyc + bit_clks;
        if (inj_bit <= 8) top->uart0_rx = (inj_char >> (inj_bit - 1)) & 1;
        else if (inj_bit == 9) top->uart0_rx = 1;     // stop bit
        else { inj_bit = -1; inj_pos++; inj_next = cyc + uart_gap; }
      }
    }
    // display pins
    const bool de = top->lcd_de, vs = top->lcd_vs;
    if (de) {
      if (px < kW && py < kH)
        fb[py * kW + px] = uint16_t(top->lcd_r << 11 | top->lcd_g << 5 | top->lcd_b);
      px++;
      frame_has_pixels = true;
    }
    if (prev_de && !de) { px = 0; py++; }
    if (prev_vs && !vs) {                       // vsync (active low) starts: frame complete
      if (frame_has_pixels) {
        frames++;
        if (!fb_pending.empty()) {
          const std::string path = fbprefix + fb_pending + ".png";
          std::fprintf(stderr, "\ncx1_tb: frame %d -> %s (%s)\n", frames, path.c_str(),
                       write_png(path, fb) ? "ok" : "write failed");
          fb_pending.clear();
        }
      }
      px = 0; py = 0; frame_has_pixels = false;
    }
    prev_de = de; prev_vs = vs;

    top->clk = 0;
    top->eval();
#if VM_TRACE
    if (tfp && cyc >= wave_from && cyc <= wave_to) {
      tfp->dump(2 * cyc + 1);
    }
#endif
  }
  if (!line.empty()) on_line(line);
#if VM_TRACE
  if (tfp) tfp->close();
#endif

  const double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  const uint32_t viol = top->sdram_viol;
  if (exit_code == 0 && viol) { exit_code = 3; why = "FAIL (SDRAM model violations)"; }
  std::fprintf(stderr, "\ncx1_tb: %s after %llu cycles (%.3f ms at 25 MHz), %.1f s wall, %.0f cycles/s, "
               "%d frames, %u SDRAM violations\n", why, (unsigned long long)cyc, cyc / 25e3, secs,
               cyc / (secs > 0 ? secs : 1), frames, viol);
  if (exit_code != 0) {
    std::fprintf(stderr, "cx1_tb: hart 0 pc=0x%llx priv=%u mcause=0x%llx mepc=0x%llx mtval=0x%llx\n",
                 (unsigned long long)top->h0_pc, top->h0_priv, (unsigned long long)top->h0_mcause,
                 (unsigned long long)top->h0_mepc, (unsigned long long)top->h0_mtval);
    for (auto& t : trace)
      std::fprintf(stderr, "  retire @%llu pc=0x%llx\n", (unsigned long long)t.first,
                   (unsigned long long)t.second);
  }
  if (logf) std::fclose(logf);
  top->final();
  return exit_code;
}
