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
