# Host Tools

Tools that run on the host PC to interact with the FPGA over PCIe, or with
the RTL co-simulation when `sim` is passed instead of the PCI address.
Full reference: [docs/host-tools.md](../docs/host-tools.md).

```bash
sudo ./bin/riscv_host 0000:b1:00.0 12    # hardware
./bin/riscv_host sim 0                   # co-sim (tb/sim_server must be running)
```

## Building

```bash
./build.sh
```

## Tools

### elf_loader
Loads an ELF file to the FPGA, routing sections to correct memories.

```bash
sudo ./bin/elf_loader <program.elf> <pci_addr> <iommu_group>
sudo ./bin/elf_loader ../sw/build/hello_sum.elf 0000:b1:00.0 12
```

- `.text` (code) → IMEM
- `.rodata`, `.data`, `.bss` → DMEM

### uart_console
Interactive UART terminal over PCIe.

```bash
sudo ./bin/uart_console <pci_addr> <iommu_group>
sudo ./bin/uart_console 0000:b1:00.0 12
```

Ctrl-C to exit.

### Self-checking tests (exit 0 = pass)
- `riscv_host` - 22 RV32I/M instruction tests
- `test_sniffer` - Bus sniffer tests
- `test_logger` - CPU logger tests
- `test_programs` - Runs sum/factorial/hello_sum ELFs over the UART

## PCIe Setup

```bash
PCIE_EP=0000:b1:00.0
GRP=12

# Bind to VFIO
echo ${PCIE_EP} | sudo tee /sys/bus/pci/devices/${PCIE_EP}/driver/unbind
echo vfio-pci | sudo tee /sys/bus/pci/devices/${PCIE_EP}/driver_override
echo ${PCIE_EP} | sudo tee /sys/bus/pci/drivers/vfio-pci/bind
```

## UART Memory Map

| DMEM Offset | Description |
|-------------|-------------|
| 0x100-0x13F | TX buffer (16 words) |
| 0x140 | TX_HEAD |
| 0x148 | TX_TAIL (own 64-bit word) |
| 0x200-0x23F | RX buffer (16 words) |
| 0x240 | RX_HEAD |
| 0x248 | RX_TAIL (own 64-bit word) |
