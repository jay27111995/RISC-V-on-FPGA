# Changelog

## Unreleased (0x08)

### Zephyr
- Six self-checking Zephyr test apps (threads, sync, IPC, pipes/poll, timers,
  fatal errors) in `riscv-fpga-zephyr/tests`, run by `run_tests.py`
  (`--zephyr`). All pass in co-sim.
- Zephyr 3.6 boots and runs on the board and in co-sim (`docs/zephyr.md`).
  Port in `riscv-fpga-zephyr`: own SoC (rv32im + C atomics, no AMOs), XIP=n
  layout, `neorv32-machine-timer`, UART tail offsets 0x48/0x148, 500 MHz.

### RTL fixes
- **Load returned the previous store's data.** `mem_load_wait` started
  counting while a load was still in EX2 behind a held pipeline (a CPU store
  waiting for a host DMEM write, from the 0x06 store-collision fix). The
  load then reached MEM with too little wait and captured the store's word.
  Rare (needs a host DMEM write in that exact cycle) but fatal: it corrupted
  a Zephyr thread's switch handle and crashed the first preemptive context
  switch. The counter now starts only when the load actually advances
  (`ex2_load_advances`). Test: `tb/tb_store_load_hostwr` (hundreds of wrong
  loads without the fix, 0 with). **Bitstream 0x07 has this bug.**
- **Interrupt return after a taken branch.** Interrupts are taken with
  EX1/EX2/MEM drained, which is usually right after a branch flush; ID then
  holds a bubble and `mepc` got the flushed wrong-path PC, so MRET resumed
  after the branch. `mepc` is now `id_valid ? id_pc : if_pc`.
  Test: `irq_branch_test` (fails on 0x06, passes now).

### Host / tests
- `tb/sim_server` trace mode (`TRACE=1`): in-simulation ring buffer of
  pipeline state, dumped on an unexpected jump to the boot stub.
- `load_elf_file`: builds IMEM/DMEM images in host memory and writes them
  aligned (sections on 4-mod-8 addresses used to be shifted by 4 bytes);
  bounds checks; UART/timer overlap warning; boot stub at IMEM 0 when the
  entry point is not 0.
- `run_tests.py`: a non-zero `Results: N errors` fails the test even if the
  word FAIL was lost in garbled output.
- `trap_drain_test`: every ECALL declares the registers the handler
  clobbers (failed with GCC, passed with clang by luck).

### Clock
- The CPU clock is `pld_clkout` at **500 MHz**, not 250 (constraint and
  measured BAR latency). Docs, `CLOCK_PERIOD_NS` (now 2) and the co-sim
  default `RISCV_SIM_MHZ` (now 500) corrected. 0x06 closes at 392 MHz.

### Hardware results (0x06, ml-fpga2)
| Suite | Result |
|-------|--------|
| `test_sniffer`, `test_logger`, `riscv_host` (22) | PASS |
| `run_tests.py --sw` | 21/21 |
| `run_tests.py --host` | 4/4 |
| Zephyr `hello` | boots and ticks; first 16 chars lost (interrupt-return bug, fixed for 0x07) |

## 0x06

### Co-simulation framework
- `tb/sim_server`: Verilator model of `axi_core_hw` (the bitstream's user
  top) serving BAR reads and writes over a UNIX socket.
- `host/src/pcie_vfio.c`: a `sim` device argument selects the co-sim
  backend. All host tools run unchanged against RTL. In co-sim, `usleep()`
  advances simulated time (`RISCV_SIM_MHZ`).
- `run_tests.py --sim`: a private `sim_server` per test, parallel `--jobs`,
  scripted UART input (`SW_SPEC`), and the self-checking host programs.
  Python 3.6 compatible.
- `tb/run_unit_tests.sh`: builds and runs all 13 Verilator benches.
- `sw/build.sh`: falls back to LLVM (`clang` + `ld.lld`) when no GNU RISC-V
  toolchain is installed.

### RTL fixes
- **Precise traps.** ECALL, MRET and timer interrupts were taken in ID and
  flushed EX1/EX2, dropping the 1-2 *older* instructions in flight. Examples:
  `addi sp, sp, 16` right before `mret`, or a store right before `ecall`.
  Traps now wait for EX1/EX2/MEM to drain (`trap_drain_stall`).
  New test: `trap_drain_test`.
- **Lost CPU stores.** A CPU store in the same cycle as a host DMEM write was
  silently dropped, because DMEM has one write port and the host has
  priority. The pipeline now holds and retries the store
  (`store_host_conflict`). This was the cause of garbled UART output and
  intermittent `ecall_test` failures.
- **PLIC stub aliasing.** Stores to the PLIC (0x0C000000+) also went to
  DMEM (only `addr[14:2]` is decoded), so Zephyr's PLIC init would overwrite
  DMEM 0x000-0x3FF, including the UART rings. Stores to 0x0C000000-0x0FFFFFFF
  no longer reach DMEM or the timer. New test: `plic_test`.

### SW / host ABI change
- UART TX_TAIL moved 0x144 → 0x148 and RX_TAIL 0x244 → 0x248, so each ring
  pointer has its own 64-bit word. Host 32-bit writes are 64-bit
  read-modify-write and were overwriting the CPU's head pointer.
  **Rebuild `sw/` and `host/` together.**

### Code quality
- `check.sh` (format / lint / build / fix) and `install-hooks.sh` (pre-commit
  runs `./check.sh format`), modelled on PCIe-to-AXI-FPGA.
- All RTL formatted with verible-verilog-format (`.verible-format`).
  `verible-verilog-diff --mode=format` confirms every file is token-identical
  to before, so the change is layout only. The `` `timescale ``/
  `` `default_nettype `` lines in `axi_core_hw.sv` are fenced with
  `verilog_format: off`, because Verible joined them onto one line, which
  breaks compilation. `check.sh format` now elaborates the RTL with Verilator
  to catch this.
- All host and tb C/C++ formatted with clang-format (`.clang-format`).
- Fixed `-Wsign-compare` warnings in `riscv_lib.c`.

### Host tools
- `test_programs` rewritten: runs the `sum`, `factorial` and `hello_sum` ELFs
  over the UART. The old version expected raw `.bin` files that no longer exist.
- `riscv_lib`: `load_elf_file()` (moved from `elf_loader`), `uart_reset/getc/putc/send/read_until`.
- `uart_console`: drains the whole TX ring per poll, and echoes locally only
  when stdin is a TTY.

### Test results (co-sim, this branch)
| Suite                                   | Result |
|-----------------------------------------|--------|
| `tb/run_unit_tests.sh`                  | 13/13  |
| `run_tests.py --sim` (`RISCV_SIM_MHZ=5`) | 25/25 |
| `run_tests.py --sim` (`RISCV_SIM_MHZ=500`) | 25/25 |
| Same suite on HEAD before these fixes (018feb8) | 18/25 |
| Same suite on pre-PLIC RTL (dd6342e)    | 18/25  |

Hardware is not re-validated yet: these fixes need a new bitstream.

## 0x05 - A extension
- LR.W / SC.W, `atomic_test`. SOF `riscv-soc-revid-0x05-git-616cc9d-...` (before the PLIC stub).

## 0x04 - System instructions
- ECALL, WFI, FENCE, FENCE.I, timer interrupts.

## 0x01 - First bitstream
- RV32I SoC with PCIe BAR control, ELF loader, virtual UART.
