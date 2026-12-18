// ============================================================================
// Store -> load with concurrent host DMEM writes
// ============================================================================
//
// Regression for a load returning the data of the preceding store's address.
//
// DMEM has a single write port with host priority, so a CPU store that
// collides with a host DMEM write holds the pipeline (store_host_conflict).
// The load-data wait counter (mem_load_wait) used to start as soon as a load
// was in EX2, even if the pipeline was held: the following load then reached
// MEM with too little wait and captured stale DMEM output (the store's word).
// Zephyr hit this as `sw s1,4(sp); lbu s1,cpu_id` returning 0x88.
//
// Program (hand-assembled, see enc_* helpers):
//   for (i = 0; i < N; i++) {
//       A = i + 0x55;            // sw  to 0x600
//       v = B;                   // lw  from 0x604 right after the store
//       if (v != 0x234) err++;
//       b = *(uint8_t *)0x604;   // sb/lbu variant: byte load after a store
//       if (b != 0x34) err++;
//   }
//   *0x608 = err; ebreak
// While it runs, the host writes an unrelated DMEM word in back-to-back pairs
// (like bus64to32's W_LO/W_HI) at a drifting phase.
// ============================================================================

#include "Vriscv_soc.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>

#define ADDR_CTRL 0x00000
#define ADDR_STATUS 0x00008
#define ADDR_IMEM 0x20000
#define ADDR_DMEM 0x80000

static Vriscv_soc *soc;

static void tick() {
    soc->clk = 0;
    soc->eval();
    soc->clk = 1;
    soc->eval();
}

static void bar_write(uint32_t addr, uint32_t data) {
    soc->addr = addr & 0xFFFFF;
    soc->wdata = data;
    soc->wen = 1;
    soc->ren = 0;
    tick();
    soc->wen = 0;
}

static uint32_t bar_read(uint32_t addr) {
    soc->addr = addr & 0xFFFFF;
    soc->wen = 0;
    soc->ren = 1;
    tick();
    soc->ren = 0;
    tick();
    return soc->rdata;
}

// --- RV32I encoders ----------------------------------------------------------
static uint32_t enc_i(int imm, int rs1, int f3, int rd, int op) {
    return ((uint32_t)(imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
static uint32_t enc_s(int imm, int rs2, int rs1, int f3) {
    return ((uint32_t)((imm >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           ((imm & 0x1F) << 7) | 0x23;
}
static uint32_t enc_b(int off, int rs2, int rs1, int f3) {
    uint32_t o = (uint32_t)off;
    return (((o >> 12) & 1) << 31) | (((o >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) |
           (f3 << 12) | (((o >> 1) & 0xF) << 8) | (((o >> 11) & 1) << 7) | 0x63;
}
#define ADDI(rd, rs, imm) enc_i(imm, rs, 0, rd, 0x13)
#define LW(rd, rs, imm) enc_i(imm, rs, 2, rd, 0x03)
#define LBU(rd, rs, imm) enc_i(imm, rs, 4, rd, 0x03)
#define SW(rs2, rs1, imm) enc_s(imm, rs2, rs1, 2)
#define BEQ(a, b, off) enc_b(off, b, a, 0)
#define BLT(a, b, off) enc_b(off, b, a, 4)
#define EBREAK 0x00100073u

enum { T0 = 5, T1 = 6, T2 = 7, S0 = 8, S1 = 9, S2 = 18, T3 = 28 };

static int run(int period, int n_iters) {
    // Reset CPU, load program and data
    bar_write(ADDR_CTRL, 0x02);
    tick();
    const uint32_t prog[] = {
        ADDI(T0, 0, 0),       // 0x00 i = 0
        ADDI(S0, 0, 0),       // 0x04 err = 0
        ADDI(T3, 0, n_iters), // 0x08 N
        ADDI(S1, 0, 0x234),   // 0x0c expected word
        ADDI(S2, 0, 0x34),    // 0x10 expected byte
        // loop:
        ADDI(T1, T0, 0x55), // 0x14
        SW(T1, 0, 0x600),   // 0x18 store A
        LW(T2, 0, 0x604),   // 0x1c load B right after the store
        BEQ(T2, S1, 8),     // 0x20
        ADDI(S0, S0, 1),    // 0x24 err++
        SW(T1, 0, 0x600),   // 0x28 store A again
        LBU(T2, 0, 0x604),  // 0x2c byte load right after the store
        BEQ(T2, S2, 8),     // 0x30
        ADDI(S0, S0, 1),    // 0x34 err++
        ADDI(T0, T0, 1),    // 0x38 i++
        BLT(T0, T3, -0x28), // 0x3c -> 0x14
        SW(S0, 0, 0x608),   // 0x40 publish errors
        EBREAK,             // 0x44
    };
    for (unsigned i = 0; i < sizeof(prog) / 4; i++)
        bar_write(ADDR_IMEM + i * 4, prog[i]);
    bar_write(ADDR_DMEM + 0x600, 0);
    bar_write(ADDR_DMEM + 0x604, 0x234);
    bar_write(ADDR_DMEM + 0x608, 0xFFFFFFFF);

    bar_write(ADDR_CTRL, 0x01); // run
    // Host writes to an unrelated word in pairs; the phase drifts by `period`
    uint64_t cyc = 0;
    for (int guard = 0; guard < 4000000; guard++) {
        if (cyc % period == 0) {
            bar_write(ADDR_DMEM + 0x700, (uint32_t)cyc); // W_LO
            bar_write(ADDR_DMEM + 0x704, (uint32_t)cyc); // W_HI
            cyc += 2;
        } else {
            tick();
            cyc++;
        }
        if ((guard & 1023) == 0 && (bar_read(ADDR_STATUS) & 2))
            break;
    }
    uint32_t halted = bar_read(ADDR_STATUS) & 2;
    uint32_t errs = bar_read(ADDR_DMEM + 0x608);
    printf("  host write pair every %2d cycles: %s, %u load errors in %d iterations\n", period,
           halted ? "halted" : "TIMEOUT", errs, n_iters);
    return halted && errs == 0;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    soc = new Vriscv_soc;
    soc->rst_n = 0;
    soc->clk = 0;
    soc->wen = 0;
    soc->ren = 0;
    tick();
    soc->rst_n = 1;
    tick();

    printf("=== Store->load with concurrent host DMEM writes ===\n");
    int pass = 1;
    const int periods[] = {3, 5, 7, 11, 13};
    for (int p : periods)
        pass &= run(p, 2000);
    printf("%s\n", pass ? "=== ALL TESTS PASSED ===" : "=== TEST FAILED ===");
    delete soc;
    return pass ? 0 : 1;
}
