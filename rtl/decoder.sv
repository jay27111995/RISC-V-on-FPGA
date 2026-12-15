// Instruction Decoder
// Extracts fields from 32-bit RISC-V instruction
//
// RISC-V Instruction Formats:
//
// R-type (register-register): ADD, SUB, AND, OR, XOR
// [31:25]  [24:20] [19:15] [14:12] [11:7] [6:0]
//  funct7   rs2     rs1    funct3   rd    opcode
//    7       5       5       3       5      7
//
// I-type (immediate): ADDI, LW
// [31:20]    [19:15] [14:12] [11:7] [6:0]
//  imm[11:0]  rs1    funct3   rd    opcode
//    12        5       3       5      7
//
// S-type (store): SW
// [31:25]    [24:20] [19:15] [14:12] [11:7]    [6:0]
//  imm[11:5]  rs2     rs1    funct3  imm[4:0]  opcode
//    7         5       5       3       5         7
//
// B-type (branch): BEQ, BNE
// [31]     [30:25]   [24:20] [19:15] [14:12] [11:8]    [7]      [6:0]
//  imm[12]  imm[10:5]  rs2     rs1    funct3  imm[4:1]  imm[11]  opcode
//    1        6         5       5       3       4         1        7
//
module decoder (
    input logic [31:0] instr,  // 32-bit instruction

    // Register addresses
    output logic [4:0] rs1,  // source register 1
    output logic [4:0] rs2,  // source register 2
    output logic [4:0] rd,   // destination register

    // Immediate value (sign-extended to 32 bits)
    output logic [31:0] imm,

    // Control signals
    output logic [4:0] alu_op,     // ALU operation (5 bits for M extension)
    output logic       reg_write,  // write to register file?
    output logic       alu_src,    // ALU source: 0=rs2, 1=immediate
    output logic       mem_read,   // load from memory?
    output logic       mem_write,  // store to memory?
    output logic [2:0] mem_op,     // memory size: 000=LB, 001=LH, 010=LW, 100=LBU, 101=LHU
    output logic       branch,     // branch instruction?
    output logic [2:0] branch_op,  // branch type (funct3): 000=BEQ, 001=BNE, etc.
    output logic       jump,       // JAL or JALR instruction?
    output logic       jump_reg,   // JALR (jump to register+offset)?
    output logic       lui,        // LUI instruction (rd = imm)?
    output logic       auipc,      // AUIPC instruction (rd = PC + imm)?
    output logic       ebreak,     // EBREAK instruction (halt CPU)?
    output logic       ecall,      // ECALL instruction (environment call)?
    output logic       wfi,        // WFI instruction (wait for interrupt)?
    output logic       fence,      // FENCE instruction (memory barrier)?
    output logic       fence_i,    // FENCE.I instruction (instruction barrier)?
    output logic       lr_w,       // LR.W instruction (load-reserved)?
    output logic       sc_w,       // SC.W instruction (store-conditional)?

    // CSR signals
    output logic        csr_en,   // CSR instruction?
    output logic [ 1:0] csr_op,   // 00=RW, 01=RS, 10=RC
    output logic        csr_imm,  // Use immediate (CSRRWI, etc.)?
    output logic [11:0] csr_addr  // CSR address
);

    // Extract fixed fields (same position for all formats)
    logic [6:0] opcode;
    logic [2:0] funct3;
    logic [6:0] funct7;

    assign opcode = instr[6:0];
    assign funct3 = instr[14:12];
    assign funct7 = instr[31:25];

    // Register fields
    assign rs1 = instr[19:15];
    assign rs2 = instr[24:20];
    assign rd = instr[11:7];

    // Opcodes
    localparam OP_RTYPE = 7'b0110011;  // ADD, SUB, AND, OR, XOR
    localparam OP_ITYPE = 7'b0010011;  // ADDI, ANDI, ORI, XORI
    localparam OP_LOAD = 7'b0000011;  // LW
    localparam OP_STORE = 7'b0100011;  // SW
    localparam OP_BRANCH = 7'b1100011;  // BEQ, BNE
    localparam OP_JAL = 7'b1101111;  // JAL
    localparam OP_JALR = 7'b1100111;  // JALR
    localparam OP_LUI = 7'b0110111;  // LUI
    localparam OP_AUIPC = 7'b0010111;  // AUIPC
    localparam OP_SYSTEM = 7'b1110011;  // ECALL, EBREAK, CSR, WFI
    localparam OP_MISCMEM = 7'b0001111;  // FENCE, FENCE.I
    localparam OP_AMO = 7'b0101111;  // LR.W, SC.W (A extension)

    // Decode logic
    always_comb begin
        // Defaults
        imm = 32'b0;
        alu_op = 5'b00000;
        reg_write = 0;
        alu_src = 0;
        mem_read = 0;
        mem_write = 0;
        mem_op = 3'b010;  // Default to word (LW/SW)
        branch = 0;
        branch_op = 3'b000;
        jump = 0;
        jump_reg = 0;
        lui = 0;
        auipc = 0;
        ebreak = 0;
        ecall = 0;
        wfi = 0;
        fence = 0;
        fence_i = 0;
        lr_w = 0;
        sc_w = 0;
        csr_en = 0;
        csr_op = 2'b00;
        csr_imm = 0;
        csr_addr = 12'b0;

        case (opcode)
            OP_RTYPE: begin  // R-type: ADD, SUB, AND, OR, XOR, SLL, SRL, SRA, SLT, SLTU + M extension
                reg_write = 1;
                alu_src   = 0;  // use rs2

                if (funct7 == 7'b0000001) begin
                    // M extension: MUL, MULH, MULHSU, MULHU, DIV, DIVU, REM, REMU
                    case (funct3)
                        3'b000:  alu_op = 5'b10000;  // MUL
                        3'b001:  alu_op = 5'b10001;  // MULH
                        3'b010:  alu_op = 5'b10010;  // MULHSU
                        3'b011:  alu_op = 5'b10011;  // MULHU
                        3'b100:  alu_op = 5'b10100;  // DIV
                        3'b101:  alu_op = 5'b10101;  // DIVU
                        3'b110:  alu_op = 5'b10110;  // REM
                        3'b111:  alu_op = 5'b10111;  // REMU
                        default: alu_op = 5'b00000;
                    endcase
                end else begin
                    // RV32I base R-type
                    case (funct3)
                        3'b000:  alu_op = (funct7[5]) ? 5'b00001 : 5'b00000;  // SUB or ADD
                        3'b001:  alu_op = 5'b00101;  // SLL
                        3'b010:  alu_op = 5'b01000;  // SLT
                        3'b011:  alu_op = 5'b01001;  // SLTU
                        3'b100:  alu_op = 5'b00100;  // XOR
                        3'b101:  alu_op = (funct7[5]) ? 5'b00111 : 5'b00110;  // SRA or SRL
                        3'b110:  alu_op = 5'b00011;  // OR
                        3'b111:  alu_op = 5'b00010;  // AND
                        default: alu_op = 5'b00000;
                    endcase
                end
            end

            OP_ITYPE: begin  // I-type: ADDI, ANDI, ORI, XORI, SLLI, SRLI, SRAI, SLTI, SLTIU
                reg_write = 1;
                alu_src = 1;  // use immediate
                // I-type immediate: instr[31:20] = 12-bit signed immediate
                // Sign-extend to 32 bits by replicating bit 31
                imm = {{20{instr[31]}}, instr[31:20]};
                case (funct3)
                    3'b000:  alu_op = 5'b00000;  // ADDI
                    3'b010:  alu_op = 5'b01000;  // SLTI
                    3'b011:  alu_op = 5'b01001;  // SLTIU
                    3'b001: begin  // SLLI
                        alu_op = 5'b00101;
                        imm = {27'b0, instr[24:20]};  // shamt is bottom 5 bits
                    end
                    3'b101: begin  // SRLI or SRAI
                        alu_op = (instr[30]) ? 5'b00111 : 5'b00110;
                        imm = {27'b0, instr[24:20]};  // shamt is bottom 5 bits
                    end
                    3'b111:  alu_op = 5'b00010;  // ANDI
                    3'b110:  alu_op = 5'b00011;  // ORI
                    3'b100:  alu_op = 5'b00100;  // XORI
                    default: alu_op = 5'b00000;
                endcase
            end

            OP_LOAD: begin  // LB, LH, LW, LBU, LHU: rd = memory[rs1 + imm]
                reg_write = 1;   // write loaded data to rd
                alu_src = 1;     // ALU uses immediate
                mem_read = 1;    // read from data memory
                mem_op = funct3; // 000=LB, 001=LH, 010=LW, 100=LBU, 101=LHU
                alu_op = 5'b00000; // ADD: address = rs1 + imm
                // I-type immediate (same as ADDI)
                imm = {{20{instr[31]}}, instr[31:20]};
            end

            OP_STORE: begin  // SB, SH, SW: memory[rs1 + imm] = rs2
                reg_write = 0;   // no register write
                alu_src = 1;     // ALU uses immediate
                mem_write = 1;   // write to data memory
                mem_op = funct3; // 000=SB, 001=SH, 010=SW
                alu_op = 5'b00000; // ADD: address = rs1 + imm
                // S-type immediate: split across instr[31:25] and instr[11:7]
                imm = {{20{instr[31]}}, instr[31:25], instr[11:7]};
            end

            OP_BRANCH: begin  // BEQ, BNE: if (condition) PC += imm
                branch = 1;
                branch_op = funct3;  // 000=BEQ, 001=BNE, 100=BLT, 101=BGE, 110=BLTU, 111=BGEU
                alu_op = 5'b00001;  // SUB: compare rs1 - rs2, check zero flag
                // B-type immediate: imm[12|10:5|4:1|11], shifted left by 1 (2-byte aligned)
                imm = {{20{instr[31]}}, instr[7], instr[30:25], instr[11:8], 1'b0};
            end

            OP_JAL: begin  // JAL: rd = PC + 4, PC = PC + imm
                reg_write = 1;  // Write PC+4 to rd
                jump = 1;
                // J-type immediate: imm[20|10:1|11|19:12], shifted left by 1
                imm = {{12{instr[31]}}, instr[19:12], instr[20], instr[30:21], 1'b0};
            end

            OP_JALR: begin  // JALR: rd = PC + 4, PC = rs1 + imm
                reg_write = 1;   // Write PC+4 to rd
                jump = 1;
                jump_reg = 1;    // Target is rs1 + imm
                alu_src = 1;     // ALU uses immediate
                alu_op = 5'b00000; // ADD: compute rs1 + imm
                // I-type immediate
                imm = {{20{instr[31]}}, instr[31:20]};
            end

            OP_LUI: begin  // LUI: rd = imm << 12
                reg_write = 1;
                lui = 1;
                // U-type immediate: upper 20 bits, lower 12 bits are 0
                imm = {instr[31:12], 12'b0};
            end

            OP_AUIPC: begin  // AUIPC: rd = PC + (imm << 12)
                reg_write = 1;
                auipc = 1;
                // U-type immediate: upper 20 bits, lower 12 bits are 0
                imm = {instr[31:12], 12'b0};
            end

            OP_SYSTEM: begin  // ECALL, EBREAK, CSR instructions, WFI, MRET
                // EBREAK: instr = 0x00100073 (imm[11:0] = 0x001)
                // ECALL:  instr = 0x00000073 (imm[11:0] = 0x000)
                // WFI:    instr = 0x10500073 (imm[11:0] = 0x105)
                // MRET:   instr = 0x30200073 (imm[11:0] = 0x302)
                // CSR: funct3 != 0
                if (funct3 == 3'b000) begin
                    // ECALL/EBREAK/MRET/WFI
                    case (instr[31:20])
                        12'h000: ecall = 1;  // ECALL
                        12'h001: ebreak = 1;  // EBREAK
                        12'h105: wfi = 1;  // WFI - wait for interrupt
                        12'h302: ;  // MRET - handled separately in riscv_soc
                        default: ;  // Unknown, treat as NOP
                    endcase
                end else begin
                    // CSR instructions
                    csr_en = 1;
                    csr_addr = instr[31:20];
                    reg_write = 1;  // CSR read goes to rd

                    case (funct3)
                        3'b001: begin
                            csr_op  = 2'b00;
                            csr_imm = 0;
                        end  // CSRRW
                        3'b010: begin
                            csr_op  = 2'b01;
                            csr_imm = 0;
                        end  // CSRRS
                        3'b011: begin
                            csr_op  = 2'b10;
                            csr_imm = 0;
                        end  // CSRRC
                        3'b101: begin
                            csr_op  = 2'b00;
                            csr_imm = 1;
                        end  // CSRRWI
                        3'b110: begin
                            csr_op  = 2'b01;
                            csr_imm = 1;
                        end  // CSRRSI
                        3'b111: begin
                            csr_op  = 2'b10;
                            csr_imm = 1;
                        end  // CSRRCI
                        default: csr_en = 0;
                    endcase

                    // For immediate variants, use rs1 field as zimm (zero-extended)
                    imm = {27'b0, instr[19:15]};
                end
            end

            OP_MISCMEM: begin  // FENCE, FENCE.I
                // FENCE:   funct3 = 000, opcode = 0001111
                // FENCE.I: funct3 = 001, opcode = 0001111
                // Both are NOPs for our simple in-order, single-hart, no-cache design
                case (funct3)
                    3'b000:  fence = 1;  // FENCE - memory ordering (NOP)
                    3'b001:  fence_i = 1;  // FENCE.I - instruction fetch barrier (NOP)
                    default: ;  // Unknown, treat as NOP
                endcase
            end

            OP_AMO: begin  // A extension: LR.W, SC.W
                // AMO format: [31:27]=funct5 [26:25]=aq,rl [24:20]=rs2 [19:15]=rs1 [14:12]=funct3 [11:7]=rd [6:0]=opcode
                // LR.W:  funct5=00010, rs2=00000, funct3=010
                // SC.W:  funct5=00011, funct3=010
                if (funct3 == 3'b010) begin  // .W (word)
                    case (funct7[6:2])  // funct5
                        5'b00010: begin  // LR.W
                            lr_w = 1;
                            reg_write = 1;
                            mem_read = 1;
                            mem_op = 3'b010;  // Word
                            alu_op = 5'b00000;  // ADD (rs1 + 0)
                            alu_src = 1;
                            imm = 32'b0;  // Address is just rs1
                        end
                        5'b00011: begin  // SC.W
                            sc_w = 1;
                            reg_write = 1;  // rd gets success/fail (0/1)
                            mem_write = 1;
                            mem_op = 3'b010;  // Word
                            alu_op = 5'b00000;  // ADD (rs1 + 0)
                            alu_src = 1;
                            imm = 32'b0;  // Address is just rs1
                        end
                        default: ;  // Other AMO ops not implemented
                    endcase
                end
            end

            default: begin
                // NOP or unknown - do nothing
            end
        endcase
    end

endmodule
