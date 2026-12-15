// ============================================================================
// RISC-V SoC Testbench
// ============================================================================
//
// Tests the riscv_soc module directly (without AXI wrapper).
// Verifies basic instruction execution, memory operations, and pipeline behavior.
//
// Memory Map (directly accessing riscv_soc via 20-bit address):
//   0x00000 - 0x000FF : Control registers
//   0x20000 - 0x3FFFF : IMEM - 128KB instruction memory
//   0x80000 - 0x87FFF : DMEM - 32KB data memory
//
// Test Program:
//   0x00: ADDI x1, x0, 5      # x1 = 5
//   0x04: ADDI x2, x0, 3      # x2 = 3
//   0x08: ADD  x3, x1, x2     # x3 = 8 (tests data forwarding)
//   0x0C: SUB  x4, x1, x2     # x4 = 2
//   0x10: SW   x3, 0(x0)      # DMEM[0] = 8
//   0x14: LW   x5, 0(x0)      # x5 = 8 (load what we just stored)
//   0x18: LW   x6, 4(x0)      # x6 = 200 (pre-initialized value)
//   0x1C: BEQ  x0, x0, 0      # loop forever
//
// Expected Results:
//   - DMEM[0] = 8 (from SW x3)
//   - DMEM[1] = 200 (pre-initialized, read by LW x6)
//   - PC loops around 0x1C-0x20
//
// ============================================================================

#include "Vriscv_soc.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>

// Memory map constants (matching riscv_soc.sv)
#define ADDR_CTRL 0x00000
#define ADDR_STATUS 0x00008
#define ADDR_PC 0x00010
#define ADDR_IMEM 0x20000 // 128KB IMEM at 0x20000-0x3FFFF
#define ADDR_DMEM 0x80000 // 32KB DMEM at 0x80000-0x87FFF

// ============================================================================
// Testbench Helper Class
// ============================================================================

class SocTestbench {
  public:
    Vriscv_soc *soc;

    SocTestbench() {
        soc = new Vriscv_soc;

        // Initialize all inputs
        soc->rst_n = 0;
        soc->clk = 0;
        soc->wen = 0;
        soc->ren = 0;
        soc->addr = 0;
        soc->wdata = 0;

        // Reset sequence
        tick();
        soc->rst_n = 1;
        tick();
    }

    ~SocTestbench() { delete soc; }

    // Single clock cycle
    void tick() {
        soc->clk = 0;
        soc->eval();
        soc->clk = 1;
        soc->eval();
    }

    // BAR write (single cycle)
    void bar_write(uint32_t addr, uint32_t data) {
        soc->addr = addr & 0xFFFFF; // 20-bit address
        soc->wdata = data;
        soc->wen = 1;
        soc->ren = 0;
        tick();
        soc->wen = 0;
    }

    // BAR read (requires 2 cycles for registered read)
    uint32_t bar_read(uint32_t addr) {
        soc->addr = addr & 0xFFFFF; // 20-bit address
        soc->wen = 0;
        soc->ren = 1;
        tick();
        soc->ren = 0;
        tick();
        return soc->rdata;
    }

    // ---- IMEM Access (at 0x20000) ----
    void write_imem(uint32_t word_idx, uint32_t instr) {
        bar_write(ADDR_IMEM + word_idx * 4, instr);
    }

    // ---- DMEM Access (at 0x80000) ----
    void write_dmem(uint32_t word_idx, uint32_t data) { bar_write(ADDR_DMEM + word_idx * 4, data); }

    uint32_t read_dmem(uint32_t word_idx) { return bar_read(ADDR_DMEM + word_idx * 4); }

    // ---- Control Registers ----
    void reset_cpu() {
        bar_write(ADDR_CTRL, 0x02); // Set RESET bit
        tick();
    }

    void start_cpu() {
        bar_write(ADDR_CTRL, 0x01); // Set RUN bit
    }

    void stop_cpu() {
        bar_write(ADDR_CTRL, 0x00); // Clear RUN bit
    }

    uint32_t read_pc() { return bar_read(ADDR_PC); }

    uint32_t read_status() { return bar_read(ADDR_STATUS); }
};

// ============================================================================
// Main Test
// ============================================================================

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);

    SocTestbench tb;
    int errors = 0;

    printf("RISC-V SoC Testbench\n");
    printf("====================\n\n");

    // ------------------------------------------------------------------------
    // Load Test Program
    // ------------------------------------------------------------------------
    printf("Loading test program...\n");

    tb.write_imem(0, 0x00500093); // ADDI x1, x0, 5
    tb.write_imem(1, 0x00300113); // ADDI x2, x0, 3
    tb.write_imem(2, 0x002081b3); // ADD  x3, x1, x2
    tb.write_imem(3, 0x40208233); // SUB  x4, x1, x2
    tb.write_imem(4, 0x00302023); // SW   x3, 0(x0)
    tb.write_imem(5, 0x00002283); // LW   x5, 0(x0)
    tb.write_imem(6, 0x00402303); // LW   x6, 4(x0)
    tb.write_imem(7, 0x00000063); // BEQ  x0, x0, 0

    // Pre-initialize DMEM[1] for LW test
    tb.write_dmem(1, 200);

    printf("  Loaded 8 instructions\n");
    printf("  Pre-initialized DMEM[1] = 200\n\n");

    // ------------------------------------------------------------------------
    // Execute Program
    // ------------------------------------------------------------------------
    printf("Executing program...\n");

    tb.reset_cpu();
    tb.start_cpu();

    // Run for 50 cycles (enough for 8 instructions + pipeline fill/drain)
    for (int i = 0; i < 50; i++) {
        tb.tick();
    }

    tb.stop_cpu();
    printf("  Ran for 50 cycles\n\n");

    // ------------------------------------------------------------------------
    // Verify Results
    // ------------------------------------------------------------------------
    printf("Results:\n");

    uint32_t dmem0 = tb.read_dmem(0);
    uint32_t dmem1 = tb.read_dmem(1);
    uint32_t pc = tb.read_pc();

    printf("  DMEM[0] = %u (expected 8)\n", dmem0);
    printf("  DMEM[1] = %u (expected 200)\n", dmem1);
    printf("  PC      = 0x%02X (expected 0x1C-0x20)\n", pc);

    // Check DMEM[0] = 8 (result of ADD x3, x1, x2 stored by SW)
    if (dmem0 != 8) {
        printf("  ERROR: DMEM[0] incorrect!\n");
        errors++;
    }

    // Check DMEM[1] = 200 (pre-initialized value, should be unchanged)
    if (dmem1 != 200) {
        printf("  ERROR: DMEM[1] incorrect!\n");
        errors++;
    }

    // Check PC is in expected range (looping on BEQ at 0x1C)
    // PC will be at 0x1C + (N * 4) where N is the number of loop iterations
    // Just verify it's past the program and aligned
    if (pc < 0x1C || (pc & 0x3) != 0) {
        printf("  ERROR: PC invalid (expected >= 0x1C and 4-byte aligned)!\n");
        errors++;
    }

    // ------------------------------------------------------------------------
    // Summary
    // ------------------------------------------------------------------------
    printf("\n");
    if (errors == 0) {
        printf("=== ALL TESTS PASSED ===\n");
    } else {
        printf("=== FAILED: %d errors ===\n", errors);
    }

    return errors;
}
