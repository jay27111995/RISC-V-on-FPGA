# Development Guide

## Code Formatting and Checks

```bash
./check.sh              # everything: format, warnings, lint, host + sw build
./check.sh format       # formatting only (what the pre-commit hook runs)
./check.sh fix          # auto-format C/C++ and RTL in place
./check.sh lint         # gcc -Wall -Wextra -Werror on host/src + verible lint
./install-hooks.sh      # install the pre-commit hook (once per clone)
```

| Files                         | Tool                                       | Config           |
|-------------------------------|--------------------------------------------|------------------|
| `host/src`, `host/include`, `tb/*.cpp` | clang-format                      | `.clang-format` (LLVM, 4-space, 100 col) |
| `rtl/*.sv`                    | verible-verilog-format 0.0-3752-g8b64887e  | `.verible-format` (4-space, 100 col) |
| `rtl/*.sv` lint (advisory)    | verible-verilog-lint                       | `.verible-lint`  |
| all of the above + `*.sh`, `run_tests.py` | trailing whitespace, `py_compile` | -           |

Verible is picked up from `PATH` (`module load verible/0.0-3752-g8b64887e`)
and falls back to the vbuild install path.

After `./check.sh fix`, re-run the tests. To confirm that a reformat of the
RTL changed layout only:

```bash
verible-verilog-diff --mode=format old.sv rtl/new.sv   # exit 0 = token-identical
```

Lint is advisory: findings are printed but do not fail `check.sh`. What
remains is `case-missing-default` in case statements that already assign
defaults beforehand.

**Verible pitfall:** this Verible version joins consecutive compiler
directives onto one line (`` `timescale 1 ps / 1 ps `default_nettype none ``).
The result is token-identical, so `verible-verilog-diff` and `--verify` both
accept it, but directives are line-based, so Verilator and Quartus reject
it. Put such lines between `// verilog_format: off` and
`// verilog_format: on` (see the top of `axi_core_hw.sv`). `./check.sh format`
guards against this twice: a joined-directive grep, and a
`verilator --lint-only` elaboration of the whole RTL.

## Development Flow

For any RTL, host or SW change:

```
1. Change the code
2. Add or extend a test that fails without the change (unit bench or sw/examples)
3. ./check.sh fix && ./check.sh                 # format + warnings + build
4. tb/run_unit_tests.sh                         # Level 1-2
5. ./run_tests.py --sim                         # Level 3: co-sim, builds everything
6. RISCV_SIM_MHZ=500 ./run_tests.py --sim --skip-build --jobs 8   # second timing regime
7. Build the bitstream, program it, run ./run_tests.py on hardware
8. Update docs/ and CHANGELOG.md
9. Commit (the pre-commit hook runs ./check.sh format)
```

Steps 3-6 need no hardware and take about a minute with `--jobs 8`.

## Test Hierarchy

### Level 1: Module Unit Tests

| Bench          | Module      |
|----------------|-------------|
| tb_dmem        | dmem.sv     |
| tb_plic_stub   | plic_stub.sv|
| tb_bus64to32   | bus64to32.sv|
| tb_bus_sniffer | bus_sniffer.sv |
| tb_cpu_logger  | cpu_logger.sv |

Update these when you change a module's ports or behaviour.

### Level 2: SoC Tests

`tb_riscv_soc`, `tb_pipeline`, `tb_csr_test`, `tb_atomic*`,
`tb_rv32im_comprehensive` drive `riscv_soc` directly. `tb_axi_core` and
`tb_host_sim` drive it through the AXI-Lite wrapper.

### Level 3: Co-Simulation

The real host tools and SW run against `tb/sim_server`. This is the level
that catches host/CPU interaction bugs: ring-buffer races, lost stores, BAR
map mismatches. It also runs the self-checking host programs. See
[Simulation](simulation.md).

### Level 4: Hardware

`./run_tests.py` (SW) and `./run_tests.py --host` (host programs) on the
board. Results must match Level 3.

## Command Summary

```bash
# Build
host/build.sh                  # host tools → host/bin
sw/build_all.sh                # all examples → sw/build
tb/build_sim_server.sh         # co-sim server → tb/sim_server
./build_fpga.sh 0x06           # bitstream

# Test
tb/run_unit_tests.sh                       # 13 Verilator benches
./run_tests.py --sim                       # 25 co-sim tests (builds first)
./run_tests.py --sim --skip-build --jobs 8 # fast re-run
./run_tests.py --sim -t trap_drain_test -v # single test, verbose
./run_tests.py                             # hardware SW tests
./run_tests.py --host                      # hardware host programs
```

## Example: Adding a Memory-Mapped Peripheral

Take the PLIC stub as the example.

1. **RTL:** add `rtl/my_periph.sv` and instantiate it in `riscv_soc.sv`
   next to `u_plic`.
   - Add the read data to `mem_load_data_raw`.
   - **Keep its stores out of DMEM.** DMEM decodes only `addr[14:2]`, so
     every store you don't gate (like `cpu_is_plic_addr`) also overwrites
     `DMEM[addr & 0x7FFF]`.
   - Make sure the timer decode (`is_timer_addr`, low bits only) does not
     match your range either.
2. **Unit bench:** `tb/tb_my_periph.cpp`, registered in `tb/run_unit_tests.sh`
   (`BENCH` + `ORDER`).
3. **SW test:** `sw/examples/my_periph_test.c`. Include a canary check that
   your stores don't alias into DMEM. Add it to `run_tests.py`.
4. **Run** levels 1-3, then hardware.
5. **Docs:** CPU memory map in `docs/architecture.md`, module section in
   `docs/rtl-modules.md`.

## Rules Learned the Hard Way

- **Host and CPU must never share a 64-bit word that both write.** Host
  32-bit writes are read-modify-write of 64 bits, so a host write to one half
  also writes back a stale copy of the other half. This is why TX_TAIL and
  RX_TAIL are at 0x148 and 0x248.
- **Traps must not flush older instructions.** ECALL/MRET/interrupts are
  taken in ID, while EX1/EX2/MEM still hold older instructions. They now wait
  for those to drain (`trap_drain_stall`). `trap_drain_test` guards this.
- **CPU stores must not be dropped when the host writes DMEM.** DMEM has one
  write port and the host has priority. A colliding CPU store now holds the
  pipeline for a cycle (`store_host_conflict`). Co-sim at `RISCV_SIM_MHZ=5`
  stresses this.
- **Co-sim time is not wall-clock time.** Host-side `usleep()` advances the
  model. Don't busy-wait on `time()` in host tools, use `usleep()`.

## Code Style

- Formatting is enforced by `./check.sh` (see above). Don't hand-align
  anything the formatter will undo.
- RTL: keep comments that explain *why*, especially for hazards and timing.
- Python: PEP 8, 110 columns. Python 3.6 compatible, because the system
  `python3` is 3.6: no `capture_output` or `text=` in `subprocess`.

## Common Issues

| Issue                                       | Fix                                        |
|---------------------------------------------|--------------------------------------------|
| `verilator: command not found`              | `module load verilator/5.024`. Scripts also fall back to the vbuild path. |
| `No RISC-V toolchain found`                 | Install the GNU toolchain, or make sure `clang` + `ld.lld` exist |
| Undefined module in Verilator build         | Add the `.sv` to `build_sim_server.sh` and `run_unit_tests.sh` |
| Co-sim test hangs                           | Interactive program without an `SW_SPEC` input |
| Hardware passes, co-sim fails (or the reverse) | Investigate: one of them models something wrong |

## Known Issues / TODO

- [ ] **New bitstream needed.** The checked-in 0x05 SOF predates the PLIC
      stub and the trap/store fixes in this branch.
- [ ] **Timing closure** at 500 MHz: 0x06 reaches 392 MHz (WNS -0.55 ns). Failing
      paths: multiplier, divider, IMEM→regfile, reset/CPU-logger fan-out,
      bus64to32 read path. Options: CPU on a divided clock (needs CDC) or
      pipelining those paths.
- [ ] **riscv-arch-test** integration. `riscv-arch-test/` is checked out
      but not wired up. Co-sim is the natural harness: load the ELF, run
      to EBREAK, dump the signature region over the BAR.
- [ ] **Timer window inside DMEM** (offset 0x1000-0x100F). Data linked there
      reads mtime instead. Moving the timer to a CLINT-style address
      (e.g. 0x02000000) would free it, but that changes the SW ABI.
- [ ] **Perf counters count held cycles.** INSTRS counts WB-valid cycles,
      LOADS counts MEM-valid cycles, so stalls inflate both.
- [ ] **Zephyr board support.**
