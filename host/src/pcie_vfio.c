// PCIe VFIO Interface
// ============================================================================
// Low-level VFIO setup and BAR access functions for PCIe devices.
//
// Usage:
//   1. Call vfio_init() with PCI address and IOMMU group
//   2. Use read32/write32 or read64/write64 to access BAR registers
//   3. Call vfio_cleanup() when done (optional, OS cleans up on exit)
// ============================================================================

#include "pcie_vfio.h"
#include "sim_protocol.h"

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <linux/vfio.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

// Global state
static volatile uint64_t *bar64 = NULL;
static size_t bar_size = 0;
static int container_fd = -1;
static int group_fd = -1;
static int device_fd = -1;

// ----------------------------------------------------------------------------
// Co-simulation backend (talks to tb/sim_server over a UNIX socket)
// ----------------------------------------------------------------------------

#undef usleep // pcie_vfio.h redirects usleep -> host_usleep; we need the real one

static int sim_fd = -1;

static int sim_xfer(uint32_t cmd, uint32_t offset, uint64_t data, uint64_t *out) {
    SimRequest req = {.cmd = cmd, .offset = offset, .data = data};
    SimResponse rsp;
    if (write(sim_fd, &req, sizeof(req)) != (ssize_t)sizeof(req)) {
        perror("sim: write");
        exit(2);
    }
    size_t got = 0;
    while (got < sizeof(rsp)) {
        ssize_t n = read(sim_fd, (char *)&rsp + got, sizeof(rsp) - got);
        if (n <= 0) {
            fprintf(stderr, "sim: server closed connection\n");
            exit(2);
        }
        got += (size_t)n;
    }
    if (rsp.status != SIM_OK) {
        fprintf(stderr, "sim: command %u @0x%x failed (status %u)\n", cmd, offset, rsp.status);
    }
    if (out)
        *out = rsp.data;
    return (int)rsp.status;
}

static int sim_connect(const char *path) {
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    sim_fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sim_fd < 0) {
        perror("sim: socket");
        return -1;
    }
    if (connect(sim_fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "sim: cannot connect to %s (%s) - is sim_server running?\n", path,
                strerror(errno));
        close(sim_fd);
        sim_fd = -1;
        return -1;
    }
    return 0;
}

int vfio_is_sim(void) {
    return sim_fd >= 0;
}

int sim_reset(void) {
    return sim_fd >= 0 ? sim_xfer(SIM_CMD_RESET, 0, 0, NULL) : -1;
}

uint64_t sim_cycles(void) {
    uint64_t c = 0;
    if (sim_fd >= 0)
        sim_xfer(SIM_CMD_STATUS, 0, 0, &c);
    return c;
}

void sim_shutdown(void) {
    if (sim_fd >= 0)
        sim_xfer(SIM_CMD_EXIT, 0, 0, NULL);
}

int host_usleep(useconds_t us) {
    if (sim_fd < 0)
        return usleep(us);
    static double cycles_per_us = -1;
    if (cycles_per_us < 0) {
        const char *e = getenv("RISCV_SIM_MHZ");
        cycles_per_us = e ? atof(e) : 500.0;
    }
    uint64_t cycles = (uint64_t)(cycles_per_us * (double)us);
    if (cycles)
        sim_xfer(SIM_CMD_ADVANCE, 0, cycles, NULL);
    return 0;
}

// ----------------------------------------------------------------------------
// BAR Access Functions
// ----------------------------------------------------------------------------

void write64(uint32_t offset, uint64_t value) {
    if (sim_fd >= 0) {
        sim_xfer(SIM_CMD_WRITE64, offset, value, NULL);
        return;
    }
    bar64[offset / 8] = value;
}

uint64_t read64(uint32_t offset) {
    if (sim_fd >= 0) {
        uint64_t v = ~0ULL;
        sim_xfer(SIM_CMD_READ64, offset, 0, &v);
        return v;
    }
    return bar64[offset / 8];
}

void write32(uint32_t offset, uint32_t value) {
    // Handle 32-bit writes properly for 64-bit BAR
    uint32_t aligned_offset = offset & ~7; // Align to 8 bytes
    uint64_t current = read64(aligned_offset);

    if (offset & 4) {
        // Upper 32 bits
        current = (current & 0xFFFFFFFF) | ((uint64_t)value << 32);
    } else {
        // Lower 32 bits
        current = (current & 0xFFFFFFFF00000000ULL) | value;
    }
    write64(aligned_offset, current);
}

uint32_t read32(uint32_t offset) {
    uint64_t qword = read64(offset & ~7); // Align to 8 bytes
    if (offset & 4) {
        return (uint32_t)(qword >> 32); // Upper 32 bits
    } else {
        return (uint32_t)qword; // Lower 32 bits
    }
}

// ----------------------------------------------------------------------------
// VFIO Setup
// ----------------------------------------------------------------------------

int vfio_init(const char *pci_addr, int iommu_group) {
    if (strncmp(pci_addr, "sim", 3) == 0) {
        const char *path = pci_addr[3] == ':' ? pci_addr + 4 : getenv("RISCV_SIM_SOCK");
        if (!path || !*path)
            path = SIM_SOCKET_PATH;
        if (sim_connect(path) < 0)
            return -1;
        bar_size = 0x100000;
        if (getenv("VFIO_QUIET") == NULL)
            printf("Connected to sim_server at %s\n", path);
        return 0;
    }
    char group_path[64];
    struct vfio_group_status group_status = {.argsz = sizeof(group_status)};
    struct vfio_device_info device_info = {.argsz = sizeof(device_info)};
    struct vfio_region_info region_info = {.argsz = sizeof(region_info),
                                           .index = VFIO_PCI_BAR2_REGION_INDEX};

    // Open VFIO container
    container_fd = open("/dev/vfio/vfio", O_RDWR);
    if (container_fd < 0) {
        perror("Failed to open /dev/vfio/vfio");
        return -1;
    }

    // Check API version
    if (ioctl(container_fd, VFIO_GET_API_VERSION) != VFIO_API_VERSION) {
        fprintf(stderr, "VFIO API version mismatch\n");
        return -1;
    }

    // Check IOMMU support
    if (!ioctl(container_fd, VFIO_CHECK_EXTENSION, VFIO_TYPE1_IOMMU)) {
        fprintf(stderr, "VFIO Type1 IOMMU not supported\n");
        return -1;
    }

    // Open IOMMU group
    snprintf(group_path, sizeof(group_path), "/dev/vfio/%d", iommu_group);
    group_fd = open(group_path, O_RDWR);
    if (group_fd < 0) {
        perror("Failed to open VFIO group");
        return -1;
    }

    // Check group is viable
    if (ioctl(group_fd, VFIO_GROUP_GET_STATUS, &group_status) < 0) {
        perror("Failed to get group status");
        return -1;
    }
    if (!(group_status.flags & VFIO_GROUP_FLAGS_VIABLE)) {
        fprintf(stderr, "VFIO group not viable (all devices must be bound to vfio-pci)\n");
        return -1;
    }

    // Add group to container
    if (ioctl(group_fd, VFIO_GROUP_SET_CONTAINER, &container_fd) < 0) {
        perror("Failed to set container");
        return -1;
    }

    // Set IOMMU type
    if (ioctl(container_fd, VFIO_SET_IOMMU, VFIO_TYPE1_IOMMU) < 0) {
        perror("Failed to set IOMMU");
        return -1;
    }

    // Get device FD
    device_fd = ioctl(group_fd, VFIO_GROUP_GET_DEVICE_FD, pci_addr);
    if (device_fd < 0) {
        perror("Failed to get device FD");
        return -1;
    }

    // Get device info
    if (ioctl(device_fd, VFIO_DEVICE_GET_INFO, &device_info) < 0) {
        perror("Failed to get device info");
        return -1;
    }

    // Get BAR2 info
    if (ioctl(device_fd, VFIO_DEVICE_GET_REGION_INFO, &region_info) < 0) {
        perror("Failed to get BAR2 info");
        return -1;
    }

    // Map BAR2
    bar64 = mmap(NULL, region_info.size, PROT_READ | PROT_WRITE, MAP_SHARED, device_fd,
                 region_info.offset);
    if (bar64 == MAP_FAILED) {
        perror("Failed to mmap BAR2");
        bar64 = NULL;
        return -1;
    }

    bar_size = region_info.size;
    // Only print if not running in quiet mode (for uart_read)
    if (getenv("VFIO_QUIET") == NULL) {
        printf("BAR2 mapped at %p, size %zu bytes\n", (void *)bar64, bar_size);
    }
    return 0;
}

void vfio_cleanup(void) {
    if (sim_fd >= 0) {
        close(sim_fd);
        sim_fd = -1;
    }
    if (bar64 && bar64 != MAP_FAILED) {
        munmap((void *)bar64, bar_size);
        bar64 = NULL;
    }
    if (device_fd >= 0) {
        close(device_fd);
        device_fd = -1;
    }
    if (group_fd >= 0) {
        close(group_fd);
        group_fd = -1;
    }
    if (container_fd >= 0) {
        close(container_fd);
        container_fd = -1;
    }
}

size_t vfio_get_bar_size(void) {
    return bar_size;
}
