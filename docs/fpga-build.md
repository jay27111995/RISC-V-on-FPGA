# FPGA Build

## Prerequisites

- Intel Quartus Prime Pro with Agilex 7 support. `rtl/pcie_ed.tcl` references
  IP from Quartus 25.3 (`/proj/tools_altera/installs/quartus/25.3.0.109`).
- `qsys-script`, `qsys-generate`, `quartus_sh` on `PATH`
- Board: Agilex 7 AGIB027R29A1E1VB with PCIe to the host, plus JTAG for programming

## Building

```bash
./build_fpga.sh 0x06          # revision ID: 8-bit hex, shown in PCI config space
```

| Step | Action                                                                |
|------|-----------------------------------------------------------------------|
| 1    | `rm -rf build/`, copy `rtl/*` into `build/`                           |
| 2    | Put the revision ID into `pcie_ed.tcl`, run `qsys-script` → `pcie_ed.qsys` |
| 3    | `qsys-generate` → `ip/pcie_ed/` (PCIe subsystem + `axi_core_hw` component) |
| 4    | `quartus_sh --flow compile pcie_ed` using `rtl/pcie_ed.qsf`           |
| 5    | Copy the result to `riscv-soc-revid-<rev>-git-<describe>-md5-<md5>.sof` at the repo root |

Every `rtl/*.sv` file ends up in the project directory, and Quartus resolves
the sub-modules (`dmem`, `plic_stub`, `multiplier`, ...) from there, even
though `axi_core_hw.tcl` only lists the top few files. **A new RTL file
therefore just needs to live in `rtl/`.**

Bump the revision ID for every bitstream you keep, so you can tell from
`lspci` which build is loaded.

| Rev  | Contents                                                     |
|------|--------------------------------------------------------------|
| 0x01 | First working RV32I SoC                                      |
| 0x04 | ECALL / WFI / FENCE                                          |
| 0x05 | A extension (LR/SC). **Checked-in SOF.** Built from 616cc9d, before the PLIC stub. |
| next | PLIC stub + trap-drain + store-collision + PLIC-alias fixes (not built yet) |

## Programming

The procedure is the same as for the PCIe-to-AXI bridge on this host:

```bash
export PCIE_EP=0000:b1:00.0
export PCIE_RP=0000:b0:02.0     # root port above the FPGA (check with lspci -t)

# 1. Detach the endpoint and disable the link
echo 1 | sudo tee /sys/bus/pci/devices/${PCIE_EP}/remove 2>/dev/null || true
sudo setpci -s ${PCIE_RP} CAP_EXP+0x10.B=0x50

# 2. Program
quartus_pgm -c 1 -m JTAG -o "p;riscv-soc-revid-0x05-git-616cc9d-md5-f5c6db2a46556ed7a33e4216d19728c4.sof"

# 3. Re-enable the link and rescan
sudo setpci -s ${PCIE_RP} CAP_EXP+0x10.B=0x40
sleep 2
echo 1 | sudo tee /sys/bus/pci/rescan

# 4. Verify, then bind to vfio-pci (see host-tools.md)
lspci -vvs ${PCIE_EP} | grep -E "Rev|LnkSta"
```

## Timing

```bash
cat build/output_files/pcie_ed.sta.summary
```

- One clock domain: `pld_clkout`, constrained at 500 MHz (2 ns). The CPU runs
  on it directly. Build 0x06: Fmax 392 MHz, WNS -0.552 ns, 24k failing
  endpoints - it still passes every test on the board, but has no margin.
- Known critical path: the 32x32 multiplier (README TODO, "add pipeline
  stage"). Check the multiplier and the forwarding muxes into EX1/EX2 first.
- Changes that add logic to the stall/hold network (`stall`, `mem_hold`,
  `trap_drain_stall`) or to the DMEM write enable are worth a timing check
  after a build.

## Bring-up Checklist

After programming a new bitstream:

```bash
host/build.sh
sudo host/bin/riscv_host   0000:b1:00.0 12      # 22/22 PASS
sudo host/bin/test_sniffer 0000:b1:00.0 12
sudo host/bin/test_logger  0000:b1:00.0 12
./run_tests.py --skip-build                     # SW tests
./run_tests.py --skip-build --host              # host programs
```

Compare the results with co-sim on the same commit
(`./run_tests.py --sim --skip-build --jobs 8`). Any difference is a bug, either
in the simulation model or in the hardware.

## Troubleshooting

| Symptom                                   | Check                                            |
|-------------------------------------------|--------------------------------------------------|
| Device missing after programming          | Link re-enabled? `dmesg | tail`, rescan, power cycle |
| All BAR reads return 0xFFFFFFFF...        | Link down or BAR not mapped. Re-bind vfio-pci.   |
| `VFIO group not viable`                   | Another function in the group is not on vfio-pci |
| `Failed to open VFIO group`               | Leftover `uart_console`: `sudo fuser -k -9 /dev/vfio/12` |
| Garbled UART output                       | Old SW/host with TX_TAIL at 0x144: rebuild `sw/` and `host/` together |
