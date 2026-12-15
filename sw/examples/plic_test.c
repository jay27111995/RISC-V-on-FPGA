// PLIC stub test
// ============================================================================
// The SoC has a stub PLIC at 0x0C000000 (rtl/plic_stub.sv) so Zephyr's PLIC
// driver can initialise. Checks:
//   1. every PLIC register reads as 0 (no sources, nothing pending, claim = 0)
//   2. writes to the PLIC are accepted and ignored
//   3. PLIC writes do NOT alias into DMEM (DMEM decodes only the low address
//      bits, so 0x0C000xxx must not hit DMEM offset 0xxx)
//   4. ordinary DMEM loads right after PLIC accesses return correct data
// ============================================================================
#include "../lib/stdio.h"
#include "../lib/stdint.h"

#define PLIC_BASE      0x0C000000u
#define PLIC_PRIORITY  (PLIC_BASE + 0x000000) // 4 bytes per source
#define PLIC_PENDING   (PLIC_BASE + 0x001000)
#define PLIC_ENABLE    (PLIC_BASE + 0x002000) // context 0
#define PLIC_THRESHOLD (PLIC_BASE + 0x200000) // context 0
#define PLIC_CLAIM     (PLIC_BASE + 0x200004) // context 0

#define REG(a) (*(volatile uint32_t *)(a))

// Variables used to detect aliasing of PLIC writes into DMEM
volatile uint32_t canary[4] = {0x11111111, 0x22222222, 0x33333333, 0x44444444};

int main(void) {
    int errors = 0;
    printf("\n=== PLIC Stub Test ===\n");

    // 1. Reads return 0
    uint32_t r[6] = {REG(PLIC_PRIORITY + 4), REG(PLIC_PRIORITY + 0x40), REG(PLIC_PENDING),
                     REG(PLIC_ENABLE), REG(PLIC_THRESHOLD), REG(PLIC_CLAIM)};
    int nz = 0;
    for (int i = 0; i < 6; i++)
        if (r[i] != 0)
            nz++;
    if (nz == 0) {
        printf("1. PASS: all PLIC registers read 0\n");
    } else {
        printf("1. FAIL: %d PLIC registers non-zero\n", nz);
        errors++;
    }

    // 2. Writes accepted, still read 0 afterwards (stub)
    REG(PLIC_PRIORITY + 4) = 7;
    REG(PLIC_ENABLE) = 0xFFFFFFFF;
    REG(PLIC_THRESHOLD) = 0;
    REG(PLIC_CLAIM) = 0; // complete
    if (REG(PLIC_PRIORITY + 4) == 0 && REG(PLIC_ENABLE) == 0 && REG(PLIC_CLAIM) == 0) {
        printf("2. PASS: PLIC writes ignored\n");
    } else {
        printf("2. FAIL: PLIC write stuck\n");
        errors++;
    }

    // 3. PLIC writes at the same low offset as `canary` must not touch DMEM
    uint32_t off = (uint32_t)&canary[0] & 0x7FFF;
    for (int i = 0; i < 4; i++)
        REG(PLIC_BASE + off + 4 * i) = 0xBAD00000 + i;
    int alias = 0;
    for (int i = 0; i < 4; i++)
        if (canary[i] != 0x11111111u * (uint32_t)(i + 1))
            alias++;
    if (alias == 0) {
        printf("3. PASS: PLIC writes do not alias into DMEM\n");
    } else {
        printf("3. FAIL: %d DMEM words clobbered by PLIC writes (canary[0]=%x)\n", alias, canary[0]);
        errors++;
    }

    // 4. Back-to-back PLIC read / DMEM read
    int bad = 0;
    for (int i = 0; i < 16; i++) {
        uint32_t p = REG(PLIC_CLAIM);
        uint32_t d = canary[i & 3];
        if (p != 0 || d != 0x11111111u * (uint32_t)((i & 3) + 1))
            bad++;
    }
    if (bad == 0) {
        printf("4. PASS: DMEM loads after PLIC loads correct\n");
    } else {
        printf("4. FAIL: %d mismatches mixing PLIC/DMEM loads\n", bad);
        errors++;
    }

    // 5. PLIC writes whose low bits match the timer (0x1008) must not hit MTIMECMP
    volatile uint32_t *mtimecmp_lo = (volatile uint32_t *)0x10001008;
    uint32_t before = *mtimecmp_lo;
    REG(PLIC_BASE + 0x201008) = 0x12345678; // context 1 threshold region
    if (*mtimecmp_lo == before) {
        printf("5. PASS: PLIC writes do not alias into timer\n");
    } else {
        printf("5. FAIL: MTIMECMP changed %x -> %x by PLIC write\n", before, *mtimecmp_lo);
        errors++;
    }

    printf("\n=== Results: %d errors ===\n", errors);
    if (errors == 0)
        printf("ALL TESTS PASSED!\n");
    puts("===END===");
    return 0;
}
