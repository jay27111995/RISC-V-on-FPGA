# Architecture

## Overview

A single-hart RV32IMA RISC-V CPU running on an Intel Agilex 7 FPGA, controlled
entirely from the host over PCIe. The host loads programs into the CPU's
instruction and data memories through a BAR, starts and stops the CPU, and talks
to the running program through a virtual UART: ring buffers in DMEM that both
the CPU and the host poll.

There is no boot ROM and no flash. Everything the CPU runs gets there through a
BAR write from `host/bin/elf_loader`.

```mermaid
flowchart LR
    subgraph Host[Host PC]
        LOADER[elf_loader]
        CONSOLE[uart_console]
        TESTS[riscv_host / test_*]
    end

    subgraph FPGA[Agilex 7 FPGA]
        PCIE[PCIe SS<br/>Gen4 x16]
        AXIL[axi_core_hw<br/>AXI-Lite slave]
        B64[bus64to32]
        SNIFF([bus_sniffer])

        subgraph SOC[riscv_soc]
            CTRL[Control / perf<br/>registers]
            IMEM[IMEM 128KB]
            DMEM[DMEM 32KB]
            CPU[6-stage RV32IMA<br/>pipeline]
            CSR[CSRs + timer]
            PLIC[plic_stub]
            LOG([cpu_logger])
        end
    end

    LOADER & CONSOLE & TESTS <-->|BAR2 MMIO<br/>64-bit| PCIE
    PCIE <--> AXIL --> B64 --> SNIFF --> SOC
    CPU --> IMEM
    CPU <--> DMEM
    CPU <--> CSR
    CPU <--> PLIC
    CPU -.-> LOG
```

Data path for a host access:

1. The host does a 64-bit MMIO read or write to BAR2. VFIO maps it, see `host/src/pcie_vfio.c`.
2. The Intel PCIe subsystem turns it into an AXI-Lite transaction on `axi_core_hw`.
3. `bus64to32` splits it into two 32-bit accesses: low word at `addr`, high word at `addr+4`.
4. `bus_sniffer` records each 32-bit access, then passes it on to `riscv_soc`.
5. `riscv_soc` decodes the address: control registers, IMEM, DMEM or the CPU logger.

## Host Memory Map (BAR2)

| Offset            | Size   | Region        | Description                                   |
|-------------------|--------|---------------|-----------------------------------------------|
| 0x00000 - 0x000FF | 256 B  | Control       | CTRL, STATUS, PC, performance counters        |
| 0x20000 - 0x3FFFF | 128 KB | IMEM          | Instruction memory (host R/W, CPU fetch)      |
| 0x40000 - 0x40FFF | 4 KB   | Bus sniffer   | Log of host 32-bit accesses (32 entries)      |
| 0x50000 - 0x50FFF | 4 KB   | CPU logger    | Log of CPU loads/stores/fetches (256 entries) |
| 0x80000 - 0x87FFF | 32 KB  | DMEM          | Data memory (host R/W, CPU R/W)               |

### Control Registers

| Offset | Name     | Access | Description                                          |
|--------|----------|--------|------------------------------------------------------|
| 0x00   | CTRL     | RW     | [0] RUN, [1] RESET (self-clearing; also clears HALTED) |
| 0x08   | STATUS   | RO     | [0] RUNNING, [1] HALTED (EBREAK reached WB)          |
| 0x10   | PC       | RO     | Current fetch PC                                     |
| 0x20   | CYCLES   | RO/W   | Cycles while running. Writing clears all counters.   |
| 0x24   | INSTRS   | RO     | Instructions retired                                 |
| 0x28   | STALLS   | RO     | Stall cycles                                         |
| 0x2C   | BRANCHES | RO     | Branches executed                                    |
| 0x30   | BR_TAKEN | RO     | Branches taken                                       |
| 0x34   | LOADS    | RO     | Loads                                                |
| 0x38   | STORES   | RO     | Stores                                               |

## CPU Memory Map

The CPU has separate instruction and data ports (Harvard).

| CPU address             | Target          | Notes                                                    |
|-------------------------|-----------------|----------------------------------------------------------|
| 0x00000000 - 0x0001FFFF | IMEM            | Instruction fetch only                                   |
| 0x10000000 - 0x10007FFF | DMEM            | Only `addr[14:2]` is decoded; the linker uses 0x1000_0000 |
| DMEM + 0x1000 - 0x100F  | CLINT-style timer | MTIME lo/hi (RO), MTIMECMP lo/hi (RW)                  |
| 0x0C000000 - 0x0FFFFFFF | PLIC stub       | Reads return 0, writes are ignored (see `plic_stub.sv`)  |

### DMEM Layout (software convention)

| DMEM offset   | Use                                                       |
|---------------|-----------------------------------------------------------|
| 0x000 - 0x0FF | Free (scratch for hand-written test programs)             |
| 0x100 - 0x13F | UART TX ring: 16 words, one char per word (CPU → host)    |
| 0x140         | TX_HEAD, written by the CPU                               |
| 0x148         | TX_TAIL, written by the host                              |
| 0x200 - 0x23F | UART RX ring: 16 words (host → CPU)                       |
| 0x240         | RX_HEAD, written by the host                              |
| 0x248         | RX_TAIL, written by the CPU                               |
| 0x400 - ...   | `.rodata`, `.data`, `.bss`, then a 2 KB stack (`sw/src/link.ld`) |
| 0x1000 - 0x100F | Timer registers. Do not place data here.                |

Each ring pointer gets its own 64-bit word. The host can only write 64 bits at a
time, so it updates a 32-bit pointer by reading the pair, changing one half, and
writing the pair back. If TX_HEAD and TX_TAIL shared a 64-bit word, the host's
write of TX_TAIL would also write back a stale TX_HEAD and drop characters the
CPU had just queued.

## Pipeline

```
IF → ID → EX1 → EX2 → MEM → WB
```

| Stage | Work                                                                  |
|-------|-----------------------------------------------------------------------|
| IF    | Fetch from IMEM (combinational read at `if_pc`)                       |
| ID    | Decode, register file read. ECALL, MRET and interrupts are taken here. |
| EX1   | Operand forwarding, CSR read                                          |
| EX2   | ALU, start of multiplier/divider, LUI/AUIPC                           |
| MEM   | Branch resolution, loads/stores, CSR write, LR/SC reservation         |
| WB    | Load extraction and sign extension, register write                    |

Hazards and how they are handled:

| Hazard                         | Handling                                                    |
|--------------------------------|-------------------------------------------------------------|
| RAW between ALU ops            | Forwarding into EX1                                         |
| Load-use                       | Stall ID while the load is in EX1/EX2/MEM                   |
| DMEM read latency              | Pipeline holds 3 cycles while load data arrives             |
| MUL / DIV                      | Pipeline holds (2 cycles for MUL, about 32 for DIV)         |
| Taken branch / jump            | Resolved in MEM, younger instructions flushed               |
| ECALL / MRET / timer interrupt | ID stops issuing until EX1/EX2/MEM have drained, then traps |
| CPU store vs host DMEM write   | Pipeline holds; the store is retried the next cycle         |
| WFI                            | Stalls until `mip & mie != 0`                               |

## Clocking and Reset

- Single clock domain: the PCIe subsystem's `pld_clkout` at 500 MHz. The CPU
  runs on the same clock (`cpu_clk` on `axi_core_hw` is unused).
- `rst` from the PCIe subsystem resets everything.
- `CTRL.RESET` resets only the CPU pipeline, CSRs, timer and performance
  counters. IMEM and DMEM keep their contents.

## Key Specs

| Parameter        | Value                               |
|------------------|-------------------------------------|
| ISA              | RV32IMA + Zicsr, M-mode only        |
| Clock            | 500 MHz (constraint; Fmax 392 MHz)  |
| IMEM / DMEM      | 128 KB / 32 KB (M20K)               |
| Host interface   | PCIe Gen4 x16, BAR2, 64-bit MMIO    |
| Target           | Agilex 7 AGIB027R29A1E1VB           |
