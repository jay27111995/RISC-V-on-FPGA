// Trap drain test
// ============================================================================
// Instructions issued *before* an ECALL / MRET / interrupt are older than the
// trap and must complete (precise exceptions). This test places ALU ops and
// stores directly in front of ECALL and MRET and checks that none of them is
// lost when the trap flushes the pipeline.
// ============================================================================
#include "../lib/stdio.h"
#include "../lib/stdint.h"

volatile uint32_t trap_count = 0;
volatile uint32_t mem_before_ecall = 0;
volatile uint32_t mem_before_mret = 0;

#define HANDLER_CLOBBERS "a4", "a5", "s2", "memory"

// Handler: bump trap_count, advance mepc, and do a store + ALU op immediately
// before MRET. The store and the s-register update must survive the MRET flush.
// To keep those right in front of MRET the handler does NOT preserve a4, a5
// and s2, so every ECALL site must list them as clobbers (HANDLER_CLOBBERS).
__attribute__((naked, aligned(4))) void trap_handler(void) {
    asm volatile("addi sp, sp, -16\n"
                 "sw t0, 0(sp)\n"
                 "sw t1, 4(sp)\n"
                 "la t0, trap_count\n"
                 "lw t1, 0(t0)\n"
                 "addi t1, t1, 1\n"
                 "sw t1, 0(t0)\n"
                 "csrr t0, mepc\n"
                 "addi t0, t0, 4\n"
                 "csrw mepc, t0\n"
                 "lw t0, 0(sp)\n"
                 "lw t1, 4(sp)\n"
                 "addi sp, sp, 16\n"     // older than MRET: must not be dropped
                 "la a5, mem_before_mret\n"
                 "li a4, 0x55\n"
                 "sw a4, 0(a5)\n"        // store right before MRET
                 "addi s2, s2, 1\n"      // ALU op right before MRET
                 "mret\n");
}

int main(void) {
    printf("\n=== Trap Drain Test ===\n");
    int errors = 0;

    asm volatile("csrw mtvec, %0" ::"r"((uint32_t)trap_handler));

    // 1. ALU ops right before ECALL
    uint32_t a = 0, b = 0, c = 0;
    asm volatile("li %0, 0\n"
                 "li %1, 0\n"
                 "li %2, 0\n"
                 "addi %0, %0, 11\n"
                 "addi %1, %1, 22\n"
                 "addi %2, %2, 33\n"
                 "ecall\n"
                 : "=&r"(a), "=&r"(b), "=&r"(c)
                 :
                 : HANDLER_CLOBBERS);
    if (a == 11 && b == 22 && c == 33) {
        printf("1. PASS: ALU ops before ECALL retired\n");
    } else {
        printf("1. FAIL: ALU before ECALL a=%d b=%d c=%d (exp 11 22 33)\n", a, b, c);
        errors++;
    }

    // 2. Store right before ECALL
    uint32_t addr = (uint32_t)&mem_before_ecall;
    asm volatile("li t0, 0x77\n"
                 "sw t0, 0(%0)\n"
                 "ecall\n" ::"r"(addr)
                 : "t0", HANDLER_CLOBBERS);
    if (mem_before_ecall == 0x77) {
        printf("2. PASS: store before ECALL retired\n");
    } else {
        printf("2. FAIL: store before ECALL = %x (exp 0x77)\n", mem_before_ecall);
        errors++;
    }

    // 3. Instructions right before MRET (inside handler)
    uint32_t s2_val;
    uint32_t sp_before, sp_after;
    asm volatile("mv %0, sp" : "=r"(sp_before));
    asm volatile("li s2, 100\n"
                 "ecall\n"
                 "mv %0, s2\n"
                 : "=r"(s2_val)::HANDLER_CLOBBERS);
    asm volatile("mv %0, sp" : "=r"(sp_after));
    if (s2_val == 101) {
        printf("3. PASS: ALU op before MRET retired\n");
    } else {
        printf("3. FAIL: ALU op before MRET s2=%d (exp 101)\n", s2_val);
        errors++;
    }
    if (mem_before_mret == 0x55) {
        printf("4. PASS: store before MRET retired\n");
    } else {
        printf("4. FAIL: store before MRET = %x (exp 0x55)\n", mem_before_mret);
        errors++;
    }
    if (sp_before == sp_after) {
        printf("5. PASS: sp restored across trap\n");
    } else {
        printf("5. FAIL: sp drifted %x -> %x\n", sp_before, sp_after);
        errors++;
    }

    if (trap_count == 3) {
        printf("6. PASS: trap_count = 3\n");
    } else {
        printf("6. FAIL: trap_count = %d (exp 3)\n", trap_count);
        errors++;
    }

    printf("\n=== Results: %d errors ===\n", errors);
    if (errors == 0)
        printf("ALL TESTS PASSED!\n");
    puts("===END===");
    return 0;
}
