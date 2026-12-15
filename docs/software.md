# Software

Bare-metal C programs for the SoC, in `sw/`.

## Toolchain

`sw/build.sh` picks the first toolchain it finds:

| Priority | Toolchain                                                          |
|----------|--------------------------------------------------------------------|
| 1        | `/opt/ALTERA/quartuspro/25.3.1/riscfree/toolchain/riscv32-unknown-elf` (GNU) |
| 2        | `~/riscv-tools/bin` (`riscv64-unknown-elf-*`, GNU)                 |
| 3        | LLVM: `clang --target=riscv32-unknown-elf` + `ld.lld` + `llvm-objdump` |

Flags: `-march=rv32ima -mabi=ilp32 -O2 -nostdlib -ffreestanding`, linked with
`src/link.ld`.

```bash
cd sw
./build.sh examples/hello_sum.c      # → build/hello_sum.{o,elf,dis}
./build_all.sh                       # every examples/*.c
```

## Layout

```
sw/
├── build.sh, build_all.sh
├── src/start.S     # _boot: sp, clear .bss, clear UART pointers, call main, ebreak
├── src/link.ld     # .text → IMEM @0x0; .rodata/.data/.bss/.stack → DMEM @0x1000_0400
├── lib/            # header-only libc subset
│   ├── uart.h      # ring buffers, putchar/getchar, printf, scanf(%d)
│   ├── stdio.h     # stdio wrappers over uart.h
│   ├── stdlib.h, string.h, stdint.h, stddef.h, stdbool.h
└── examples/       # test programs (each prints ===END=== when done)
```

## Runtime Model

- `main` returns → `ebreak` → CPU halts (STATUS.HALTED).
- **No heap** (`malloc` returns NULL), no floating point, no files.
- 128 KB code. About 31 KB of DMEM for rodata/data/bss/stack, minus the
  0x1000-0x100F timer window.
- M-mode only. Traps go to `mtvec` (direct mode). ECALL handlers must
  advance `mepc` by 4 themselves.

### Virtual UART

`putchar()` writes one character per word into the TX ring at DMEM 0x100 and
bumps TX_HEAD (0x140). `getchar()` spins on RX_HEAD (0x240) != RX_TAIL (0x248).
The full layout is in [Architecture](architecture.md#dmem-layout-software-convention).

The ring pointer offsets are defined in **three** places, which must agree:
`sw/lib/uart.h`, `sw/src/start.S` and `host/include/riscv_lib.h`
(`UART_*`). Rebuild `sw/` and `host/` together after changing them.

### Peripherals from C

```c
#define MTIME_LO    (*(volatile uint32_t *)0x10001000)
#define MTIMECMP_LO (*(volatile uint32_t *)0x10001008)
#define MTIMECMP_HI (*(volatile uint32_t *)0x1000100C)

#define PLIC_CLAIM  (*(volatile uint32_t *)0x0C200004)   // stub: always 0
```

## Example / Test Programs

| Program              | Area      | What it checks                                         |
|----------------------|-----------|--------------------------------------------------------|
| ecall_test           | M-mode    | mscratch, mcycle, minstret, ECALL handler + mepc       |
| timer_int_test       | M-mode    | mtimecmp interrupt, mcause, MRET                       |
| wfi_test             | M-mode    | WFI sleeps until a timer interrupt                     |
| fence_test           | M-mode    | FENCE / FENCE.I are accepted                           |
| trap_drain_test      | M-mode    | Instructions right before ECALL/MRET retire (precise traps) |
| irq_branch_test      | M-mode    | Timer interrupts during tight branch loops return to the right PC |
| csr_test, csr_test2  | CSR       | CSRRW/S/C and immediate forms                          |
| csr_hazard_test      | CSR       | Back-to-back CSR read-after-write                      |
| atomic_test          | A         | LR.W / SC.W semantics (12 cases)                       |
| hello_sum            | General   | printf + scanf (interactive)                           |
| sum, sum2, factorial | General   | Loops, recursion, scanf (interactive)                  |
| sort_test, string_test, linkedlist_test, tree_test | General | Data structures, string functions |
| uart_test            | General   | Echo loop (never ends)                                 |
| hello_short          | General   | Smallest possible program, no .rodata                  |
| zephyr_compat_test   | Platform  | Features Zephyr needs: CSRs, timer, atomics            |
| plic_test            | Platform  | PLIC stub reads 0, ignores writes, no DMEM/timer aliasing |
| ecall_minimal        | -         | Debug aid, not in the suite                            |

## Writing a New Test

1. Create `sw/examples/my_test.c`. Print `PASS`/`FAIL` lines, use the word
   "FAIL" only for real failures, and end with `puts("===END===");`.
2. Add `"my_test"` to the right list in `run_tests.py`. If it reads input,
   also add an `SW_SPEC` entry with `input` and `expect`.
3. `./run_tests.py --sim -t my_test -v`, then run it on hardware.
