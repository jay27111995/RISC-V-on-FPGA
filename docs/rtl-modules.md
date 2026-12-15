# RTL Modules

## Overview

```
rtl/
├── axi_core_hw.sv     # Platform Designer component: AXI-Lite slave → SoC
├── bus64to32.sv       # 64-bit host access → two 32-bit accesses
├── bus_sniffer.sv     # Logs host 32-bit accesses (32 entries)
├── riscv_soc.sv       # SoC: control regs, IMEM, pipeline, CSRs, timer, memory muxes
├── decoder.sv         # Instruction decoder (RV32IMA + Zicsr + system)
├── alu.sv             # ALU
├── regfile.sv         # 32 x 32-bit register file
├── multiplier.sv      # 2-cycle pipelined 32x32 multiplier
├── divider.sv         # 32-cycle restoring divider
├── dmem.sv            # 32 KB byte-enabled data memory, CPU + host ports
├── plic_stub.sv       # Stub PLIC at 0x0C000000 (for Zephyr)
├── cpu_logger.sv      # Logs CPU fetches/loads/stores (256 entries)
├── axi_core_hw.tcl    # Platform Designer component definition
├── pcie_ed.tcl        # Platform Designer system (PCIe SS + axi_core_hw)
├── pcie_ed.qsf        # Quartus settings
└── intel_pcie_axi_mcdma_ed.sdc.terp  # Timing constraints
```

Hierarchy:

```
axi_core_hw
├── bus64to32      u_adapter
├── bus_sniffer    u_sniffer
└── riscv_soc      u_soc
    ├── decoder    decoder_inst
    ├── regfile    regfile_inst
    ├── alu
    ├── multiplier
    ├── divider
    ├── dmem       u_dmem
    ├── plic_stub  u_plic
    └── cpu_logger u_cpu_logger
```

## axi_core_hw.sv - PCIe Wrapper

The top of the user logic in the bitstream, and the module that
`tb/sim_server` simulates.

- AXI-Lite slave (`axi_lite_s_*`): 22-bit address, 64-bit data. Reads and
  writes each go through a small FSM (`IDLE → ADDR → WAIT → RESP → DONE`). The
  FSM sends a one-cycle request pulse into `bus64to32` and waits for `out_done`.
- AXI master (`axm_m0_*`): tied off. The CPU cannot do DMA.
- Addresses 0x40000-0x40FFF go to the bus sniffer's own registers. Everything
  else passes through the sniffer into `riscv_soc`.

## bus64to32.sv - Width Adapter

Splits a 64-bit access into two 32-bit accesses:

```
Write: IDLE → W_LO(addr) → W_HI(addr+4) → DONE
Read:  IDLE → R_LO → R_LO_CAP → R_HI → R_HI_CAP → DONE
```

The read path assumes a 1-cycle read latency downstream. A host write
therefore always writes both 32-bit halves, which is why the software layout
gives each UART ring pointer its own 64-bit word (see
[Architecture](architecture.md#dmem-layout-software-convention)).

## riscv_soc.sv - SoC and CPU

Contains the control registers, IMEM, the 6-stage pipeline, the CSR file, the
timer, and the host/CPU read multiplexers.

**Host decode** (20-bit `addr` from the adapter):

| `addr[19:12]` | Target                       |
|---------------|------------------------------|
| 0x00          | Control / perf registers     |
| 0x2x, 0x3x    | IMEM                         |
| 0x50          | CPU logger                   |
| 0x8x          | DMEM                         |

**CPU data decode** (`cpu_dmem_addr = mem_alu_result`):

| Condition                        | Target         |
|----------------------------------|----------------|
| `addr[31:22] == 0x030`           | PLIC stub (stores do not reach DMEM) |
| `addr[15:4] == 0x100` (not PLIC) | Timer          |
| otherwise                        | DMEM (`addr[14:2]`) |

**CSRs:** mstatus (MIE, MPIE), mie, mtvec, mscratch, mepc, mcause, mtval,
mip, mcycle(h), minstret(h).

**Traps:**
- ECALL → mcause 11. Timer interrupt → mcause 0x80000007. Both jump to
  `mtvec` (direct mode only).
- Traps are taken in ID, but only once EX1, EX2 and MEM are empty
  (`trap_drain_stall`), so all older instructions retire first.
- `mepc` holds the ECALL's PC. The handler must add 4 itself.
- MRET restores MIE from MPIE and jumps to `mepc`, with forwarding from
  in-flight `csrw mepc`.

**Timer** (memory mapped, DMEM-relative):

| Offset | Register   | Access |
|--------|------------|--------|
| 0x1000 | MTIME lo   | RO     |
| 0x1004 | MTIME hi   | RO     |
| 0x1008 | MTIMECMP lo| RW     |
| 0x100C | MTIMECMP hi| RW     |

`mtime` counts every running cycle. `mtimecmp` resets to all-ones.

**LR/SC:** single reservation (valid + address). SC.W succeeds if the
reservation is valid and the address matches. Any SC clears it, and so does a
normal store to the reserved address.

## decoder.sv

Combinational decoder. Outputs register indices, the immediate, ALU op,
memory op, branch type and system flags (`ecall`, `ebreak`, `wfi`, `fence`,
`fence_i`, `lr_w`, `sc_w`, `csr_*`). FENCE and FENCE.I are NOPs: there are no
caches, and IMEM is only written by the host while the CPU is stopped.

## multiplier.sv / divider.sv

| Unit       | Latency   | Notes                                                |
|------------|-----------|------------------------------------------------------|
| multiplier | 2 cycles  | MUL, MULH, MULHSU, MULHU                             |
| divider    | 32 cycles | Restoring division. Div-by-zero and overflow follow the RISC-V spec. |

The pipeline holds (`mul_stall`, `div_stall`) until `done`. The multiplier is
one of the failing paths at 500 MHz (see README TODO).

## dmem.sv - Data Memory

8192 x 32-bit, stored as four byte lanes for SB/SH. Two logical ports:

- **CPU port:** registered address, then registered data, so 2 cycles in
  total. The pipeline covers this with a 3-cycle load wait.
- **Host port:** 1-cycle read.

There is a single write port, and host writes take priority. `riscv_soc`
detects a CPU store that collides with a host DMEM write
(`store_host_conflict`) and holds the pipeline, so the store happens one
cycle later instead of being lost.

## plic_stub.sv

Covers 0x0C000000-0x0FFFFFFF (`addr[31:22] == BASE[31:22]`). `hit` and
`rdata` (always 0) are combinational, so they are valid in the same cycle as
the load. Writes are accepted and ignored. That is enough for Zephyr's PLIC
driver to initialise: no sources, nothing pending, and claim returns 0.

## cpu_logger.sv / bus_sniffer.sv - Debug Logs

Both are circular logs of 128-bit entries, read back as four 32-bit words.

| Logger      | Base    | Depth | Captures                                  |
|-------------|---------|-------|-------------------------------------------|
| bus_sniffer | 0x40000 | 32    | Host 32-bit accesses (after bus64to32)    |
| cpu_logger  | 0x50000 | 256   | CPU loads/stores, optionally IMEM fetches |

Register layout (offsets from the base):

| Offset | Name   | Description                                              |
|--------|--------|----------------------------------------------------------|
| 0x00   | COUNT  | Entries logged                                           |
| 0x04   | CYCLE  | Current timestamp                                        |
| 0x08   | CTRL   | [0] enable, [1] clear (self-clearing), [2] log_imem (cpu_logger only) |
| 0x10+  | ENTRY  | Entry *n* at 0x10 + 16*n                                 |

Entry formats:

```
bus_sniffer: [127:96] data | [95:32] timestamp | [19:1] addr | [0] 1=write
cpu_logger:  [127:96] data | [95:32] timestamp | [19:2] addr | [1:0] 0=IFETCH 1=DLOAD 2=DSTORE
```

`host/src/riscv_lib.c` decodes both (`sniffer_dump()`, `cpulog_dump()`).
