// Interrupt / branch interaction test
// ============================================================================
// Timer interrupts fire every few hundred cycles while the CPU runs tight
// branch loops. Each interrupt must return to the instruction that would have
// executed next. If mepc is taken from a flushed (wrong-path) slot after a
// taken branch, MRET resumes at the branch's fall-through and the loop exits
// early - exactly how the Zephyr UART driver once overran a full TX ring.
//
//   1. Counted loop: must run exactly N iterations
//   2. Spin-wait on memory: must not exit while the flag is 0
// ============================================================================
#include "../lib/stdio.h"
#include "../lib/stdint.h"

#define MTIME_LO    (*(volatile uint32_t *)0x10001000)
#define MTIMECMP_LO (*(volatile uint32_t *)0x10001008)
#define MTIMECMP_HI (*(volatile uint32_t *)0x1000100C)

#define PERIOD 97 // cycles between interrupts (odd, so the phase drifts)

volatile uint32_t irq_count = 0;
volatile uint32_t spin_flag = 0;
volatile uint32_t release_at = 0;

static inline void arm_timer(uint32_t delta) {
    MTIMECMP_HI = 0xFFFFFFFF; // no spurious match while updating
    MTIMECMP_LO = MTIME_LO + delta;
    MTIMECMP_HI = 0;
}

void __attribute__((interrupt("machine"), aligned(4))) timer_handler(void) {
    irq_count++;
    if (release_at && irq_count >= release_at)
        spin_flag = 1;
    arm_timer(PERIOD);
}

int main(void) {
    int errors = 0;
    printf("\n=== IRQ vs Branch Test ===\n");

    asm volatile("csrw mtvec, %0" ::"r"((uint32_t)timer_handler));
    arm_timer(PERIOD);
    asm volatile("csrs mie, %0" ::"r"(1 << 7));    // MTIE
    asm volatile("csrs mstatus, %0" ::"r"(1 << 3)); // MIE

    // 1. Counted loop: count in a register, so early exit shows as a mismatch
    const uint32_t N = 200000;
    uint32_t done;
    asm volatile("li   t0, 0\n"
                 "1:   addi t0, t0, 1\n"
                 "     bltu t0, %1, 1b\n"
                 "     mv   %0, t0\n"
                 : "=r"(done)
                 : "r"(N)
                 : "t0");
    uint32_t irqs1 = irq_count;

    // 2. Spin-wait on a memory flag that only the handler sets
    int early = 0;
    for (int round = 0; round < 20; round++) {
        spin_flag = 0;
        release_at = irq_count + 50;
        asm volatile("1:   lw   t1, 0(%0)\n"
                     "     beqz t1, 1b\n" ::"r"(&spin_flag)
                     : "t1", "memory");
        if (irq_count < release_at)
            early++;
    }
    release_at = 0;

    // Report with interrupts off: printf spins on the UART ring, and a broken
    // interrupt return would garble the report itself
    asm volatile("csrc mstatus, %0" ::"r"(1 << 3));
    MTIMECMP_HI = 0xFFFFFFFF;

    if (done == N && irqs1 > 100) {
        printf("1. PASS: counted loop %u iterations, %u interrupts\n", done, irqs1);
    } else {
        printf("1. FAIL: counted loop exited at %u (exp %u), %u interrupts\n", done, N, irqs1);
        errors++;
    }
    if (early == 0) {
        printf("2. PASS: spin-wait never exited early (20 rounds)\n");
    } else {
        printf("2. FAIL: spin-wait exited early in %d/20 rounds\n", early);
        errors++;
    }

    printf("\n=== Results: %d errors ===\n", errors);
    if (errors == 0)
        printf("ALL TESTS PASSED!\n");
    puts("===END===");
    return 0;
}
