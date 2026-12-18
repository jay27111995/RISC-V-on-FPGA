# Zephyr RTOS

Zephyr 3.6 runs on the SoC, both in co-simulation and on the board. The
board/SoC port lives out of tree in `/repo/eelljay/riscv-fpga-zephyr`; the
Zephyr workspace is `/repo/eelljay/zephyrproject` (v3.6.0) with SDK 0.16.8.

```
*** Booting Zephyr OS build v3.6.0 ***
Hello from Zephyr on RISC-V FPGA!
Clock: 500000000 Hz
Tick rate: 1000 Hz
Tick 0 (uptime: 105 ms)
Tick 1 (uptime: 1108 ms)
...
```

## Build

```bash
cd /repo/eelljay/zephyrproject
export ZEPHYR_BASE=$PWD/zephyr ZEPHYR_TOOLCHAIN_VARIANT=zephyr \
       ZEPHYR_SDK_INSTALL_DIR=/repo/eelljay/zephyr-sdk-0.16.8
P=/repo/eelljay/riscv-fpga-zephyr
west build -p always -b riscv_fpga -d build_rvfpga $P/samples/hello -- \
    -DBOARD_ROOT=$P -DSOC_ROOT=$P -DDTS_ROOT=$P -DZEPHYR_EXTRA_MODULES=$P
# → build_rvfpga/zephyr/zephyr.elf
```

`west` runs under Python 3.9, which needs `pyelftools`
(`python3.9 -m pip install --user pyelftools==0.31`).

## Run

Same tools as any other program:

```bash
# co-simulation
tb/sim_server &
RISCV_SIM_MHZ=500 host/bin/elf_loader zephyr.elf sim 0 --no-run
RISCV_SIM_MHZ=500 host/bin/uart_console sim 0

# hardware
sudo host/bin/elf_loader zephyr.elf 0000:b1:00.0 12 --no-run
sudo host/bin/uart_console 0000:b1:00.0 12
```

With `RISCV_SIM_MHZ=500` co-sim time matches real time, so `k_sleep(1000)` is
one simulated second (a few tens of seconds of wall clock).

## Test Apps

Self-checking apps in `riscv-fpga-zephyr/tests/` (shared helper
`tests/common/rvtest.h`, same `N. PASS/FAIL` / `Results: N errors` /
`===END===` format as the bare-metal tests):

| App | Covers |
|---|---|
| `zt_threads` | priority order, preemption by a timer wakeup, `k_yield`, time slicing, register integrity of 3 preempted threads (with divides) under a 1 ms timer ISR, priority change preempts at once, join/abort, `k_msleep`/`k_busy_wait` accuracy |
| `zt_sync` | `k_sem` limit/timeout, semaphore given from an ISR, 200 ping-pong round trips, mutex contention (900 RMWs across yields), recursive mutex + trylock, priority inheritance, condvar producer/consumer, `k_event` any/all, atomics (inc + CAS) from 3 threads and an ISR, `k_spinlock` shared with an ISR |
| `zt_ipc` | `k_msgq` producer/consumer (300 sequenced, checksummed messages, producer blocks on full), empty-queue timeout, `k_fifo`/`k_lifo` ordering, `k_stack` |
| `zt_pipe_poll` | `k_pipe` with partial transfers (37/50-byte chunks through a 64-byte pipe), `k_poll` on a semaphore and a FIFO |
| `zt_timers` | periodic `k_timer` + stop callback, one-shot + `status_sync`, system work queue ordering, delayable work, `k_mem_slab`, `k_heap`, cycle/uptime/tick agreement |
| `zt_fatal` | `k_oops()` / `k_panic()` in a thread: ECALL runtime exception, custom fatal handler, thread aborted, system keeps running |

```bash
cd /repo/eelljay/riscv-fpga-zephyr && ./build_tests.sh        # all, → build/<name>/
cd /repo/eelljay/risc-v-on-fpga
./run_tests.py --sim --skip-build --zephyr -j 6               # ~25 s
./run_tests.py --skip-build --zephyr                          # hardware
```

The default `run_tests.py` run includes them when the ELFs exist
(`RISCV_ZEPHYR_BUILD`, default `../riscv-fpga-zephyr/build`); `--no-zephyr`
skips them.

RAM is the limit: the kernel alone takes ~18 KB of the 27 KB region, so each
app has ~9 KB for code, data and thread stacks. `zt_pipe_poll` uses the nano
printf and minimal libc to fit.

## How the Port Maps onto the Hardware

| Zephyr expects | This SoC | Port choice |
|---|---|---|
| A extension (AMOs) | LR/SC only; AMOs execute as NOPs | SoC built as `rv32im`, `CONFIG_ATOMIC_OPERATIONS_C=y` (no AMOs in the image) |
| XIP: `.rodata`/`.data` image in ROM | CPU cannot load from IMEM | `CONFIG_XIP=n`, whole image linked at `0x1000_xxxx`: fetch uses `pc[16:2]` (IMEM), data accesses hit DMEM |
| Reset at the image start | CPU resets to PC 0 | `elf_loader` writes `lui/jalr` to the entry point at IMEM 0 |
| Machine timer | `mtime`/`mtimecmp` at DMEM+0x1000/+0x1008 | `neorv32-machine-timer` (same offsets) at `0x10001000`, IRQ 7 |
| PLIC | Stub only | Not used: level-1 interrupts via `mie` (`soc/riscv/common/riscv-privileged`) |
| Console UART | DMEM ring buffers | `riscv-fpga,uart` driver (poll mode) |
| RAM | 32 KB DMEM | `zephyr,sram` = `0x10001010`, 27 KB, above the UART rings and timer |

Because code and data share the `0x1000_xxxx` address space, code size also
uses DMEM address range: code + data + stacks must fit in the 27 KB region
(`hello` uses 16 KB). The linker enforces this (`RAM` region overflow).

## Port Layout (`riscv-fpga-zephyr`)

```
boards/riscv/riscv_fpga/   riscv_fpga.dts, riscv_fpga_defconfig, Kconfig.*, board.yaml
soc/riscv/riscv_fpga/      Kconfig.soc (ISA, atomics), Kconfig.defconfig (500 MHz), CMakeLists.txt
drivers/serial/            uart_riscv_fpga.c (TX_TAIL +0x48, RX_TAIL +0x148)
dts/bindings/serial/       riscv-fpga,uart.yaml
samples/hello/             printk + k_sleep loop
```

## Bugs Found Bringing Zephyr Up

- **Interrupt return after a taken branch** (RTL). An interrupt taken right
  after a branch flush saved the flushed wrong-path PC in `mepc`, so MRET
  resumed past the branch. Zephyr's UART driver skipped its "ring full" wait
  and lost the first 16 banner characters. Fixed in `riscv_soc.sv`
  (`interrupt_pc`); test: `irq_branch_test`.
- **ELF loader misaligned IMEM writes.** Sections starting on a 4-mod-8
  address (Zephyr's `exceptions`) were shifted by 4 bytes. The loader now
  builds images in host memory and writes them aligned.
- **Load returned the previous store's data** (RTL). The load-data wait
  counter started while the pipeline was held by a CPU store waiting for a
  host DMEM write, so the following load reached MEM with too little wait.
  Zephyr's `sw s1,4(sp); lbu s1,cpu_id` read 0x88, `z_reset_time_slice`
  then cleared a byte of a thread's `switch_handle`, and the next context
  switch jumped to address 1 (the "reboot" seen in `zt_threads`). Found with
  the in-simulation trace (`TRACE=1 tb/build_sim_server.sh`). Fixed in
  `riscv_soc.sv` (`ex2_load_advances`); test: `tb_store_load_hostwr`.
- **Previous port** used `sifive,clint0` (wrong timer offsets), the
  `efinix_sapphire` SoC (forces AMOs and a PLIC), XIP, the old UART tail
  offsets and 250 MHz.

## Limits / Next Steps

- No exception traps except ECALL: illegal instructions are NOPs, misaligned
  or bad accesses are not detected, so Zephyr's fatal-error reporting cannot
  trigger.
- Poll-mode UART only (no RX interrupt); fine for console and `shell` polling.
- 27 KB for code + data limits samples to small ones (`hello_world`,
  `synchronization`, `philosophers` with few threads).
- Implementing the AMO instructions would allow a stock `rv32ima` build;
  an IMEM data port would allow XIP and give back the DMEM used by code.
