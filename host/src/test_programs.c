// Program Tests
// ============================================================================
// Loads C programs built in sw/build/ (ELF), drives them over the virtual UART
// and checks their output. Works on hardware and in co-simulation:
//   ./bin/test_programs <pci_addr> <iommu_group>
//   ./bin/test_programs sim 0
// ============================================================================

#include "riscv_common.h"

typedef struct {
    const char *elf;    // file name in sw/build/
    const char *input;  // typed into the UART (space terminates a number)
    const char *expect; // must appear in the output
} program_test_t;

static const program_test_t tests[] = {
    {"sum.elf", "10 ", "Sum(1..10) = 55"},
    {"factorial.elf", "5 ", "5! = 120"},
    {"hello_sum.elf", "3 4 ", "3 + 4 = 7"},
};

static int find_elf(const char *name, char *path, size_t len) {
    const char *dirs[] = {"../sw/build", "sw/build", ".", NULL};
    for (int i = 0; dirs[i]; i++) {
        snprintf(path, len, "%s/%s", dirs[i], name);
        if (access(path, R_OK) == 0)
            return 0;
    }
    return -1;
}

static int run_program(const program_test_t *t) {
    char path[256];
    char out[2048];

    printf("=== Test: %s (input \"%s\") ===\n", t->elf, t->input);
    if (find_elf(t->elf, path, sizeof(path)) < 0) {
        printf("  ERROR: %s not found. Build with: cd sw && ./build_all.sh\n", t->elf);
        return 0;
    }

    cpu_stop();
    cpu_reset();
    if (load_elf_file(path) < 0)
        return 0;
    uart_reset();
    cpu_run();

    uart_send(t->input);
    int n = uart_read_until(out, sizeof(out), "===END===", 2000);
    cpu_stop();

    printf("  --- UART output ---\n%s\n  -------------------\n", out);
    int pass = n >= 0 && strstr(out, t->expect) != NULL;
    if (!pass)
        printf("  expected \"%s\"%s\n", t->expect, n < 0 ? " (timed out, no ===END===)" : "");
    print_perf_counters();
    printf("=== %s ===\n\n", pass ? "PASS" : "FAIL");
    return pass;
}

int main(int argc, char *argv[]) {
    if (common_init(argc, argv, "Program Tests") < 0)
        return 1;

    int n = sizeof(tests) / sizeof(tests[0]);
    int passed = 0;
    int result[sizeof(tests) / sizeof(tests[0])];
    for (int i = 0; i < n; i++) {
        result[i] = run_program(&tests[i]);
        passed += result[i];
    }

    printf("================================================================================\n");
    printf("Summary:\n");
    for (int i = 0; i < n; i++)
        printf("  %-16s %s\n", tests[i].elf, result[i] ? "PASS" : "FAIL");
    printf("  %d/%d passed\n", passed, n);
    printf("================================================================================\n");

    common_cleanup();
    return passed == n ? 0 : 1;
}
