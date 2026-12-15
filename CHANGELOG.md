# Changelog

## Unreleased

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
| `run_tests.py --sim` (`RISCV_SIM_MHZ=250`) | 25/25 |
| Same suite on HEAD before these fixes (018feb8) | 18/25 |
| Same suite on pre-PLIC RTL (dd6342e)    | 18/25  |

Hardware is not re-validated yet: these fixes need a new bitstream.

## 0x05 - A extension
- LR.W / SC.W, `atomic_test`. SOF `riscv-soc-revid-0x05-git-616cc9d-...` (before the PLIC stub).

## 0x04 - System instructions
- ECALL, WFI, FENCE, FENCE.I, timer interrupts.

## 0x01 - First bitstream
- RV32I SoC with PCIe BAR control, ELF loader, virtual UART.
