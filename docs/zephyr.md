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
