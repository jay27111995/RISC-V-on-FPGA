// sim_protocol.h - Wire protocol between host tools and tb/sim_server
// ============================================================================
// Shared by host/src/pcie_vfio.c (client) and tb/sim_server.cpp (server).
// Valid C and C++.
// ============================================================================

#ifndef SIM_PROTOCOL_H
#define SIM_PROTOCOL_H

#include <stdint.h>

#define SIM_SOCKET_PATH "/tmp/riscv_sim.sock"

// Command codes (SimRequest.cmd)
#define SIM_CMD_READ64 1  // Read 64 bits at BAR offset            -> data
#define SIM_CMD_WRITE64 2 // Write 64 bits at BAR offset
#define SIM_CMD_RESET 3   // Pulse the SoC reset (memories keep contents)
#define SIM_CMD_STATUS 4  // Returns simulated cycle count in data
#define SIM_CMD_EXIT 5    // Ask the server to shut down
#define SIM_CMD_ADVANCE 6 // Run `data` clock cycles (models host time passing)

// Status codes (SimResponse.status)
#define SIM_OK 0
#define SIM_ERR_TIMEOUT 1 // AXI handshake did not complete
#define SIM_ERR_BADCMD 2

typedef struct {
    uint32_t cmd;
    uint32_t offset;
    uint64_t data;
} SimRequest;

typedef struct {
    uint32_t status;
    uint32_t reserved;
    uint64_t data;
} SimResponse;

#ifdef __cplusplus
static_assert(sizeof(SimRequest) == 16, "SimRequest size mismatch");
static_assert(sizeof(SimResponse) == 16, "SimResponse size mismatch");
#else
_Static_assert(sizeof(SimRequest) == 16, "SimRequest size mismatch");
_Static_assert(sizeof(SimResponse) == 16, "SimResponse size mismatch");
#endif

#endif // SIM_PROTOCOL_H
