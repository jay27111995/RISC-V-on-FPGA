//=============================================================================
// sim_server.cpp - Co-simulation server for the RISC-V SoC
//
// Runs the Verilator model of axi_core_hw (the same module that sits behind the
// PCIe AXI-Lite BAR in the bitstream: bus64to32 -> bus_sniffer -> riscv_soc)
// and exposes the BAR over a UNIX socket. Host tools (elf_loader, uart_console,
// riscv_host, ...) run unchanged: pass "sim" instead of the PCI address.
//
// Time model: the simulated clock only advances while the host does something.
//   * every BAR access costs the AXI handshake cycles it really needs
//   * SIM_CMD_ADVANCE runs N free cycles; the host library maps usleep(us) to
//     us * RISCV_SIM_MHZ cycles, so "wait 10 ms" means 10 ms of simulated time
// This makes runs fully deterministic (no dependence on wall-clock speed).
//
// Usage: ./sim_server [-v] [-s socket] [-w wave.vcd] [-1]
//   -v   verbose (log every command)
//   -s   socket path (default /tmp/riscv_sim.sock, env RISCV_SIM_SOCK)
//   -w   dump a VCD waveform
//   -1   exit when the first client disconnects (one-shot, used by test runners)
//=============================================================================
#include "Vaxi_core_hw.h"
#ifdef SIM_TRACE
#include "Vaxi_core_hw___024root.h"
#endif
#include "sim_protocol.h"
#include "verilated.h"
#include "verilated_vcd_c.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static Vaxi_core_hw *dut;
static VerilatedVcdC *tfp;
static uint64_t cycle = 0;
static bool verbose = false;
static const int AXI_TIMEOUT = 2000; // cycles

#ifdef SIM_TRACE
//-----------------------------------------------------------------------------
// Pipeline trace (build with: TRACE=1 ./build_sim_server.sh)
//
// Keeps the last TRACE_DEPTH cycles of key CPU signals in a ring buffer and
// dumps them when the trap condition fires, without any host interaction (so
// timing-sensitive bugs are not perturbed). Trap: after the PC has been at
// >= 0x10000000, it drops below 0x1000 (e.g. an unintended jump to the boot
// stub). The CPU is then held stopped by freezing the trace and exiting.
//-----------------------------------------------------------------------------
#define TRACE_DEPTH 4096
struct TraceEnt {
    uint64_t cyc;
    uint32_t if_pc, id_pc, mepc, mcause, mem_addr, wb_pc4, wb_rd_data, mstatus;
    uint8_t id_v, ex1_v, ex2_v, mem_v, wb_v, irq_taken, stall, flush, mem_we, wb_rd;
};
static TraceEnt trace_buf[TRACE_DEPTH];
static uint64_t trace_n = 0;
static bool trace_seen_high = false;
static bool trace_fired = false;

static void trace_sample() {
    auto *r = dut->rootp;
#define S(x) r->axi_core_hw__DOT__u_soc__DOT__##x
    TraceEnt &e = trace_buf[trace_n++ % TRACE_DEPTH];
    e.cyc = cycle;
    e.if_pc = S(if_pc);
    e.id_pc = S(id_pc);
    e.mepc = S(csr_mepc);
    e.mcause = S(csr_mcause);
    e.mstatus = S(csr_mstatus);
    e.mem_addr = S(mem_alu_result);
    e.wb_pc4 = S(wb_pc_plus4);
    e.wb_rd = S(wb_rd);
    e.wb_rd_data = S(wb_rd_data);
    e.id_v = S(id_valid);
    e.ex1_v = S(ex1_valid);
    e.ex2_v = S(ex2_valid);
    e.mem_v = S(mem_valid);
    e.wb_v = S(wb_valid);
    e.irq_taken = S(interrupt_taken);
    e.stall = S(stall);
    e.flush = S(flush);
    e.mem_we = S(cpu_dmem_we);
    bool running = S(cpu_running);
#undef S
    if (!running || trace_fired)
        return;
    if (e.if_pc >= 0x10000000u)
        trace_seen_high = true;
    else if (trace_seen_high && e.if_pc < 0x1000u) {
        trace_fired = true;
        FILE *f =
            fopen(getenv("SIM_TRACE_FILE") ? getenv("SIM_TRACE_FILE") : "/tmp/sim_trace.txt", "w");
        fprintf(f, "# trap at cycle %lu: if_pc=0x%08x\n", (unsigned long)cycle, e.if_pc);
        fprintf(f, "#      cycle    if_pc    id_pc v1234W irq stl fl  mem_addr we  wb_pc-4  "
                   "rd=data          mepc   mcause  mstatus\n");
        uint64_t start = trace_n > TRACE_DEPTH ? trace_n - TRACE_DEPTH : 0;
        for (uint64_t i = start; i < trace_n; i++) {
            TraceEnt &t = trace_buf[i % TRACE_DEPTH];
            fprintf(f,
                    "%12lu %08x %08x %d%d%d%d%d  %d   %d   %d  %08x  %d  %08x  x%-2u=%08x %08x "
                    "%08x %08x\n",
                    (unsigned long)t.cyc, t.if_pc, t.id_pc, t.id_v, t.ex1_v, t.ex2_v, t.mem_v,
                    t.wb_v, t.irq_taken, t.stall, t.flush, t.mem_addr, t.mem_we, t.wb_pc4 - 4,
                    t.wb_rd, t.wb_rd_data, t.mepc, t.mcause, t.mstatus);
        }
        fclose(f);
        fprintf(stderr, "sim_server: TRACE TRAP at cycle %lu (if_pc=0x%08x), trace written\n",
                (unsigned long)cycle, e.if_pc);
    }
}
#endif

static void tick() {
    dut->clk = 0;
    dut->eval();
    if (tfp)
        tfp->dump(cycle * 2);
    dut->clk = 1;
    dut->eval();
    if (tfp)
        tfp->dump(cycle * 2 + 1);
    cycle++;
#ifdef SIM_TRACE
    trace_sample();
#endif
}

static void init_dut() {
    dut->clk = 0;
    dut->cpu_clk = 0;
    dut->rst = 1;
    dut->axi_lite_s_awvalid = 0;
    dut->axi_lite_s_wvalid = 0;
    dut->axi_lite_s_bready = 1;
    dut->axi_lite_s_arvalid = 0;
    dut->axi_lite_s_rready = 1;
    dut->axi_lite_s_wstrb = 0xFF;
    dut->axm_m0_awready = 1;
    dut->axm_m0_wready = 1;
    dut->axm_m0_bvalid = 0;
    dut->axm_m0_arready = 1;
    dut->axm_m0_rvalid = 0;
    for (int i = 0; i < 10; i++)
        tick();
    dut->rst = 0;
    for (int i = 0; i < 5; i++)
        tick();
}

// AXI-Lite write; returns false on handshake timeout
static bool axi_write(uint32_t addr, uint64_t data) {
    dut->axi_lite_s_awaddr = addr;
    dut->axi_lite_s_wdata = data;
    dut->axi_lite_s_awvalid = 1;
    dut->axi_lite_s_wvalid = 1;

    int n = AXI_TIMEOUT;
    while (!(dut->axi_lite_s_awready && dut->axi_lite_s_wready) && n-- > 0)
        tick();
    if (n <= 0)
        return false;
    tick();
    dut->axi_lite_s_awvalid = 0;
    dut->axi_lite_s_wvalid = 0;

    n = AXI_TIMEOUT;
    while (!dut->axi_lite_s_bvalid && n-- > 0)
        tick();
    if (n <= 0)
        return false;
    tick();
    // Settle: let the 64->32 adapter finish before the next access
    for (int i = 0; i < 5; i++)
        tick();
    return true;
}

// AXI-Lite read; returns false on handshake timeout
static bool axi_read(uint32_t addr, uint64_t &data) {
    dut->axi_lite_s_araddr = addr;
    dut->axi_lite_s_arvalid = 1;

    int n = AXI_TIMEOUT;
    while (!dut->axi_lite_s_arready && n-- > 0)
        tick();
    if (n <= 0)
        return false;
    tick();
    dut->axi_lite_s_arvalid = 0;

    n = AXI_TIMEOUT;
    while (!dut->axi_lite_s_rvalid && n-- > 0)
        tick();
    if (n <= 0)
        return false;
    data = dut->axi_lite_s_rdata;
    tick();
    return true;
}

static void soc_reset() {
    dut->rst = 1;
    for (int i = 0; i < 10; i++)
        tick();
    dut->rst = 0;
    for (int i = 0; i < 5; i++)
        tick();
}

static int read_full(int fd, void *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, (char *)buf + got, len - got);
        if (n <= 0)
            return -1;
        got += (size_t)n;
    }
    return 0;
}

// Returns true if the server should shut down
static bool serve_client(int fd) {
    SimRequest req;
    while (read_full(fd, &req, sizeof(req)) == 0) {
        SimResponse rsp = {SIM_OK, 0, 0};
        bool exit_req = false;

        switch (req.cmd) {
        case SIM_CMD_READ64:
            if (!axi_read(req.offset, rsp.data))
                rsp.status = SIM_ERR_TIMEOUT;
            break;
        case SIM_CMD_WRITE64:
            if (!axi_write(req.offset, req.data))
                rsp.status = SIM_ERR_TIMEOUT;
            break;
        case SIM_CMD_RESET:
            soc_reset();
            break;
        case SIM_CMD_STATUS:
            rsp.data = cycle;
            break;
        case SIM_CMD_ADVANCE:
            for (uint64_t i = 0; i < req.data; i++)
                tick();
            break;
        case SIM_CMD_EXIT:
            exit_req = true;
            break;
        default:
            rsp.status = SIM_ERR_BADCMD;
        }

        if (verbose && req.cmd != SIM_CMD_ADVANCE)
            fprintf(stderr, "[%10lu] cmd=%u off=0x%05x wdata=0x%016lx -> st=%u rdata=0x%016lx\n",
                    (unsigned long)cycle, req.cmd, req.offset, (unsigned long)req.data, rsp.status,
                    (unsigned long)rsp.data);

        if (write(fd, &rsp, sizeof(rsp)) != (ssize_t)sizeof(rsp))
            return false;
        if (exit_req)
            return true;
    }
    return false;
}

static const char *sock_path;
static void on_signal(int) {
    unlink(sock_path);
    _exit(0);
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    sock_path = getenv("RISCV_SIM_SOCK") ? getenv("RISCV_SIM_SOCK") : SIM_SOCKET_PATH;
    const char *vcd = nullptr;
    bool one_shot = false;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-v"))
            verbose = true;
        else if (!strcmp(argv[i], "-1"))
            one_shot = true;
        else if (!strcmp(argv[i], "-s") && i + 1 < argc)
            sock_path = argv[++i];
        else if (!strcmp(argv[i], "-w") && i + 1 < argc)
            vcd = argv[++i];
        else {
            fprintf(stderr, "Usage: %s [-v] [-1] [-s socket] [-w wave.vcd]\n", argv[0]);
            return 1;
        }
    }

    dut = new Vaxi_core_hw;
    if (vcd) {
        Verilated::traceEverOn(true);
        tfp = new VerilatedVcdC;
        dut->trace(tfp, 99);
        tfp->open(vcd);
    }
    init_dut();

    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
    unlink(sock_path);
    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(srv, 4) < 0) {
        perror("sim_server: bind/listen");
        return 1;
    }
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGPIPE, SIG_IGN);

    fprintf(stderr, "sim_server: listening on %s\n", sock_path);
    bool done = false;
    while (!done) {
        int fd = accept(srv, nullptr, nullptr);
        if (fd < 0)
            continue;
        done = serve_client(fd) || one_shot;
        close(fd);
    }

    fprintf(stderr, "sim_server: exiting after %lu cycles\n", (unsigned long)cycle);
    if (tfp) {
        tfp->close();
        delete tfp;
    }
    dut->final();
    delete dut;
    unlink(sock_path);
    return 0;
}
