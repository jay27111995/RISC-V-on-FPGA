# Simulation

## Overview

Verilator simulation runs at three levels:

| Level | What                         | Command                          | DUT              |
|-------|------------------------------|----------------------------------|------------------|
| 1     | Module unit tests            | `tb/run_unit_tests.sh`           | single modules   |
| 2     | SoC / pipeline tests         | `tb/run_unit_tests.sh` (same)    | `riscv_soc`      |
| 3     | **Co-simulation**: real host tools + real SW against the RTL | `./run_tests.py --sim` | `axi_core_hw` |

Co-simulation is the main regression. It runs the same `elf_loader`,
`uart_console` and self-checking host programs that run on the board, against
a Verilator model of the same `axi_core_hw` that goes into the bitstream.

Verilator: `module load verilator/5.024`. If `verilator` is not on `PATH`, the
scripts fall back to `/app/vbuild/RHEL8-x86_64/verilator/5.024`.

## Co-Simulation

```mermaid
flowchart LR
    subgraph Host[Host process]
        TOOL[elf_loader / uart_console /<br/>riscv_host / test_*]
        LIB[pcie_vfio.c<br/>sim backend]
    end

    subgraph Sim[tb/sim_server]
        SRV[socket loop]
        DUT[Verilator model<br/>axi_core_hw]
    end

    TOOL --> LIB
    LIB <-->|UNIX socket<br/>/tmp/riscv_sim.sock| SRV
    SRV <-->|AXI-Lite<br/>handshakes| DUT
```

### Quick Start

```bash
./run_tests.py --sim                 # build everything, run all 26 tests
./run_tests.py --sim --skip-build -j 8   # parallel, ~10 s
./run_tests.py --sim -t plic_test -v # one test, show output
./run_tests.py --sim --host          # only the self-checking host programs
```

Each test gets its own `sim_server` on a private socket, so tests can run in
parallel and none of them sees state left over from another.

### Manual Session

Terminal 1:
```bash
cd tb && ./build_sim_server.sh && ./sim_server -v
```

Terminal 2:
```bash
host/bin/elf_loader sw/build/hello_sum.elf sim 0 --no-run
host/bin/uart_console sim 0          # type: 3 4<space>
host/bin/riscv_host sim 0
```

Memory contents persist across client connections, as on hardware, so a load
followed by a console session works. Stop the server with Ctrl-C.

### sim_server Options

| Option        | Description                                                  |
|---------------|--------------------------------------------------------------|
| `-v`          | Log every BAR access with its cycle stamp (stderr)           |
| `-s <path>`   | Socket path (default `/tmp/riscv_sim.sock`, or `$RISCV_SIM_SOCK`) |
| `-w <file>`   | Dump a VCD waveform of the whole run                         |
| `-1`          | Exit after the first client disconnects                      |

Host-side environment:

| Variable            | Default | Meaning                                                  |
|---------------------|---------|----------------------------------------------------------|
| `RISCV_SIM_SOCK`    | `/tmp/riscv_sim.sock` | Socket to connect to (`sim:<path>` also works) |
| `RISCV_SIM_MHZ`     | 500 (`run_tests.py` sets 5) | Simulated cycles per host µs of `usleep`   |
| `RISCV_SIM_TIMEOUT` | 120     | Wall-clock seconds per test in `run_tests.py`            |
| `SIM_SERVER`        | `tb/sim_server` | Alternative server binary (A/B testing RTL revisions) |

### Time Model

The simulated clock only moves when the host does something:

- Each BAR access costs the cycles its AXI handshake really takes, about 12
  cycles per 64-bit access.
- `usleep(us)` in a host tool becomes `SIM_CMD_ADVANCE(us * RISCV_SIM_MHZ)`.

Runs are therefore deterministic and do not depend on machine load. The
UART polling rate relative to the CPU is set by `RISCV_SIM_MHZ`:

- **Low values (5)** make the host poll very often relative to the CPU. That
  is fast to simulate and is a stress test for host/CPU DMEM races. This is
  the setting that exposed the dropped-store bug, see the CHANGELOG.
- **500** matches hardware wall-clock behaviour (500 MHz clock).

Run both before calling a change done:

```bash
RISCV_SIM_MHZ=5   ./run_tests.py --sim --skip-build --jobs 8
RISCV_SIM_MHZ=500 ./run_tests.py --sim --skip-build --jobs 8
```

### Protocol (`host/include/sim_protocol.h`)

Fixed 16-byte request, 16-byte response:

| Command           | Request data | Response data   | Description                    |
|-------------------|--------------|-----------------|--------------------------------|
| `SIM_CMD_READ64`  | -            | 64-bit value    | AXI-Lite read at `offset`      |
| `SIM_CMD_WRITE64` | value        | -               | AXI-Lite write at `offset`     |
| `SIM_CMD_RESET`   | -            | -               | Pulse `rst` (memories keep contents) |
| `SIM_CMD_STATUS`  | -            | cycle count     |                                |
| `SIM_CMD_ADVANCE` | N            | -               | Run N clock cycles             |
| `SIM_CMD_EXIT`    | -            | -               | Shut the server down           |

A handshake that does not complete within 2000 cycles returns
`SIM_ERR_TIMEOUT`, and the client prints an error. On hardware the same fault
would show up as a PCIe completion timeout.

## Test Suite (`run_tests.py`)

| Group     | Tests                                                               |
|-----------|---------------------------------------------------------------------|
| M-mode    | ecall_test, timer_int_test, wfi_test, fence_test, trap_drain_test, irq_branch_test |
| CSR       | csr_test, csr_test2, csr_hazard_test                                |
| Atomic    | atomic_test                                                         |
| General   | hello_sum, sum, sum2, factorial, sort_test, string_test, linkedlist_test, tree_test, uart_test, hello_short |
| Platform  | zephyr_compat_test, plic_test                                       |
| Host      | riscv_host, test_sniffer, test_logger, test_programs (co-sim, or `--host` on HW) |

A SW test is loaded with `elf_loader --no-run` and then run under
`uart_console`. Its verdict:

- **Fail** if the output contains "fail", except for "0 failed" and "0 error".
- **Fail** in co-sim if `===END===` never appears, or if the expected text
  from `SW_SPEC` is missing.
- **Pass** otherwise.

Interactive tests get their keyboard input from `SW_SPEC`:

| Test      | Input   | Expected            |
|-----------|---------|---------------------|
| sum       | `10 `   | `Sum(1..10) = 55`   |
| hello_sum | `3 4 `  | `3 + 4 = 7`         |
| factorial | `5 `    | `5! = 120`          |
| uart_test | `xyz`   | `Hi!\nxyz` (echo loop, never prints END) |

Host programs pass when they exit with 0.

## Unit Testbenches (`tb/run_unit_tests.sh`)

```bash
tb/run_unit_tests.sh            # all 14
tb/run_unit_tests.sh tb_dmem    # one
tb/run_unit_tests.sh -v ...     # print each bench's log
```

| Bench                       | DUT          | Covers                                   |
|-----------------------------|--------------|------------------------------------------|
| tb_dmem                     | dmem         | Byte enables, CPU/host ports, latency    |
| tb_plic_stub                | plic_stub    | Address decode, hit/rdata timing         |
| tb_bus64to32                | bus64to32    | 64→32 split/merge                        |
| tb_bus_sniffer              | bus_sniffer  | Capture, clear, wrap                     |
| tb_cpu_logger               | cpu_logger   | Entry format, IMEM logging               |
| tb_riscv_soc                | riscv_soc    | Basic program execution                  |
| tb_pipeline                 | riscv_soc    | Hazards and forwarding                   |
| tb_csr_test                 | riscv_soc    | Runs `sw/build/csr_test.elf` with an in-bench UART |
| tb_atomic, tb_atomic_comprehensive | riscv_soc | LR/SC                               |
| tb_store_load_hostwr        | riscv_soc    | Store→load while the host writes DMEM (load-wait regression) |
| tb_rv32im_comprehensive     | riscv_soc    | Full RV32IM instruction coverage         |
| tb_axi_core                 | axi_core_hw  | AXI-Lite path, UART program              |
| tb_host_sim                 | axi_core_hw  | `riscv_tests.h` programs via AXI         |

Each bench builds into `tb/obj_dir_<bench>/`, with logs in
`tb/obj_dir_<bench>.{build,run}.log`.

## In-Simulation Pipeline Trace

For timing-sensitive bugs that disappear when the host polls more, build a
trace server. It records the last 4096 cycles of key CPU signals and writes
them to a file when the PC returns below 0x1000 after having run at
0x1000_xxxx (an unexpected jump to the boot stub). The trap condition and the
sampled signals are in `trace_sample()` in `tb/sim_server.cpp`.

```bash
(cd tb && TRACE=1 OUT=sim_server_trace ./build_sim_server.sh)
SIM_SERVER=$PWD/tb/sim_server_trace ./run_tests.py --sim --skip-build -t zt_threads
# SIM_TRACE_FILE (default /tmp/sim_trace.txt): cycle, if_pc, id_pc, valid bits,
# irq/stall/flush, MEM address/write, WB pc and register write, mepc/mcause/mstatus
```

## Comparing RTL Revisions

`build_sim_server.sh` accepts another RTL directory, which makes it easy to
check whether a failure is a regression:

```bash
git worktree add /tmp/rv_old <commit>
(cd tb && RTL=/tmp/rv_old/rtl OUT=sim_server_old ./build_sim_server.sh)
SIM_SERVER=$PWD/tb/sim_server_old ./run_tests.py --sim --skip-build --jobs 8
```

## Debugging

```bash
tb/sim_server -v -w /tmp/wave.vcd -s /tmp/dbg.sock &
RISCV_SIM_SOCK=/tmp/dbg.sock host/bin/elf_loader sw/build/plic_test.elf sim 0 --no-run
RISCV_SIM_SOCK=/tmp/dbg.sock host/bin/uart_console sim 0 < /dev/null
gtkwave /tmp/wave.vcd
```

The CPU logger also works in co-sim (`test_logger`, or `cpulog_dump()` from
your own host code). It is usually quicker than a waveform for "what did the
CPU load or store?".

| Symptom                                        | Likely cause                                   |
|------------------------------------------------|------------------------------------------------|
| `sim: cannot connect`                          | Server not running / wrong `RISCV_SIM_SOCK`    |
| Test hangs until `RISCV_SIM_TIMEOUT`           | Program waiting for input (add to `SW_SPEC`) or CPU stuck. Check PC with `-v`. |
| Garbled or missing UART characters             | Host/CPU sharing a 64-bit word, or a lost store |
| Passes at `RISCV_SIM_MHZ=500`, fails at 5      | A host/CPU DMEM race                           |
