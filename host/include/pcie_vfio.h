// PCIe VFIO Interface
// ============================================================================
// Low-level VFIO setup and BAR access functions for PCIe devices.
// ============================================================================

#ifndef PCIE_VFIO_H
#define PCIE_VFIO_H

#include <stddef.h>
#include <stdint.h>
#include <unistd.h>

// Initialize the BAR backend and map BAR0.
//   pci_addr "sim" or "sim:<socket>"  -> co-simulation (tb/sim_server)
//   anything else                      -> real hardware via VFIO
// Returns 0 on success, -1 on failure
int vfio_init(const char *pci_addr, int iommu_group);

// Clean up VFIO resources
void vfio_cleanup(void);

// Get BAR0 size (valid after vfio_init)
size_t vfio_get_bar_size(void);

// 64-bit BAR access (native width)
void write64(uint32_t offset, uint64_t value);
uint64_t read64(uint32_t offset);

// 32-bit BAR access (handles 64-bit BAR alignment)
void write32(uint32_t offset, uint32_t value);
uint32_t read32(uint32_t offset);

// True when the backend is the co-simulation server
int vfio_is_sim(void);

// Simulated cycles per microsecond of host time (default 250 = real 250 MHz
// clock; override with RISCV_SIM_MHZ).
// On hardware host_usleep() is plain usleep(). In co-simulation there is no
// wall clock, so it advances the simulated clock instead and returns at once.
int host_usleep(useconds_t us);
#define usleep host_usleep

// Simulation-only helpers (no-ops / -1 on hardware)
int sim_reset(void);       // pulse SoC reset
uint64_t sim_cycles(void); // simulated cycle count
void sim_shutdown(void);   // ask sim_server to exit

#endif // PCIE_VFIO_H
