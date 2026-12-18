// RISC-V SoC
// ============================================================================
//
// A minimal RV32I CPU with 6-stage pipeline for high-frequency operation.
//
// Pipeline: IF -> ID -> EX1 -> EX2 -> MEM -> WB
//                       (fwd)  (ALU)
//
// The EX stage is split into EX1 (forwarding mux) and EX2 (ALU) to break
// the critical timing path: forwarding mux -> ALU -> result mux.
//
// Memory Map (active region selected by addr[19:17]):
//   0x0_0000 - 0x0_00FF  Control registers (256 bytes)
//   0x2_0000 - 0x3_FFFF  IMEM - 128KB instruction memory
//   0x4_0000 - 0x4_0FFF  Bus sniffer (4KB)
//   0x5_0000 - 0x5_0FFF  CPU Logger (4KB)
//   0x8_0000 - 0x8_7FFF  DMEM - 32KB data memory
//   0x4xxx  Bus sniffer logs (in axi_core_hw)
//   0x5xxx  CPU logger logs
//
// Address Decoding:
//   addr[19:12] = region select (8 bits)
//   addr[11:2]  = word index within region (ignore addr[1:0] byte offset)
//   addr[7:2]   = used for control reg decode (6 bits = 64 registers max)
//
// Control Registers (0x0xxx):
//   0x00  CTRL    [0] RUN, [1] RESET           (addr[7:2] == 0)
//   0x08  STATUS  [0] RUNNING, [1] HALTED      (addr[7:2] == 2)
//                 HALTED is set when EBREAK executes, cleared on RESET
//   0x10  PC      Current program counter      (addr[7:2] == 4)
//   0x20  CYCLES  Performance counter          (addr[7:2] == 8)
//   0x24  INSTRS  Instructions retired         (addr[7:2] == 9)
//   0x28  STALLS  Stall cycles                 (addr[7:2] == 10)
//   0x2C  BRANCHES Branch count                (addr[7:2] == 11)
//   0x30  BR_TAKEN Branches taken              (addr[7:2] == 12)
//   0x34  LOADS   Load count                   (addr[7:2] == 13)
//   0x38  STORES  Store count                  (addr[7:2] == 14)
//
// CPU Logger Registers (0x5xxx):
//   0x5000  LOG_COUNT   Total transactions logged (RO)
//   0x5004  LOG_CYCLE   Current cycle count (RO)
//   0x5008  LOG_CTRL    Control: [0]=enable (RW), [1]=clear (W), [2]=log_imem (RW)
//                       Default: enable=1, log_imem=0 (DMEM only)
//   0x5010  ENTRY[0]    Newest log entry (3 words)
//   0x5020  ENTRY[1]    Second newest, etc.
//
// Log entry format (96 bits):
//   [95:64] - data      (32 bits)
//   [63:32] - timestamp (32 bits - full cycle count)
//   [31:20] - reserved  (12 bits)
//   [19:2]  - address   (18 bits - word-aligned)
//   [1:0]   - type      (00=IFETCH, 01=DLOAD, 10=DSTORE)
//
// ============================================================================

module riscv_soc (
    input logic clk,
    input logic rst_n,

    // Host interface (32-bit, from bus64to32 adapter)
    input  logic [19:0] addr,
    input  logic [31:0] wdata,
    input  logic        wen,
    input  logic        ren,
    output logic [31:0] rdata
);

    // =========================================================================
    // Control Registers
    // =========================================================================

    logic        ctrl_run;
    logic        ctrl_reset;
    logic        cpu_halted;  // Set when EBREAK executed
    logic [31:0] cpu_pc;

    logic        cpu_rst;
    logic        cpu_running;

    assign cpu_rst = ~rst_n | ctrl_reset;
    assign cpu_running = ctrl_run & ~ctrl_reset & ~cpu_halted;

    // Forward declaration of EBREAK signal from WB stage
    logic wb_ebreak;

    always_ff @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            ctrl_run   <= 1'b0;
            ctrl_reset <= 1'b0;
            cpu_halted <= 1'b0;
        end else begin
            if (ctrl_reset) begin
                ctrl_reset <= 1'b0;
                cpu_halted <= 1'b0;  // Clear halted on reset
            end

            // EBREAK halts the CPU
            if (wb_ebreak && cpu_running) cpu_halted <= 1'b1;

            if (wen && addr[19:12] == 8'h00 && addr[7:2] == 6'd0) begin
                ctrl_run   <= wdata[0];
                ctrl_reset <= wdata[1];
                // Writing to CTRL clears halted state (allows restart)
                if (wdata[1])  // Reset also clears halted
                    cpu_halted <= 1'b0;
            end
        end
    end

    // =========================================================================
    // Performance Counters
    // =========================================================================
    //
    // Readable at:
    //   0x20 = CYCLES      - Total cycles since last reset
    //   0x24 = INSTRS      - Instructions retired (completed)
    //   0x28 = STALLS      - Stall cycles (load-use hazards)
    //   0x2C = BRANCHES    - Branch instructions executed
    //   0x30 = BR_TAKEN    - Branches actually taken
    //   0x34 = LOADS       - Load instructions
    //   0x38 = STORES      - Store instructions
    //
    // Write any value to 0x20 to clear all counters.

    logic [31:0] perf_cycles;
    logic [31:0] perf_instrs;
    logic [31:0] perf_stalls;
    logic [31:0] perf_branches;
    logic [31:0] perf_br_taken;
    logic [31:0] perf_loads;
    logic [31:0] perf_stores;

    // Forward declarations for counter inputs
    logic wb_valid;
    logic mem_branch, mem_branch_taken, mem_mem_read, mem_mem_write, mem_valid;

    always_ff @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            perf_cycles   <= 32'h0;
            perf_instrs   <= 32'h0;
            perf_stalls   <= 32'h0;
            perf_branches <= 32'h0;
            perf_br_taken <= 32'h0;
            perf_loads    <= 32'h0;
            perf_stores   <= 32'h0;
        end else if (cpu_rst || (wen && addr[19:12] == 8'h00 && addr[7:2] == 6'd8)) begin
            // Clear on CPU reset or write to 0x20
            perf_cycles   <= 32'h0;
            perf_instrs   <= 32'h0;
            perf_stalls   <= 32'h0;
            perf_branches <= 32'h0;
            perf_br_taken <= 32'h0;
            perf_loads    <= 32'h0;
            perf_stores   <= 32'h0;
        end else if (cpu_running) begin
            perf_cycles <= perf_cycles + 1;

            if (wb_valid) perf_instrs <= perf_instrs + 1;

            if (stall) perf_stalls <= perf_stalls + 1;

            if (mem_branch && mem_valid) perf_branches <= perf_branches + 1;

            if (mem_branch_taken) perf_br_taken <= perf_br_taken + 1;

            if (mem_mem_read && mem_valid) perf_loads <= perf_loads + 1;

            if (mem_mem_write && mem_valid && !store_host_conflict) perf_stores <= perf_stores + 1;
        end
    end

    // =========================================================================
    // IMEM - Instruction Memory (4KB, 32-bit)
    // =========================================================================

    // IMEM: 128KB (32768 × 32-bit) for Zephyr RTOS
    // Host address: 0x20000 - 0x3FFFF (128KB)
    // CPU address: 0x00000 - 0x1FFFF (direct PC mapped to same array)
    (* ramstyle = "M20K" *) logic [31:0] imem[0:32767];
    logic [31:0] imem_host_rdata;

    // Host write: address range 0x2_0000 - 0x3_FFFF (128KB)
    wire is_imem_host = (addr[19:17] == 3'b001);  // 0x20000-0x3FFFF
    wire [14:0] host_imem_idx = addr[16:2];
    always_ff @(posedge clk) begin
        if (wen && is_imem_host) imem[host_imem_idx] <= wdata;
    end

    // Host read
    always_ff @(posedge clk) begin
        if (ren && is_imem_host) imem_host_rdata <= imem[host_imem_idx];
    end

    // Note: IMEM initialization removed for FPGA synthesis (exceeds 5000 iteration limit)
    // Host will load program before running CPU

    // =========================================================================
    // DMEM - Data Memory (32KB) - Using modular dmem.sv
    // Host address: 0x40000 - 0x47FFF (32KB)
    // CPU address: 0x00000 - 0x07FFF (direct)
    // =========================================================================

    // CPU port signals
    logic [31:0] cpu_dmem_addr;
    logic [31:0] cpu_dmem_wdata;
    logic [31:0] cpu_dmem_rdata;
    logic        cpu_dmem_we;
    logic [ 3:0] cpu_dmem_be;  // Byte enables for byte/half stores
    logic        cpu_dmem_rdata_valid;

    // Address indexing (word-aligned, 32-bit entries) - 13 bits for 8K words
    wire  [12:0] cpu_dmem_idx = cpu_dmem_addr[14:2];
    wire  [12:0] host_dmem_idx = addr[14:2];

    // Write enables - DMEM at 0x8_0000 - 0x8_7FFF (32KB)
    wire         is_dmem_host = (addr[19:15] == 5'b10000);  // 0x80000-0x87FFF
    wire         host_dmem_wen = wen && is_dmem_host;
    wire         host_dmem_ren = ren && is_dmem_host;
    wire         cpu_dmem_wen = cpu_dmem_we && cpu_running && !host_dmem_wen;

    // DMEM only decodes the low address bits, so stores to other CPU-visible
    // regions must be kept out of it or they alias into DMEM[addr[14:2]].
    // PLIC stub: 0x0C000000 - 0x0FFFFFFF (see plic_stub.sv)
    wire         cpu_is_plic_addr = (cpu_dmem_addr[31:22] == 10'h030);

    // Host read data
    logic [31:0] dmem_host_rdata;

    // Instantiate DMEM module
    dmem #(
        .DEPTH(8192),
        .ADDR_WIDTH(13)
    ) u_dmem (
        .clk(clk),

        // CPU port
        .cpu_en         (cpu_running),
        .cpu_addr       (cpu_dmem_idx),
        .cpu_wdata      (cpu_dmem_wdata),
        .cpu_we         (cpu_dmem_we && !host_dmem_wen && !cpu_is_plic_addr),
        .cpu_be         (cpu_dmem_be),
        .cpu_rdata      (cpu_dmem_rdata),
        .cpu_rdata_valid(cpu_dmem_rdata_valid),

        // Host port
        .host_en   (is_dmem_host),
        .host_addr (host_dmem_idx),
        .host_wdata(wdata),
        .host_we   (host_dmem_wen),
        .host_rdata(dmem_host_rdata)
    );

    // Note: DMEM initialization removed for FPGA synthesis (exceeds 5000 iteration limit)
    // Block RAM initializes to 0 by default on Agilex

    // =========================================================================
    // Host Read Multiplexer
    // =========================================================================
    // New Memory Map:
    //   0x0_0000 - 0x0_00FF: Control registers
    //   0x1_0000 - 0x2_FFFF: IMEM (128KB)
    //   0x3_0000 - 0x3_7FFF: DMEM (32KB)
    //   0x5_0000: CPU logger

    always_comb begin
        rdata = 32'h0;
        casez (addr[19:12])
            8'h00: begin  // Control registers
                case (addr[7:2])
                    6'd0: rdata = {30'b0, ctrl_reset, ctrl_run};  // 0x00 CTRL
                    6'd2:
                    rdata = {
                        30'b0, cpu_halted, cpu_running
                    };  // 0x08 STATUS [0]=running, [1]=halted
                    6'd4: rdata = cpu_pc;  // 0x10 PC
                    6'd8: rdata = perf_cycles;  // 0x20 CYCLES
                    6'd9: rdata = perf_instrs;  // 0x24 INSTRS
                    6'd10: rdata = perf_stalls;  // 0x28 STALLS
                    6'd11: rdata = perf_branches;  // 0x2C BRANCHES
                    6'd12: rdata = perf_br_taken;  // 0x30 BR_TAKEN
                    6'd13: rdata = perf_loads;  // 0x34 LOADS
                    6'd14: rdata = perf_stores;  // 0x38 STORES
                    default: rdata = 32'h0;
                endcase
            end
            8'h2?, 8'h3?: rdata = imem_host_rdata;  // IMEM 0x2_0000 - 0x3_FFFF
            8'h8?:        rdata = dmem_host_rdata;  // DMEM 0x8_0000 - 0x8_7FFF
            8'h50:        rdata = cpu_logger_rdata;  // CPU logger 0x5_0000
            default:      rdata = 32'h0;
        endcase
    end

    // =========================================================================
    // Pipeline Hazard Control
    // =========================================================================

    logic stall;
    logic flush;

    // Forward declarations for hazard detection and performance counters
    // 6-stage pipeline: IF -> ID -> EX1 -> EX2 -> MEM -> WB
    //                              (fwd)   (ALU)
    logic ex1_mem_read, ex1_valid;
    logic ex2_mem_read, ex2_valid;
    logic [4:0] ex1_rd, ex2_rd, id_rs1, id_rs2;
    logic        id_valid;
    logic [31:0] mem_branch_target;
    logic [4:0] mem_rd, ex1_rs1, ex1_rs2;
    logic ex1_sc_w, ex2_sc_w, mem_sc_w;  // SC.W signals for hazard detection

    // Load/SC.W-use hazard: stall when a load or SC.W is followed by dependent instruction
    // SC.W result (like loads) is only available in WB stage, not earlier
    wire hazard_load_use_ex1 = (ex1_mem_read || ex1_sc_w) && ex1_valid && (ex1_rd != 5'd0) &&
                               ((ex1_rd == id_rs1) || (ex1_rd == id_rs2)) && id_valid;
    wire hazard_load_use_ex2 = (ex2_mem_read || ex2_sc_w) && ex2_valid && (ex2_rd != 5'd0) &&
                               ((ex2_rd == id_rs1) || (ex2_rd == id_rs2)) && id_valid;
    wire hazard_load_use_mem = (mem_mem_read || mem_sc_w) && mem_valid && (mem_rd != 5'd0) &&
                               ((mem_rd == id_rs1) || (mem_rd == id_rs2)) && id_valid;

    // Load data wait: stall 3 cycles for Block RAM read latency
    // DMEM has 2-stage pipeline: address registered, then data read
    // Need to stall while data propagates through the pipeline
    logic [1:0] mem_load_wait;
    wire hazard_load_data = mem_mem_read && mem_valid && (mem_load_wait != 2'd0);

    // Multiplier stall: stall 1 cycle for pipelined multiply
    logic mul_stall;

    // Divider stall: stall while multi-cycle divide is in progress
    logic div_stall;

    // WFI stall: stall until interrupt pending (defined after CSR declarations)
    logic wfi_stall;

    // Host/CPU DMEM write collision: DMEM has one write port and the host has
    // priority, so a CPU store in the same cycle as a host DMEM write would be
    // dropped. Hold the pipeline (like a load-data wait) and retry next cycle.
    logic store_host_conflict;

    // Hold the whole pipeline in place (IF..WB do not advance)
    wire mem_hold = hazard_load_data || store_host_conflict;

    // Trap drain: ECALL / MRET / timer interrupt are taken in ID and flush the
    // pipeline. Instructions already in EX1/EX2/MEM are OLDER than the trap and
    // must retire first (precise traps), so wait until they have drained.
    logic trap_pending;
    wire pipe_busy = ex1_valid || ex2_valid || mem_valid;
    wire trap_drain_stall = trap_pending && pipe_busy;

    assign stall = hazard_load_use_ex1 || hazard_load_use_ex2 || hazard_load_use_mem ||
                   mem_hold || mul_stall || div_stall || wfi_stall || trap_drain_stall;
    // Note: interrupt_flush is defined near PC logic and combined here
    wire flush_base = mem_branch_taken;
    // flush will be redefined below after interrupt_flush is computed

    // Track when we need to wait for load data
    // Set to 3 when a load enters MEM, count down to 0
    //
    // "Enters MEM" must use the same condition as the EX2->MEM pipeline
    // register: if the pipeline is held while the load sits in EX2 (e.g. a
    // store in MEM waiting for a host DMEM write, store_host_conflict), the
    // count must not start yet - otherwise it runs down during the hold and
    // the load reaches MEM with too little wait, capturing stale DMEM output
    // (the previous store's word).
    wire ex2_load_advances = ex2_mem_read && ex2_valid && !mem_hold && !mul_stall && !div_stall;

    always_ff @(posedge clk) begin
        if (cpu_rst || flush) begin
            mem_load_wait <= 2'd0;
        end else if (cpu_running) begin
            if (mem_load_wait == 2'd0) begin
                // Not waiting - check if a new load is entering MEM this cycle
                if (ex2_load_advances) mem_load_wait <= 2'd3;  // Stall for 3 cycles
            end else begin
                // Currently waiting - count down
                mem_load_wait <= mem_load_wait - 2'd1;
            end
        end
    end

    // =========================================================================
    // Stage 1: IF (Instruction Fetch)
    // =========================================================================

    logic [31:0] if_pc;
    logic [31:0] if_instr;

    // PC to save in mepc when taking an interrupt: the oldest instruction that
    // has not executed yet. Interrupts are only taken with EX1/EX2/MEM empty
    // (trap_drain_stall), so that is the instruction in ID - unless ID holds a
    // bubble, which is the normal case right after a taken branch flushed the
    // pipeline. Then id_pc is the flushed wrong-path instruction and the next
    // instruction is the one being fetched (the branch target).
    assign interrupt_pc = id_valid ? id_pc : if_pc;

    // ECALL trap detection - triggers when ECALL is in ID and older
    // instructions have drained (see trap_drain_stall)
    wire ecall_trap = id_valid && id_ecall && !pipe_busy;

    // MRET takes effect under the same drain condition
    wire mret_take = id_valid && is_mret && !pipe_busy;

    // Forward mepc from EX1, EX2 or MEM stage if it's being written
    wire mepc_fwd_from_ex1 = ex1_valid && ex1_csr_en && (ex1_csr_addr == CSR_MEPC);
    wire mepc_fwd_from_ex2 = ex2_valid && ex2_csr_en && (ex2_csr_addr == CSR_MEPC);
    wire mepc_fwd_from_mem = mem_valid && mem_csr_en && (mem_csr_addr == CSR_MEPC);
    // EX1 uses ex1_fwd_rs1 for CSR write data (same as what goes to ex2_csr_wdata)
    wire [31:0] ex1_mepc_val = ex1_csr_imm ? ex1_imm : ex1_fwd_rs1;
    wire [31:0] mepc_for_mret = mepc_fwd_from_ex1 ? ex1_mepc_val :
                                mepc_fwd_from_ex2 ? ex2_csr_wdata :
                                mepc_fwd_from_mem ? mem_csr_fwd_val : csr_mepc;

    // PC next selection: interrupt > ECALL > MRET > branch/jump > sequential
    wire [31:0] if_pc_next = interrupt_taken ? csr_mtvec :
                             ecall_trap ? csr_mtvec :
                             mret_take ? mepc_for_mret :
                             mem_branch_taken ? mem_branch_target :
                             (if_pc + 32'd4);

    // Flush pipeline when taking interrupt, ECALL, or executing MRET
    wire interrupt_flush = interrupt_taken || ecall_trap || mret_take;

    // Combined flush signal
    assign flush = flush_base || interrupt_flush;

    always_ff @(posedge clk) begin
        if (cpu_rst) if_pc <= 32'h0;
        else if (cpu_running && (!stall || flush)) if_pc <= if_pc_next;
    end

    assign if_instr = imem[if_pc[16:2]];
    assign cpu_pc   = if_pc;

    // =========================================================================
    // IF/ID Pipeline Register
    // =========================================================================

    logic [31:0] id_pc;
    logic [31:0] id_instr;

    always_ff @(posedge clk) begin
        if (cpu_rst || flush) begin
            id_valid <= 1'b0;
            id_instr <= 32'h00000013;
        end else if (cpu_running && !stall) begin
            id_pc    <= if_pc;
            id_instr <= if_instr;
            id_valid <= 1'b1;
        end
    end

    // =========================================================================
    // Stage 2: ID (Instruction Decode)
    // =========================================================================

    logic [ 4:0] id_rd;
    logic [31:0] id_imm;
    logic [ 4:0] id_alu_op;
    logic id_reg_write, id_alu_src, id_mem_read, id_mem_write, id_branch;
    logic [2:0] id_branch_op;
    logic id_jump, id_jump_reg;
    logic id_lui, id_auipc;
    logic        id_ebreak;
    logic [ 2:0] id_mem_op;

    // CSR signals from decoder
    logic        id_csr_en;
    logic [ 1:0] id_csr_op;
    logic        id_csr_imm;
    logic [11:0] id_csr_addr;

    decoder decoder_inst (
        .instr    (id_instr),
        .rs1      (id_rs1),
        .rs2      (id_rs2),
        .rd       (id_rd),
        .imm      (id_imm),
        .alu_op   (id_alu_op),
        .reg_write(id_reg_write),
        .alu_src  (id_alu_src),
        .mem_read (id_mem_read),
        .mem_write(id_mem_write),
        .mem_op   (id_mem_op),
        .branch   (id_branch),
        .branch_op(id_branch_op),
        .jump     (id_jump),
        .jump_reg (id_jump_reg),
        .lui      (id_lui),
        .auipc    (id_auipc),
        .ebreak   (id_ebreak),
        .ecall    (id_ecall),
        .wfi      (id_wfi),
        .fence    (id_fence),
        .fence_i  (id_fence_i),
        .lr_w     (id_lr_w),
        .sc_w     (id_sc_w),
        .csr_en   (id_csr_en),
        .csr_op   (id_csr_op),
        .csr_imm  (id_csr_imm),
        .csr_addr (id_csr_addr)
    );

    // System instruction signals from decoder
    logic id_ecall;
    logic id_wfi;
    logic id_fence;
    logic id_fence_i;
    logic id_lr_w;
    logic id_sc_w;

    logic [31:0] id_rs1_data, id_rs2_data;

    regfile regfile_inst (
        .clk     (clk),
        .we      (wb_reg_write && cpu_running),
        .rs1_addr(id_rs1),
        .rs2_addr(id_rs2),
        .rd_addr (wb_rd),
        .rd_data (wb_rd_data),
        .rs1_data(id_rs1_data),
        .rs2_data(id_rs2_data)
    );

    // =========================================================================
    // CSR Registers and Timer
    // =========================================================================

    // CSR addresses
    localparam CSR_MSTATUS = 12'h300;
    localparam CSR_MIE = 12'h304;
    localparam CSR_MTVEC = 12'h305;
    localparam CSR_MSCRATCH = 12'h340;
    localparam CSR_MEPC = 12'h341;
    localparam CSR_MCAUSE = 12'h342;
    localparam CSR_MTVAL = 12'h343;
    localparam CSR_MIP = 12'h344;
    localparam CSR_MCYCLE = 12'hB00;
    localparam CSR_MCYCLEH = 12'hB80;
    localparam CSR_MINSTRET = 12'hB02;
    localparam CSR_MINSTRETH = 12'hB82;

    // CSR registers
    logic [31:0] csr_mstatus;  // Machine status
    logic [31:0] csr_mie;  // Machine interrupt enable
    logic [31:0] csr_mtvec;  // Machine trap vector
    logic [31:0] csr_mscratch;  // Machine scratch register
    logic [31:0] csr_mepc;  // Machine exception PC
    logic [31:0] csr_mcause;  // Machine cause
    logic [31:0] csr_mtval;  // Machine trap value
    logic [31:0] csr_mip;  // Machine interrupt pending

    // Performance counters (64-bit)
    logic [63:0] csr_mcycle;  // Cycle counter
    logic [63:0] csr_minstret;  // Instructions retired counter

    // Timer registers (64-bit)
    logic [63:0] mtime;  // Timer counter
    logic [63:0] mtimecmp;  // Timer compare

    // Timer interrupt
    wire         timer_interrupt = (mtime >= mtimecmp) && csr_mie[7] && csr_mstatus[3];

    // WFI (Wait For Interrupt) implementation
    // WFI stalls until (mip & mie) != 0, regardless of mstatus.MIE
    // When an interrupt is taken during WFI, MRET returns to WFI which should
    // then execute as a NOP (not re-stall)
    logic        wfi_waiting;  // We're in WFI wait state
    logic        wfi_skip_next;  // Skip next WFI (after interrupt serviced)
    wire         wfi_wake = ((csr_mip & csr_mie) != 32'b0);
    // Detect trap being taken (timer interrupt when globally enabled, or ECALL)
    wire         wfi_trap_taken = timer_interrupt || (id_valid && id_ecall);

    always_ff @(posedge clk) begin
        if (cpu_rst) begin
            wfi_waiting   <= 1'b0;
            wfi_skip_next <= 1'b0;
        end else if (wfi_trap_taken && wfi_waiting) begin
            // Interrupt/trap taken while in WFI - set flag to skip WFI after MRET
            wfi_waiting   <= 1'b0;
            wfi_skip_next <= 1'b1;
        end else if (flush) begin
            wfi_waiting <= 1'b0;
            // Don't clear wfi_skip_next on flush - need it to persist through handler
        end else if (id_valid && id_wfi) begin
            if (wfi_skip_next) begin
                // Skip this WFI - it's a re-execution after interrupt
                wfi_skip_next <= 1'b0;
                // wfi_stall will be 0, so WFI executes as NOP
            end else if (!wfi_wake && !wfi_waiting) begin
                // Enter WFI wait state only if no interrupt pending and not already waiting
                wfi_waiting <= 1'b1;
            end
        end else if (wfi_waiting && wfi_wake) begin
            // Wake up: interrupt pending (will be taken on next cycle)
            wfi_waiting <= 1'b0;
        end
    end

    // Stall while waiting for interrupt
    // Don't stall if:
    // - wfi_skip_next is set (re-executing after interrupt)
    // - wfi_wake is true (interrupt already pending, will be taken)
    assign wfi_stall = wfi_waiting;

    // Interrupt taken flag - set when we take an interrupt
    logic interrupt_taken;
    logic [31:0] interrupt_pc;  // PC to save when taking interrupt

    // MRET instruction detection
    wire is_mret = (id_instr == 32'h30200073);  // MRET opcode (in ID stage)

    // A trap wants to be taken: stop issuing until the pipeline is empty
    assign trap_pending = (id_valid && (id_ecall || is_mret)) ||
                          (timer_interrupt && !interrupt_taken);

    // =========================================================================
    // ID/EX1 Pipeline Register
    // =========================================================================

    logic [31:0] ex1_pc;
    logic [31:0] ex1_rs1_data, ex1_rs2_data;
    logic [31:0] ex1_imm;
    logic [ 4:0] ex1_alu_op;
    logic ex1_reg_write, ex1_alu_src, ex1_mem_write, ex1_branch;
    logic [2:0] ex1_branch_op;
    logic ex1_jump, ex1_jump_reg;
    logic ex1_lui, ex1_auipc;
    logic        ex1_ebreak;
    logic [ 2:0] ex1_mem_op;
    logic        ex1_csr_en;
    logic [ 1:0] ex1_csr_op;
    logic        ex1_csr_imm;
    logic [11:0] ex1_csr_addr;
    logic        ex1_mret;  // MRET instruction
    logic        ex1_lr_w;  // LR.W instruction
    // ex1_sc_w is forward-declared above for hazard detection

    always_ff @(posedge clk) begin
        if (cpu_rst || flush) begin
            ex1_valid     <= 1'b0;
            ex1_reg_write <= 1'b0;
            ex1_mem_read  <= 1'b0;
            ex1_mem_write <= 1'b0;
            ex1_branch    <= 1'b0;
            ex1_jump      <= 1'b0;
            ex1_lui       <= 1'b0;
            ex1_auipc     <= 1'b0;
            ex1_ebreak    <= 1'b0;
            ex1_csr_en    <= 1'b0;
            ex1_mret      <= 1'b0;
            ex1_lr_w      <= 1'b0;
            ex1_sc_w      <= 1'b0;
        end else if (mul_stall || div_stall || mem_hold) begin
            // During multiply/divide/load-data stall: hold current values (don't advance or invalidate)
            // This preserves the instruction waiting in EX1
        end else if (stall) begin
            // During other stalls (load-use hazards): insert bubble
            ex1_valid     <= 1'b0;
            ex1_reg_write <= 1'b0;
            ex1_mem_read  <= 1'b0;
            ex1_mem_write <= 1'b0;
            ex1_branch    <= 1'b0;
            ex1_jump      <= 1'b0;
            ex1_lui       <= 1'b0;
            ex1_auipc     <= 1'b0;
            ex1_ebreak    <= 1'b0;
            ex1_csr_en    <= 1'b0;
            ex1_mret      <= 1'b0;
            ex1_lr_w      <= 1'b0;
            ex1_sc_w      <= 1'b0;
        end else if (cpu_running) begin
            ex1_pc        <= id_pc;
            ex1_rs1_data  <= id_rs1_data;
            ex1_rs2_data  <= id_rs2_data;
            ex1_imm       <= id_imm;
            ex1_alu_op    <= id_alu_op;
            ex1_rs1       <= id_rs1;
            ex1_rs2       <= id_rs2;
            ex1_rd        <= id_rd;
            ex1_reg_write <= id_reg_write && id_valid;
            ex1_alu_src   <= id_alu_src;
            ex1_mem_read  <= id_mem_read && id_valid;
            ex1_mem_write <= id_mem_write && id_valid;
            ex1_mem_op    <= id_mem_op;
            ex1_branch    <= id_branch && id_valid;
            ex1_branch_op <= id_branch_op;
            ex1_jump      <= id_jump && id_valid;
            ex1_jump_reg  <= id_jump_reg;
            ex1_lui       <= id_lui && id_valid;
            ex1_auipc     <= id_auipc && id_valid;
            ex1_ebreak    <= id_ebreak && id_valid;
            ex1_csr_en    <= id_csr_en && id_valid;
            ex1_csr_op    <= id_csr_op;
            ex1_csr_imm   <= id_csr_imm;
            ex1_csr_addr  <= id_csr_addr;
            ex1_mret      <= is_mret && id_valid;
            ex1_lr_w      <= id_lr_w && id_valid;
            ex1_sc_w      <= id_sc_w && id_valid;
            ex1_valid     <= id_valid;
        end
    end

    // =========================================================================
    // Stage 3: EX1 (Forwarding Mux Selection)
    // =========================================================================
    //
    // This stage selects forwarded operands and registers them.
    // Breaking the forwarding mux from the ALU reduces the critical path.

    logic [31:0] ex2_result;  // Forward declaration
    logic [31:0] mem_alu_result;
    logic mem_reg_write;
    logic ex2_reg_write;
    logic wb_reg_write;
    logic wb_mem_read;
    logic [4:0] wb_rd;
    logic [31:0] wb_rd_data;

    // Forwarding from EX2 stage (just computed ALU result)
    // Exclude loads and SC.W - their result isn't ready until WB
    wire fwd_ex2_rs1 = ex2_reg_write && !ex2_mem_read && !ex2_sc_w && (ex2_rd != 5'd0) && (ex2_rd == ex1_rs1);
    wire fwd_ex2_rs2 = ex2_reg_write && !ex2_mem_read && !ex2_sc_w && (ex2_rd != 5'd0) && (ex2_rd == ex1_rs2);

    // Forwarding from MEM stage
    // Exclude loads and SC.W - their result isn't ready until WB
    wire fwd_mem_rs1 = mem_reg_write && !mem_mem_read && !mem_sc_w && (mem_rd != 5'd0) && (mem_rd == ex1_rs1) && !fwd_ex2_rs1;
    wire fwd_mem_rs2 = mem_reg_write && !mem_mem_read && !mem_sc_w && (mem_rd != 5'd0) && (mem_rd == ex1_rs2) && !fwd_ex2_rs2;

    // Forwarding from WB stage (now includes loads - data is in wb_rd_data)
    wire fwd_wb_rs1  = wb_reg_write && (wb_rd != 5'd0) && (wb_rd == ex1_rs1) && !fwd_ex2_rs1 && !fwd_mem_rs1;
    wire fwd_wb_rs2  = wb_reg_write && (wb_rd != 5'd0) && (wb_rd == ex1_rs2) && !fwd_ex2_rs2 && !fwd_mem_rs2;

    wire [31:0] ex1_fwd_rs1 = fwd_ex2_rs1 ? ex2_result :
                              fwd_mem_rs1 ? mem_alu_result :
                              fwd_wb_rs1  ? wb_rd_data :
                              ex1_rs1_data;

    wire [31:0] ex1_fwd_rs2 = fwd_ex2_rs2 ? ex2_result :
                              fwd_mem_rs2 ? mem_alu_result :
                              fwd_wb_rs2  ? wb_rd_data :
                              ex1_rs2_data;

    // =========================================================================
    // EX1/EX2 Pipeline Register (registered ALU inputs)
    // =========================================================================

    logic [31:0] ex2_pc;
    logic [31:0] ex2_alu_a, ex2_alu_b;  // Registered ALU inputs
    logic [31:0] ex2_rs2_fwd;  // Forwarded rs2 for stores
    logic [31:0] ex2_imm;
    logic [ 4:0] ex2_alu_op;
    logic        ex2_alu_src;
    logic ex2_mem_write, ex2_branch;
    logic [2:0] ex2_branch_op;
    logic ex2_jump, ex2_jump_reg;
    logic ex2_lui, ex2_auipc;
    logic        ex2_ebreak;
    logic [ 2:0] ex2_mem_op;
    logic        ex2_csr_en;
    logic [ 1:0] ex2_csr_op;
    logic        ex2_csr_imm;
    logic [11:0] ex2_csr_addr;
    logic [31:0] ex2_csr_wdata;  // Data to write to CSR
    logic        ex2_mret;  // MRET instruction
    logic        ex2_lr_w;  // LR.W instruction
    // ex2_sc_w is forward-declared above for hazard detection

    always_ff @(posedge clk) begin
        if (cpu_rst || flush) begin
            ex2_valid     <= 1'b0;
            ex2_reg_write <= 1'b0;
            ex2_mem_read  <= 1'b0;
            ex2_mem_write <= 1'b0;
            ex2_branch    <= 1'b0;
            ex2_jump      <= 1'b0;
            ex2_lui       <= 1'b0;
            ex2_auipc     <= 1'b0;
            ex2_ebreak    <= 1'b0;
            ex2_csr_en    <= 1'b0;
            ex2_mret      <= 1'b0;
            ex2_lr_w      <= 1'b0;
            ex2_sc_w      <= 1'b0;
        end else if (cpu_running && !mem_hold && !mul_stall && !div_stall) begin
            ex2_pc        <= ex1_pc;
            ex2_alu_a     <= ex1_fwd_rs1;
            ex2_alu_b     <= ex1_alu_src ? ex1_imm : ex1_fwd_rs2;
            ex2_rs2_fwd   <= ex1_fwd_rs2;
            ex2_imm       <= ex1_imm;
            ex2_alu_op    <= ex1_alu_op;
            ex2_rd        <= ex1_rd;
            ex2_reg_write <= ex1_reg_write;
            ex2_mem_read  <= ex1_mem_read;
            ex2_mem_write <= ex1_mem_write;
            ex2_mem_op    <= ex1_mem_op;
            ex2_branch    <= ex1_branch && ex1_valid;
            ex2_branch_op <= ex1_branch_op;
            ex2_jump      <= ex1_jump && ex1_valid;
            ex2_jump_reg  <= ex1_jump_reg;
            ex2_lui       <= ex1_lui;
            ex2_auipc     <= ex1_auipc;
            ex2_ebreak    <= ex1_ebreak;
            ex2_csr_en    <= ex1_csr_en;
            ex2_csr_op    <= ex1_csr_op;
            ex2_csr_imm   <= ex1_csr_imm;
            ex2_csr_addr  <= ex1_csr_addr;
            ex2_mret      <= ex1_mret;
            ex2_lr_w      <= ex1_lr_w;
            ex2_sc_w      <= ex1_sc_w;
            // CSR write data: use immediate or rs1 (with forwarding)
            ex2_csr_wdata <= ex1_csr_imm ? ex1_imm : ex1_fwd_rs1;
            ex2_valid     <= ex1_valid;
        end
    end

    // =========================================================================
    // Stage 4: EX2 (ALU Execution)
    // =========================================================================

    logic [31:0] ex2_alu_result;
    logic        ex2_alu_zero;
    logic        ex2_alu_lt;
    logic        ex2_alu_ltu;

    // Multiplier signals
    logic        alu_is_mul_op;
    wire  [31:0] mul_result;
    logic        mul_busy;
    logic        mul_done;
    logic        mul_start;
    logic        mul_running;  // Track if we're in the middle of a multiply

    // Detect multiply operation type for multiplier
    // MUL=10000, MULH=10001, MULHSU=10010, MULHU=10011
    wire  [ 1:0] mul_op_type = ex2_alu_op[1:0];  // 00=MUL, 01=MULH, 10=MULHSU, 11=MULHU

    // Pipelined multiplier instance (2 cycles)
    multiplier multiplier_inst (
        .clk   (clk),
        .rst_n (rst_n),
        .start (mul_start),
        .mul_op(mul_op_type),
        .busy  (mul_busy),
        .done  (mul_done),
        .a     (ex2_alu_a),
        .b     (ex2_alu_b),
        .result(mul_result)
    );

    // Multiplier control logic
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mul_running <= 1'b0;
        end else if (cpu_rst || flush) begin
            mul_running <= 1'b0;
        end else if (mul_done) begin
            mul_running <= 1'b0;
        end else if (alu_is_mul_op && ex2_valid && !mul_running && !mul_busy) begin
            mul_running <= 1'b1;
        end
    end

    // Start pulse: when mul op valid, not already running, multiplier not busy
    assign mul_start = alu_is_mul_op && ex2_valid && !mul_running && !mul_busy && cpu_running;

    // Stall while multiplier is running (busy or just started)
    // Don't stall on the cycle when done - result is ready
    assign mul_stall = (mul_busy || mul_start) && !mul_done;

    // Divider signals
    logic        alu_is_div_op;
    wire  [31:0] div_quotient;
    wire  [31:0] div_remainder;
    logic        div_busy;
    logic        div_done;
    logic        div_start;
    logic        div_running;  // Track if we're in the middle of a divide

    // Detect signed divide operations
    // DIV=10100, REM=10110 are signed; DIVU=10101, REMU=10111 are unsigned
    wire         div_is_signed = !ex2_alu_op[0];  // LSB=0 means signed

    // Multi-cycle divider instance
    divider divider_inst (
        .clk      (clk),
        .rst_n    (rst_n),
        .start    (div_start),
        .is_signed(div_is_signed),
        .busy     (div_busy),
        .done     (div_done),
        .dividend (ex2_alu_a),
        .divisor  (ex2_alu_b),
        .quotient (div_quotient),
        .remainder(div_remainder)
    );

    // ALU instance - multiply and divide results come from external units
    alu alu_inst (
        .a            (ex2_alu_a),
        .b            (ex2_alu_b),
        .op           (ex2_alu_op),
        .result       (ex2_alu_result),
        .zero         (ex2_alu_zero),
        .lt           (ex2_alu_lt),
        .ltu          (ex2_alu_ltu),
        .is_mul_op    (alu_is_mul_op),
        .mul_result   (mul_result),
        .is_div_op    (alu_is_div_op),
        .div_quotient (div_quotient),
        .div_remainder(div_remainder)
    );

    // Divider control logic
    // Start divider when a div op enters EX2 and we're not already running
    // Track div_running to avoid restarting on every cycle
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            div_running <= 1'b0;
        end else if (cpu_rst || flush) begin
            div_running <= 1'b0;
        end else if (div_done) begin
            div_running <= 1'b0;
        end else if (alu_is_div_op && ex2_valid && !div_running && !div_busy) begin
            div_running <= 1'b1;
        end
    end

    // Start pulse: when div op valid, not already running, divider not busy
    assign div_start = alu_is_div_op && ex2_valid && !div_running && !div_busy && cpu_running;

    // Stall while divider is running (busy or just started)
    // Don't stall on the cycle when done - result is ready
    assign div_stall = (div_busy || div_start) && !div_done;

    // LUI/AUIPC result: imm for LUI, PC+imm for AUIPC
    wire [31:0] ex2_lui_auipc_result = ex2_auipc ? (ex2_pc + ex2_imm) : ex2_imm;

    // =========================================================================
    // CSR Read Logic (in EX2 stage)
    // =========================================================================

    logic [31:0] ex2_csr_rdata;  // Data read from CSR

    // CSR forwarding: if MEM stage is writing to the same CSR we're reading, use the new value
    wire csr_fwd_from_mem = mem_valid && mem_csr_en && (mem_csr_addr == ex2_csr_addr);

    // Calculate what MEM stage will write (same logic as in the CSR write block)
    logic [31:0] mem_csr_fwd_val;
    always_comb begin
        case (mem_csr_op)
            2'b00:   mem_csr_fwd_val = mem_csr_wdata;  // CSRRW
            2'b01:   mem_csr_fwd_val = mem_csr_rdata | mem_csr_wdata;  // CSRRS
            2'b10:   mem_csr_fwd_val = mem_csr_rdata & ~mem_csr_wdata;  // CSRRC
            default: mem_csr_fwd_val = mem_csr_wdata;
        endcase
    end

    always_comb begin
        if (csr_fwd_from_mem) begin
            // Forward from MEM stage
            ex2_csr_rdata = mem_csr_fwd_val;
        end else begin
            // Read from CSR register
            case (ex2_csr_addr)
                CSR_MSTATUS:   ex2_csr_rdata = csr_mstatus;
                CSR_MIE:       ex2_csr_rdata = csr_mie;
                CSR_MTVEC:     ex2_csr_rdata = csr_mtvec;
                CSR_MSCRATCH:  ex2_csr_rdata = csr_mscratch;
                CSR_MEPC:      ex2_csr_rdata = csr_mepc;
                CSR_MCAUSE:    ex2_csr_rdata = csr_mcause;
                CSR_MTVAL:     ex2_csr_rdata = csr_mtval;
                CSR_MIP:       ex2_csr_rdata = csr_mip;
                CSR_MCYCLE:    ex2_csr_rdata = csr_mcycle[31:0];
                CSR_MCYCLEH:   ex2_csr_rdata = csr_mcycle[63:32];
                CSR_MINSTRET:  ex2_csr_rdata = csr_minstret[31:0];
                CSR_MINSTRETH: ex2_csr_rdata = csr_minstret[63:32];
                default:       ex2_csr_rdata = 32'b0;
            endcase
        end
    end

    // Select between ALU result, LUI/AUIPC result, or CSR read
    assign ex2_result = ex2_csr_en ? ex2_csr_rdata :
                        (ex2_lui || ex2_auipc) ? ex2_lui_auipc_result : ex2_alu_result;

    // =========================================================================
    // EX2/MEM Pipeline Register
    // =========================================================================

    logic [31:0] mem_store_data;
    logic        mem_alu_zero;
    logic        mem_alu_lt;
    logic        mem_alu_ltu;
    logic [31:0] mem_pc;
    logic [31:0] mem_imm;
    logic [ 2:0] mem_branch_op;
    logic mem_jump, mem_jump_reg;
    logic        mem_ebreak;
    logic [ 2:0] mem_mem_op;
    logic        mem_csr_en;
    logic [ 1:0] mem_csr_op;
    logic [11:0] mem_csr_addr;
    logic [31:0] mem_csr_wdata;
    logic [31:0] mem_csr_rdata;
    logic        mem_mret;
    logic        mem_lr_w;
    // mem_sc_w is forward-declared above for hazard detection

    always_ff @(posedge clk) begin
        if (cpu_rst || flush) begin
            mem_valid     <= 1'b0;
            mem_reg_write <= 1'b0;
            mem_mem_read  <= 1'b0;
            mem_mem_write <= 1'b0;
            mem_branch    <= 1'b0;
            mem_jump      <= 1'b0;
            mem_ebreak    <= 1'b0;
            mem_csr_en    <= 1'b0;
            mem_mret      <= 1'b0;
            mem_lr_w      <= 1'b0;
            mem_sc_w      <= 1'b0;
        end else if (cpu_running && !mem_hold && !mul_stall && !div_stall) begin
            // Normal advance from EX2 to MEM
            mem_alu_result <= ex2_result;
            mem_store_data <= ex2_rs2_fwd;
            mem_rd         <= ex2_rd;
            mem_reg_write  <= ex2_reg_write;
            mem_mem_read   <= ex2_mem_read;
            mem_mem_write  <= ex2_mem_write;
            mem_mem_op     <= ex2_mem_op;
            mem_branch     <= ex2_branch && ex2_valid;
            mem_branch_op  <= ex2_branch_op;
            mem_jump       <= ex2_jump && ex2_valid;
            mem_jump_reg   <= ex2_jump_reg;
            mem_alu_zero   <= ex2_alu_zero;
            mem_alu_lt     <= ex2_alu_lt;
            mem_alu_ltu    <= ex2_alu_ltu;
            mem_pc         <= ex2_pc;
            mem_imm        <= ex2_imm;
            mem_ebreak     <= ex2_ebreak;
            mem_csr_en     <= ex2_csr_en;
            mem_csr_op     <= ex2_csr_op;
            mem_csr_addr   <= ex2_csr_addr;
            mem_csr_wdata  <= ex2_csr_wdata;
            mem_csr_rdata  <= ex2_csr_rdata;
            mem_mret       <= ex2_mret;
            mem_lr_w       <= ex2_lr_w;
            mem_sc_w       <= ex2_sc_w;
            mem_valid      <= ex2_valid;
        end
        // When hazard_load_data, mul_stall, or div_stall: MEM stage holds
    end

    // =========================================================================
    // Stage 5: MEM (Memory Access)
    // =========================================================================

    // Branch condition based on branch_op (funct3)
    // 000 = BEQ  (branch if equal)
    // 001 = BNE  (branch if not equal)
    // 100 = BLT  (branch if less than, signed)
    // 101 = BGE  (branch if greater or equal, signed)
    // 110 = BLTU (branch if less than, unsigned)
    // 111 = BGEU (branch if greater or equal, unsigned)
    logic branch_condition;
    always_comb begin
        case (mem_branch_op)
            3'b000:  branch_condition = mem_alu_zero;  // BEQ:  rs1 == rs2
            3'b001:  branch_condition = !mem_alu_zero;  // BNE:  rs1 != rs2
            3'b100:  branch_condition = mem_alu_lt;  // BLT:  rs1 < rs2 (signed)
            3'b101:  branch_condition = !mem_alu_lt;  // BGE:  rs1 >= rs2 (signed)
            3'b110:  branch_condition = mem_alu_ltu;  // BLTU: rs1 < rs2 (unsigned)
            3'b111:  branch_condition = !mem_alu_ltu;  // BGEU: rs1 >= rs2 (unsigned)
            default: branch_condition = 1'b0;
        endcase
    end

    // Jump target: JAL uses PC+imm, JALR uses rs1+imm (from ALU result)
    wire [31:0] mem_jump_target = mem_jump_reg ? mem_alu_result : (mem_pc + mem_imm);

    // Branch or jump taken
    assign mem_branch_taken  = ((mem_branch && branch_condition) || mem_jump) && mem_valid;
    assign mem_branch_target = mem_jump ? mem_jump_target : (mem_pc + mem_imm);

    // PC+4 for JAL/JALR to write to rd
    wire  [31:0] mem_pc_plus4 = mem_pc + 32'd4;

    // Address low bits for byte/half selection
    wire  [ 1:0] mem_addr_lo = mem_alu_result[1:0];

    // -------------------------------------------------------------------------
    // Store data and byte enables based on mem_op
    // mem_op: 000=SB, 001=SH, 010=SW
    // -------------------------------------------------------------------------
    logic [31:0] store_data_shifted;
    logic [ 3:0] store_byte_enable;

    always_comb begin
        store_data_shifted = mem_store_data;
        store_byte_enable  = 4'b1111;  // Default: all bytes (SW)

        case (mem_mem_op[1:0])
            2'b00: begin  // SB - store byte
                case (mem_addr_lo)
                    2'b00: begin
                        store_data_shifted = {24'b0, mem_store_data[7:0]};
                        store_byte_enable  = 4'b0001;
                    end
                    2'b01: begin
                        store_data_shifted = {16'b0, mem_store_data[7:0], 8'b0};
                        store_byte_enable  = 4'b0010;
                    end
                    2'b10: begin
                        store_data_shifted = {8'b0, mem_store_data[7:0], 16'b0};
                        store_byte_enable  = 4'b0100;
                    end
                    2'b11: begin
                        store_data_shifted = {mem_store_data[7:0], 24'b0};
                        store_byte_enable  = 4'b1000;
                    end
                endcase
            end
            2'b01: begin  // SH - store halfword
                case (mem_addr_lo[1])
                    1'b0: begin
                        store_data_shifted = {16'b0, mem_store_data[15:0]};
                        store_byte_enable  = 4'b0011;
                    end
                    1'b1: begin
                        store_data_shifted = {mem_store_data[15:0], 16'b0};
                        store_byte_enable  = 4'b1100;
                    end
                endcase
            end
            default: begin  // SW - store word
                store_data_shifted = mem_store_data;
                store_byte_enable  = 4'b1111;
            end
        endcase
    end

    assign cpu_dmem_addr  = mem_alu_result;
    assign cpu_dmem_wdata = store_data_shifted;
    assign cpu_dmem_be    = store_byte_enable;

    // -------------------------------------------------------------------------
    // LR/SC Reservation Logic (A extension)
    // -------------------------------------------------------------------------
    // For single-hart, we just need to track if we have a valid reservation
    // and at what address. SC succeeds if reservation is valid and address matches.

    logic        reservation_valid;
    logic [31:0] reservation_addr;
    logic        sc_success;  // SC.W succeeds (0) or fails (1)

    // SC succeeds if we have a valid reservation at the same address
    assign sc_success = reservation_valid && (reservation_addr == mem_alu_result);

    // Only write to memory on SC.W if the reservation is valid
    assign cpu_dmem_we = (mem_mem_write && mem_valid && !mem_sc_w) ||  // Normal store
        (mem_sc_w && mem_valid && sc_success);  // SC.W with valid reservation

    // Store blocked by a simultaneous host DMEM write -> hold and retry
    assign store_host_conflict = cpu_running && cpu_dmem_we && host_dmem_wen && !cpu_is_plic_addr;

    always_ff @(posedge clk) begin
        if (cpu_rst) begin
            reservation_valid <= 1'b0;
            reservation_addr  <= 32'b0;
        end else if (cpu_running && !store_host_conflict) begin  // SC.W retried while held
            if (mem_lr_w && mem_valid) begin
                // LR.W: Set reservation
                reservation_valid <= 1'b1;
                reservation_addr  <= mem_alu_result;
            end else if (mem_sc_w && mem_valid) begin
                // SC.W: Clear reservation (whether success or fail)
                reservation_valid <= 1'b0;
            end else if (mem_mem_write && mem_valid) begin
                // Any other store to reserved address invalidates reservation
                if (reservation_valid && (reservation_addr == mem_alu_result)) begin
                    reservation_valid <= 1'b0;
                end
            end
            // Note: On a multi-hart system, we'd also invalidate on snoop/coherence events
        end
    end

    // -------------------------------------------------------------------------
    // Load data selection and sign extension
    // Load data selection moved to WB stage for better timing
    // Pass raw DMEM data through MEM/WB register

    // Timer memory-mapped addresses (relative to DMEM base)
    // 0x1000: MTIME[31:0]   (read-only)
    // 0x1004: MTIME[63:32]  (read-only)
    // 0x1008: MTIMECMP[31:0]
    // 0x100C: MTIMECMP[63:32]
    // Only low address bits are decoded (DMEM-relative), so exclude the PLIC
    // window or e.g. a store to 0x0C201008 would hit MTIMECMP.
    wire is_timer_addr = (cpu_dmem_addr[15:4] == 12'h100) && !cpu_is_plic_addr;  // 0x1000-0x100F

    // Timer read mux
    logic [31:0] timer_rdata;
    always_comb begin
        case (cpu_dmem_addr[3:2])
            2'b00:   timer_rdata = mtime[31:0];  // 0x1000: MTIME_LO
            2'b01:   timer_rdata = mtime[63:32];  // 0x1004: MTIME_HI
            2'b10:   timer_rdata = mtimecmp[31:0];  // 0x1008: MTIMECMP_LO
            2'b11:   timer_rdata = mtimecmp[63:32];  // 0x100C: MTIMECMP_HI
            default: timer_rdata = 32'b0;
        endcase
    end

    // -------------------------------------------------------------------------
    // PLIC Stub - minimal PLIC at 0x0C000000 for Zephyr RTOS compatibility
    // -------------------------------------------------------------------------
    logic [31:0] plic_rdata;
    logic        plic_hit;

    plic_stub #(
        .BASE_ADDR(32'h0C000000)
    ) u_plic (
        .clk  (clk),
        .rst_n(rst_n),
        .addr (cpu_dmem_addr),
        .wdata(cpu_dmem_wdata),
        .we   (cpu_dmem_we && cpu_running),
        .re   (mem_mem_read && mem_valid),
        .rdata(plic_rdata),
        .hit  (plic_hit)
    );

    // Select between DMEM, timer, and PLIC reads
    wire [31:0] mem_load_data_raw = plic_hit    ? plic_rdata  :
                                    is_timer_addr ? timer_rdata :
                                    cpu_dmem_rdata;

    // =========================================================================
    // MEM/WB Pipeline Register
    // =========================================================================

    logic [31:0] wb_alu_result;
    logic [31:0] wb_load_data_raw;
    logic [2:0] wb_mem_op;
    logic [1:0] wb_addr_lo;
    logic wb_jump;
    logic [31:0] wb_pc_plus4;
    logic wb_sc_w;  // SC.W instruction
    logic wb_sc_fail;  // SC.W failed (1) or succeeded (0)

    always_ff @(posedge clk) begin
        if (cpu_rst) begin
            wb_valid     <= 1'b0;
            wb_reg_write <= 1'b0;
            wb_mem_read  <= 1'b0;
            wb_jump      <= 1'b0;
            wb_ebreak    <= 1'b0;
            wb_sc_w      <= 1'b0;
        end else if (cpu_running && !mem_hold) begin
            wb_alu_result    <= mem_alu_result;
            wb_load_data_raw <= mem_load_data_raw;
            wb_mem_op        <= mem_mem_op;
            wb_addr_lo       <= mem_addr_lo;
            wb_pc_plus4      <= mem_pc_plus4;
            wb_rd            <= mem_rd;
            wb_reg_write     <= mem_reg_write;
            wb_mem_read      <= mem_mem_read;
            wb_jump          <= mem_jump;
            wb_ebreak        <= mem_ebreak;
            wb_sc_w          <= mem_sc_w;
            wb_sc_fail       <= mem_sc_w && !sc_success;  // 1 if SC failed, 0 if succeeded
            wb_valid         <= mem_valid;
        end
    end

    // =========================================================================
    // CSR Write and Timer Logic
    // =========================================================================

    // Note: csr_new_val calculation moved up to mem_csr_fwd_val for forwarding
    // Use mem_csr_fwd_val for CSR writes

    // Timer and CSR update
    always_ff @(posedge clk) begin
        if (cpu_rst) begin
            // Reset CSRs
            csr_mstatus <= 32'b0;
            csr_mie <= 32'b0;
            csr_mtvec <= 32'b0;
            csr_mscratch <= 32'b0;
            csr_mepc <= 32'b0;
            csr_mcause <= 32'b0;
            csr_mtval <= 32'b0;
            csr_mip <= 32'b0;
            csr_mcycle <= 64'b0;
            csr_minstret <= 64'b0;
            mtime <= 64'b0;
            mtimecmp <= 64'hFFFFFFFFFFFFFFFF;  // Start with max to prevent immediate interrupt
            interrupt_taken <= 1'b0;
        end else if (cpu_running) begin
            // Increment cycle counter every cycle
            csr_mcycle <= csr_mcycle + 1;

            // Increment instruction counter when instruction retires
            if (wb_valid) csr_minstret <= csr_minstret + 1;

            // Increment timer every cycle
            mtime <= mtime + 1;

            // Update mip.MTIP based on timer comparison
            csr_mip[7] <= (mtime >= mtimecmp);

            // Handle interrupt
            interrupt_taken <= 1'b0;
            if (timer_interrupt && !interrupt_taken && !ecall_trap && !pipe_busy) begin
                // Take the interrupt: save state
                csr_mepc <= interrupt_pc;
                csr_mcause <= 32'h80000007;  // Timer interrupt
                csr_mstatus[7] <= csr_mstatus[3];  // MPIE = MIE
                csr_mstatus[3] <= 1'b0;  // Disable interrupts
                interrupt_taken <= 1'b1;
            end

            // Handle ECALL (synchronous exception)
            if (ecall_trap) begin
                csr_mepc <= id_pc;  // Save PC of ECALL instruction
                csr_mcause <= 32'd11;  // Environment call from M-mode
                csr_mstatus[7] <= csr_mstatus[3];  // MPIE = MIE
                csr_mstatus[3] <= 1'b0;  // Disable interrupts
            end

            // Handle MRET instruction - detected in ID stage, acts immediately
            // MRET restores mstatus.MIE from mstatus.MPIE
            if (mret_take) begin
                csr_mstatus[3] <= csr_mstatus[7];  // MIE = MPIE
                csr_mstatus[7] <= 1'b1;  // MPIE = 1
            end

            // CSR write (in MEM stage to avoid hazards)
            // Note: ecall_trap takes priority for MEPC to avoid race condition
            if (mem_valid && mem_csr_en) begin
                case (mem_csr_addr)
                    CSR_MSTATUS: csr_mstatus <= mem_csr_fwd_val;
                    CSR_MIE: csr_mie <= mem_csr_fwd_val;
                    CSR_MTVEC: csr_mtvec <= mem_csr_fwd_val;
                    CSR_MSCRATCH: csr_mscratch <= mem_csr_fwd_val;
                    CSR_MEPC: if (!ecall_trap) csr_mepc <= mem_csr_fwd_val;  // ECALL takes priority
                    CSR_MCAUSE: csr_mcause <= mem_csr_fwd_val;
                    CSR_MTVAL: csr_mtval <= mem_csr_fwd_val;
                    // MIP is mostly read-only, but allow clearing MTIP by software
                    CSR_MIP: csr_mip <= mem_csr_fwd_val;
                    // Performance counters - allow write to lower 32 bits
                    CSR_MCYCLE: csr_mcycle[31:0] <= mem_csr_fwd_val;
                    CSR_MCYCLEH: csr_mcycle[63:32] <= mem_csr_fwd_val;
                    CSR_MINSTRET: csr_minstret[31:0] <= mem_csr_fwd_val;
                    CSR_MINSTRETH: csr_minstret[63:32] <= mem_csr_fwd_val;
                    default: ;  // Unknown CSR, ignore
                endcase
            end

            // Memory-mapped timer writes
            if (mem_mem_write && mem_valid && is_timer_addr) begin
                case (mem_alu_result[3:2])
                    2'b10:   mtimecmp[31:0] <= store_data_shifted;  // 0x1008: MTIMECMP_LO
                    2'b11:   mtimecmp[63:32] <= store_data_shifted;  // 0x100C: MTIMECMP_HI
                    // 0x1000 and 0x1004 are read-only (mtime)
                    default: ;
                endcase
            end
        end
    end

    // =========================================================================
    // Stage 6: WB (Write Back)
    // =========================================================================

    // Load byte/halfword selection and sign/zero extension (moved from MEM for timing)
    logic [31:0] wb_load_data;
    always_comb begin
        wb_load_data = wb_load_data_raw;  // Default: full word (LW)

        case (wb_mem_op)
            3'b000: begin  // LB - load byte signed
                case (wb_addr_lo)
                    2'b00: wb_load_data = {{24{wb_load_data_raw[7]}}, wb_load_data_raw[7:0]};
                    2'b01: wb_load_data = {{24{wb_load_data_raw[15]}}, wb_load_data_raw[15:8]};
                    2'b10: wb_load_data = {{24{wb_load_data_raw[23]}}, wb_load_data_raw[23:16]};
                    2'b11: wb_load_data = {{24{wb_load_data_raw[31]}}, wb_load_data_raw[31:24]};
                endcase
            end
            3'b001: begin  // LH - load halfword signed
                case (wb_addr_lo[1])
                    1'b0: wb_load_data = {{16{wb_load_data_raw[15]}}, wb_load_data_raw[15:0]};
                    1'b1: wb_load_data = {{16{wb_load_data_raw[31]}}, wb_load_data_raw[31:16]};
                endcase
            end
            3'b010: begin  // LW - load word
                wb_load_data = wb_load_data_raw;
            end
            3'b100: begin  // LBU - load byte unsigned
                case (wb_addr_lo)
                    2'b00: wb_load_data = {24'b0, wb_load_data_raw[7:0]};
                    2'b01: wb_load_data = {24'b0, wb_load_data_raw[15:8]};
                    2'b10: wb_load_data = {24'b0, wb_load_data_raw[23:16]};
                    2'b11: wb_load_data = {24'b0, wb_load_data_raw[31:24]};
                endcase
            end
            3'b101: begin  // LHU - load halfword unsigned
                case (wb_addr_lo[1])
                    1'b0: wb_load_data = {16'b0, wb_load_data_raw[15:0]};
                    1'b1: wb_load_data = {16'b0, wb_load_data_raw[31:16]};
                endcase
            end
            default: wb_load_data = wb_load_data_raw;
        endcase
    end

    // Select write-back data: PC+4 for jumps, load data for loads, SC result, or ALU result
    assign wb_rd_data = wb_jump     ? wb_pc_plus4 :
                        wb_mem_read ? wb_load_data :
                        wb_sc_w     ? {31'b0, wb_sc_fail} :  // SC.W returns 0 on success, 1 on fail
        wb_alu_result;

    // =========================================================================
    // CPU Logger (logs CPU memory accesses for debug)
    // =========================================================================
    //
    // Accessible at addr 0x5xxx:
    //   0x5000 = log_count (RO), 0x5004 = log_cycle (RO)
    //   0x5008 = control: [0]=enable, [1]=clear, [2]=log_imem
    //   0x5010 = entry[0][31:0], 0x5014 = entry[0][63:32], 0x5018 = entry[0][95:64], 0x501C = entry[0][127:96]
    //   0x5020 = entry[1][31:0], etc.
    //
    // Entry format (128 bits):
    //   [127:96] - data      (32 bits)
    //   [95:32]  - timestamp (64 bits)
    //   [31:20]  - reserved  (12 bits)
    //   [19:2]   - address   (18 bits)
    //   [1:0]    - type      (00=IFETCH, 01=DLOAD, 10=DSTORE)

    // CPU logger control register
    // Control bits: [0]=enable, [1]=clear (auto-clears), [2]=log_imem
    logic cpulog_enable;
    logic cpulog_log_imem;  // When 0, only log DMEM accesses (default)
    logic cpulog_clear_req;  // Request from host write
    logic cpulog_clear;  // Actual clear signal (delayed by 1 cycle)

    always_ff @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            cpulog_enable <= 1'b1;  // Enabled by default
            cpulog_log_imem <= 1'b0;  // DMEM-only by default (avoids filling buffer with fetches)
            cpulog_clear_req <= 1'b0;
            cpulog_clear <= 1'b0;
        end else begin
            // Delay the clear request by one cycle so cpu_logger sees it
            cpulog_clear <= cpulog_clear_req;
            cpulog_clear_req <= 1'b0;  // Auto-clear request

            if (wen && addr[19:12] == 8'h50 && addr[7:0] == 8'h08) begin
                cpulog_enable <= wdata[0];
                cpulog_clear_req <= wdata[1];
                cpulog_log_imem <= wdata[2];
            end
        end
    end

    wire [7:0]   cpu_log_idx = addr[11:4] - 8'd1;  // Entry 0 at 0x5010, entry 1 at 0x5020, ... entry 255 at 0x5FF0
    wire [127:0] cpu_log_entry;
    wire [31:0] cpu_log_count;
    wire [31:0] cpu_log_cycle;

    cpu_logger #(
        .LOG_DEPTH(256)
    ) u_cpu_logger (
        .clk  (clk),
        .rst_n(rst_n),

        // Control
        .log_enable(cpulog_enable),
        .log_clear (cpulog_clear),
        .log_imem  (cpulog_log_imem),

        // IMEM fetch
        .imem_addr (if_pc),
        .imem_rdata(if_instr),
        .imem_valid(cpu_running && !stall),

        // DMEM access
        .dmem_addr (cpu_dmem_addr),
        .dmem_wdata(cpu_dmem_wdata),
        .dmem_rdata(cpu_dmem_rdata),
        .dmem_wen  (cpu_dmem_we && cpu_running),
        .dmem_ren  (mem_mem_read && mem_valid && cpu_running),

        // Log read interface
        .log_idx  (cpu_log_idx),
        .log_entry(cpu_log_entry),
        .log_count(cpu_log_count),
        .log_cycle(cpu_log_cycle)
    );

    // CPU logger read data mux
    logic [31:0] cpu_logger_rdata;
    always_comb begin
        if (addr[7:4] == 4'h0) begin
            // Control registers at 0x5000-0x500F
            case (addr[3:2])
                2'd0: cpu_logger_rdata = cpu_log_count;  // 0x5000
                2'd1: cpu_logger_rdata = cpu_log_cycle;  // 0x5004
                2'd2: cpu_logger_rdata = {29'b0, cpulog_log_imem, 1'b0, cpulog_enable};  // 0x5008
                default: cpu_logger_rdata = 32'h0;
            endcase
        end else begin
            // Log entries at 0x5010, 0x5020, etc. (128 bits = 4 words each)
            case (addr[3:2])
                2'd0: cpu_logger_rdata = cpu_log_entry[31:0];
                2'd1: cpu_logger_rdata = cpu_log_entry[63:32];
                2'd2: cpu_logger_rdata = cpu_log_entry[95:64];
                2'd3: cpu_logger_rdata = cpu_log_entry[127:96];
            endcase
        end
    end

endmodule
