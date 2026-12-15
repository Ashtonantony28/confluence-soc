#!/usr/bin/env python3
"""Cross-check docs/computer/cx1-periph.dtsi against rtl/pkg/cx_periph_pkg.sv (no dtc needed):
every node's base address and PLIC interrupt must match the package's memory map and sources."""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
pkg = (ROOT / "rtl/pkg/cx_periph_pkg.sv").read_text()
dts = (ROOT / "docs/computer/cx1-periph.dtsi").read_text()


def const(name):
    m = re.search(rf"\b{name}\s*=\s*(?:32'h)?([0-9A-Fa-f_]+)", pkg)
    assert m, name
    v = m.group(1).replace("_", "")
    return int(v, 16) if "32'h" in m.group(0) else int(v)


EXPECT = {  # dts node -> (package base constant, package PLIC source constant or None)
    "timer@2000000": ("CLINT_BASE", None), "interrupt-controller@c000000": ("PLIC_BASE", None),
    "serial@10000000": ("UART0_BASE", "SRC_UART0"), "serial@10001000": ("UART1_BASE", "SRC_UART1"),
    "spi@10010000": ("SPI0_BASE", "SRC_SPI0"), "spi@10011000": ("SPI1_BASE", "SRC_SPI1"),
    "spi@10012000": ("SPI2_BASE", "SRC_SPI2"), "i2c@10020000": ("I2C0_BASE", "SRC_I2C0"),
    "gpio@10030000": ("GPIO_BASE", "SRC_GPIO0"), "test@10040000": ("SYSCTL_BASE", "SRC_DMAERR"),
    "display@10050000": ("DISP_BASE", "SRC_DISP"), "mailbox@10070000": ("HART1_BASE", "SRC_MBOX"),
    "i2s@10080000": ("I2S_BASE", "SRC_I2S"),
}
errors = []
for node, (base_c, src_c) in EXPECT.items():
    m = re.search(rf"{re.escape(node)}\s*\{{(.*?)\n\t\t\}};", dts, re.S)
    if not m:
        errors.append(f"{node}: missing")
        continue
    body = m.group(1)
    reg = re.search(r"reg = <0x0 (0x[0-9a-f]+)", body)
    if not reg or int(reg.group(1), 16) != const(base_c):
        errors.append(f"{node}: reg != {base_c}")
    if src_c:
        irq = re.search(r"^\s*interrupts = <(\d+)>", body, re.M)
        if not irq or int(irq.group(1)) != const(src_c):
            errors.append(f"{node}: interrupts != {src_c}")
for name, src in (("usb@0", "SRC_USB"), ("ethernet@1", "SRC_ETH")):
    m = re.search(rf"{re.escape(name)}\s*\{{(.*?)\}};", dts, re.S)
    if not m or f"interrupts = <{const(src)}>" not in m.group(1):
        errors.append(f"{name}: interrupts != {src}")
gp = re.search(r"gpio@10030000.*?interrupts = (.*?);", dts, re.S).group(1)
gpio_irqs = [int(x) for x in re.findall(r"<(\d+)>", gp)]
want = [const("SRC_GPIO0")] + [const("SRC_GPIO1") + p - 1 for p in range(1, const("GPIO_N"))]
if gpio_irqs != want:
    errors.append(f"gpio interrupts {gpio_irqs} != {want}")
if f"riscv,ndev = <{const('PLIC_NSRC')}>" not in dts:
    errors.append("plic riscv,ndev")
print("\n".join(errors) if errors else f"cx1-periph.dtsi matches cx_periph_pkg ({len(EXPECT)} nodes)")
sys.exit(1 if errors else 0)
