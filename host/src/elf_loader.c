// RISC-V ELF Loader
// ============================================================================
// Loads an ELF file, putting .text in IMEM and .rodata/.data in DMEM
// ============================================================================

#include "riscv_lib.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// ----------------------------------------------------------------------------
// Main
// ----------------------------------------------------------------------------

int main(int argc, char *argv[]) {
    const char *pci_addr = "0000:31:00.0";
    int iommu_group = 52;
    const char *elffile = NULL;
    int run_time_ms = 10;
    int no_run = 0;

    // Parse arguments
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--no-run") == 0) {
            no_run = 1;
        } else if (strstr(argv[i], ".elf")) {
            elffile = argv[i];
        } else if (strncmp(argv[i], "sim", 3) == 0 || strstr(argv[i], ":")) {
            pci_addr = argv[i];
        } else if (argv[i][0] >= '0' && argv[i][0] <= '9') {
            if (strchr(argv[i], '.')) {
                pci_addr = argv[i];
            } else {
                int val = atoi(argv[i]);
                if (val < 100) {
                    iommu_group = val;
                } else {
                    run_time_ms = val;
                }
            }
        }
    }

    if (!elffile) {
        printf("Usage: %s <program.elf> [pci_addr] [iommu_group] [run_time_ms]\n", argv[0]);
        return 1;
    }

    printf("RISC-V ELF Loader\n");
    printf("=================\n");
    printf("PCI: %s, IOMMU group: %d\n", pci_addr, iommu_group);
    printf("ELF: %s\n", elffile);
    printf("\n");

    if (vfio_init(pci_addr, iommu_group) < 0) {
        return 1;
    }

    // Stop and reset CPU
    cpu_stop();
    cpu_reset();

    // Load ELF
    if (load_elf_file(elffile) < 0) {
        vfio_cleanup();
        return 1;
    }

    // Clear UART pointers
    uart_reset();

    printf("\nUART pointers cleared\n");

    if (no_run) {
        printf("Program loaded (--no-run).\n");
    } else {
        printf("Running CPU for %d ms...\n", run_time_ms);
        cpu_run();
        usleep(run_time_ms * 1000);
        cpu_stop();

        uint32_t pc = read32(BAR_PC);
        uint32_t cycles = read32(BAR_CYCLES);
        uint32_t instrs = read32(BAR_INSTRS);

        printf("\n=== Results ===\n");
        printf("PC:     0x%08X\n", pc);
        printf("Cycles: %u\n", cycles);
        printf("Instrs: %u\n", instrs);

        printf("\nTX_HEAD: %u\n", read_dmem(UART_TX_HEAD));
        printf("TX_TAIL: %u\n", read_dmem(UART_TX_TAIL));
    }

    vfio_cleanup();
    return 0;
}
