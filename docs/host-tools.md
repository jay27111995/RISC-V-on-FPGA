# Host Tools

Everything in `host/` talks to the SoC through one BAR access layer
(`host/src/pcie_vfio.c`). That layer has two backends:

| Device argument            | Backend                                                 |
|----------------------------|---------------------------------------------------------|
| `0000:b1:00.0` (PCI addr)  | Real FPGA through VFIO (needs `sudo` and the IOMMU group) |
| `sim` or `sim:<socket>`    | Co-simulation: `tb/sim_server` over a UNIX socket       |

The tools themselves do not change. Every tool can be pointed at the RTL
simulation instead of the board (see [Simulation](simulation.md)).

## Building

```bash
cd host && ./build.sh       # → host/bin/*
```

## Tools

| Tool            | Purpose                                          | Self-checking |
|-----------------|--------------------------------------------------|---------------|
| `elf_loader`    | Load an ELF (and optionally run it)              | -             |
| `uart_console`  | Start the CPU, bridge the virtual UART to the terminal | -       |
| `riscv_host`    | 22 hand-assembled RV32I/M instruction tests      | yes           |
| `test_sniffer`  | Bus sniffer capture/clear/write-data tests       | yes           |
| `test_logger`   | CPU logger IFETCH/DLOAD/DSTORE capture tests     | yes           |
| `test_programs` | Runs `sum`, `factorial`, `hello_sum` ELFs over the UART | yes    |

Self-checking tools exit 0 on success and print `PASS`/`FAIL` per test.

### elf_loader

```bash
sudo host/bin/elf_loader <prog.elf> <pci_addr> <iommu_group> [run_ms] [--no-run]
sudo host/bin/elf_loader sw/build/hello_sum.elf 0000:b1:00.0 12
host/bin/elf_loader sw/build/hello_sum.elf sim 0 --no-run
```

1. Stops and resets the CPU, fills IMEM with EBREAK and DMEM with zeros.
2. Writes executable sections to IMEM and `.rodata`/`.data`/`.bss` to DMEM.
   The VMA is 0x1000xxxx and the DMEM offset is taken from the low 16 bits.
3. Clears the UART ring pointers.
4. Without `--no-run`: runs the CPU for `run_ms` (default 10), stops it and
   prints PC, cycles, instructions and TX_HEAD/TX_TAIL. The test runner uses
   `--no-run`, so `uart_console` starts the program and sees all of its output.

### uart_console

```bash
sudo host/bin/uart_console <pci_addr> <iommu_group>
host/bin/uart_console sim 0
```

Clears the ring pointers, sets CTRL.RUN, then loops: drain the TX ring to
stdout, and forward printable keys (ASCII 32-126) into the RX ring. Ctrl-C
exits. Characters are echoed locally only when stdin is a TTY. With piped
input (test runners) the output is exactly what the CPU printed.

Enter is not forwarded. `scanf("%d")` ends a number at the first non-digit,
so type a space after it.

### riscv_host, test_sniffer, test_logger, test_programs

```bash
sudo host/bin/riscv_host 0000:b1:00.0 12
host/bin/riscv_host sim 0
```

All of them take `<pci_addr|sim> <iommu_group>`.

## Library (`host/include`, `host/src`)

| File            | Contents                                                       |
|-----------------|----------------------------------------------------------------|
| `pcie_vfio.[ch]`| `vfio_init`, `read64/write64`, `read32/write32`, sim backend, `host_usleep` |
| `riscv_lib.[ch]`| BAR map, IMEM/DMEM access, CPU control, sniffer/logger decode, `load_elf_file`, UART helpers, instruction disassembler |
| `riscv_tests.h` | Hand-assembled test programs used by `riscv_host` and `tb_host_sim` |
| `sim_protocol.h`| Wire format shared with `tb/sim_server.cpp`                    |

Notes:

- **32-bit writes are read-modify-write.** `write32()` reads the 64-bit pair,
  replaces one half, and writes both halves back. Never let the CPU and the
  host each own one half of the same 64-bit word.
- **`usleep` in co-simulation.** `pcie_vfio.h` maps `usleep()` to
  `host_usleep()`. On hardware that is a real sleep. In co-sim it advances the
  simulated clock by `us * RISCV_SIM_MHZ` cycles, so delays like "run for 10 ms"
  mean the same amount of CPU time in both worlds.

UART helpers (`riscv_lib.h`):

```c
uart_reset();                                    // clear ring pointers
uart_send("10 ");                                // type into the RX ring
int n = uart_read_until(buf, sizeof buf, "===END===", 2000);  // host-ms timeout
```

## PCIe / VFIO Setup

```bash
PCI=0000:b1:00.0
echo $PCI | sudo tee /sys/bus/pci/devices/$PCI/driver/unbind 2>/dev/null
echo vfio-pci | sudo tee /sys/bus/pci/devices/$PCI/driver_override
echo $PCI | sudo tee /sys/bus/pci/drivers/vfio-pci/bind
GRP=$(basename $(readlink /sys/bus/pci/devices/$PCI/iommu_group))   # e.g. 12
```

Only one process can own the VFIO group at a time. If a tool reports
`Failed to open VFIO group`, a leftover `uart_console` is probably still
running:

```bash
sudo killall -9 uart_console; sudo fuser -k -9 /dev/vfio/$GRP
```
