# RISC-V on FPGA

A RV32IMA RISC-V SoC on an Intel Agilex 7 FPGA. The host loads programs over a
PCIe BAR, controls the CPU, and talks to it through a virtual UART. The same
host tools also run against a Verilator co-simulation of the RTL.

## Features

- **RV32IMA + Zicsr**, M-mode: ECALL/EBREAK/MRET/WFI/FENCE, timer interrupts, precise traps
- **6-stage pipeline** (IF → ID → EX1 → EX2 → MEM → WB) at 500 MHz
- **128 KB IMEM / 32 KB DMEM**, loaded from the host with `elf_loader`
- **Virtual UART** over DMEM ring buffers, with printf/scanf in a small header-only libc
- **Zephyr 3.6** boots on the board (out-of-tree port, see docs/zephyr.md)
- **PLIC stub** at 0x0C000000
- **Two debug loggers**: host bus sniffer and CPU memory-access logger
- **Co-simulation**: every host tool and SW test runs unchanged against the RTL (`sim` instead of a PCI address)

## Quick Start

### Simulation (no hardware needed)

```bash
./run_tests.py --sim                 # build host + sw + sim_server, run all 25 tests
./run_tests.py --sim --skip-build -j 8
tb/run_unit_tests.sh                 # 13 Verilator unit/SoC benches
```

### Hardware

```bash
host/build.sh && sw/build_all.sh
sudo host/bin/elf_loader sw/build/hello_sum.elf 0000:b1:00.0 12 --no-run
sudo host/bin/uart_console 0000:b1:00.0 12
./run_tests.py --skip-build          # SW test suite on the board
./run_tests.py --skip-build --host   # self-checking host programs on the board
```

The same in co-simulation:

```bash
tb/build_sim_server.sh && tb/sim_server &
host/bin/elf_loader sw/build/hello_sum.elf sim 0 --no-run
host/bin/uart_console sim 0
```

## Documentation

| Document | Description |
|----------|-------------|
| [Architecture](docs/architecture.md) | System overview, memory maps, pipeline, hazards |
| [RTL Modules](docs/rtl-modules.md) | Each RTL module: decode, CSRs, traps, loggers |
| [Host Tools](docs/host-tools.md) | elf_loader, uart_console, test programs, VFIO setup |
| [Software](docs/software.md) | Toolchain, runtime model, libc, test programs |
| [Simulation](docs/simulation.md) | Co-simulation, test runner, unit benches, debugging |
| [FPGA Build](docs/fpga-build.md) | Building, programming, bring-up checklist |
| [Zephyr](docs/zephyr.md) | Zephyr RTOS port: build, run, how it maps onto the hardware |
| [Dev Guide](docs/dev-guide.md) | Development flow, rules, known issues |
| [Changelog](CHANGELOG.md) | Changes and test status per revision |

## Project Structure

```
├── rtl/              # SystemVerilog RTL + Platform Designer / Quartus files
├── tb/               # Verilator benches, sim_server (co-sim), run_unit_tests.sh
├── host/             # Host tools + BAR library (VFIO and sim backends)
├── sw/               # Bare-metal programs, libc headers, start.S, link.ld
├── docs/             # Documentation
├── run_tests.py      # Test runner (hardware or --sim)
├── build_fpga.sh     # Bitstream build
└── *.sof             # Bitstream (0x05)
```

## Memory Map (BAR2)

| Offset            | Region       | Description                          |
|-------------------|--------------|--------------------------------------|
| 0x00000 - 0x000FF | Control      | CTRL, STATUS, PC, perf counters      |
| 0x20000 - 0x3FFFF | IMEM         | 128 KB instruction memory            |
| 0x40000 - 0x40FFF | Bus sniffer  | 32-entry host access log             |
| 0x50000 - 0x50FFF | CPU logger   | 256-entry CPU access log             |
| 0x80000 - 0x87FFF | DMEM         | 32 KB data memory (CPU: 0x10000000)  |

## ISA Support

| Extension | Instructions | Status |
|-----------|--------------|--------|
| RV32I | ADD, SUB, AND, OR, XOR, SLL, SRL, SRA, SLT(U), loads/stores (B/H/W), branches, JAL(R), LUI, AUIPC | Done |
| M | MUL, MULH, MULHSU, MULHU, DIV, DIVU, REM, REMU | Done |
| A | LR.W, SC.W | Done |
| Zicsr | CSRRW, CSRRS, CSRRC, CSRRWI, CSRRSI, CSRRCI | Done |
| Machine mode | ECALL, EBREAK, MRET, WFI, FENCE, FENCE.I | Done |

## Specs

| Feature | Value |
|---------|-------|
| ISA | RV32IMA |
| Pipeline | 6-stage |
| Clock | 500 MHz (timing closes at ~392 MHz today, see TODO) |
| IMEM / DMEM | 128 KB / 32 KB |
| Target | Intel Agilex 7 (AGIB027R29A1E1VB) |
| Interface | PCIe Gen4 x16 |

## Test Status

| Suite | Result |
|-------|--------|
| Unit benches (`tb/run_unit_tests.sh`) | 14/14 PASS |
| Co-simulation (`run_tests.py --sim`) | 32/32 PASS (incl. 6 Zephyr test apps) |
| Hardware (0x06) | 25/25 PASS, Zephyr boots (see CHANGELOG) |

## TODO

- [ ] Build and validate a bitstream with the trap/store/PLIC fixes
- [ ] Integrate the riscv-arch-test compliance suite (through co-sim)
- [ ] Close timing at 500 MHz (Fmax 392 MHz in 0x06; multiplier, divider, IMEM→regfile, logger paths)
- [x] Zephyr RTOS boots (hello world), see docs/zephyr.md
- [ ] Zephyr: AMO instructions or IMEM data port for a stock rv32ima/XIP build

## License

MIT

## Acknowledgments

This project was developed with AI assistance (Claude/Kiro).
