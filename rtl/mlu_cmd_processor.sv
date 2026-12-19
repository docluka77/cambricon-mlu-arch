// =============================================================================
// File: rtl/mlu_cmd_processor.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Programmable Host Command Queue Processor, Instruction Fetcher,
//              4-Level Hardware Loop Controller, Dynamic CSR Config Engine,
//              Collective Sync Dispatcher, Interrupt Controller, and Precise
//              Exception Trap Unit for Cambricon BANG 128-bit ISA Programs.
// =============================================================================

module mlu_cmd_processor #(
  parameter int unsigned IMEM_DEPTH   = 2048,
  parameter int unsigned CMDQ_DEPTH   = 16,
  parameter int unsigned WATCHDOG_LIM = 200000,
  localparam int unsigned PC_W        = $clog2(IMEM_DEPTH),
  localparam int unsigned CMDQ_W      = $clog2(CMDQ_DEPTH)
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // Host MMIO Register & Instruction Memory Load Interface
  //   0x0000 CTRL          (W: [0]=en, [1]=soft_rst, [2]=irq_clr)
  //   0x0004 STATUS        (R: [0]=busy, [1]=idle, [2]=halted, [3]=exc, [7:4]=q_used)
  //   0x0008 CMDQ_HEAD     (R)
  //   0x000C CMDQ_DOORBELL (W: {inst_count[15:0], base_pc[15:0]} -> pushes cmd)
  //   0x0010 IRQ_ENABLE    (RW: [0]=done, [1]=sync, [2]=exc, [3]=ecc_ded, [4]=link)
  //   0x0014 IRQ_STATUS    (RW1C)
  //   0x0018 EXC_CAUSE     (R: 0=none, 1=illegal_op, 2=ecc_ded, 3=oob_pc, 4=watchdog, 5=coll_fault)
  //   0x001C EXC_PC        (R)
  //   0x0020 EXC_INST_LO   (R)
  //   0x0024 PERF_CYCLES   (R)
  //   0x0028 PERF_ISSUED   (R)
  //   0x002C CFG_CORE_MASK (RW: [3:0]=active IPU core mask, default 4'b0001)
  //   0x4000..0x7FFF IMEM  (W/R: 4x 32-bit words per 128-bit instruction)
  input  logic         mmio_valid_i,
  input  logic         mmio_we_i,
  input  logic [15:0]  mmio_addr_i,
  input  logic [31:0]  mmio_wdata_i,
  output logic [31:0]  mmio_rdata_o,
  output logic         irq_o,

  // Fast Direct 128-bit Program Loader Port (for large model binaries)
  input  logic         imem_load_we_i,
  input  logic [PC_W-1:0] imem_load_addr_i,
  input  logic [127:0] imem_load_wdata_i,

  // Dispatched Instruction Streams to mlu_chip_top
  output logic [3:0]          ipu_inst_valid_o,
  input  logic [3:0]          ipu_inst_ready_i,
  output logic [3:0][127:0]   ipu_inst_o,
  output logic                mpu_cmd_valid_o,
  input  logic                mpu_cmd_ready_i,
  output logic [127:0]        mpu_cmd_inst_o,

  // Dynamic CSR Controls to mlu_chip_top
  output logic [3:0]          union_task_mask_o,
  output logic                wram_ping_pong_sel_o,
  output logic [63:0]         mfu_idx_offset_o,
  output logic [7:0]          mfu_decomp_bitmap_o,
  output logic [127:0]        vfu_cos_sin_lut_o,

  // Chip Execution Status & RAS Fault Inputs
  input  logic                chip_busy_i,
  input  logic                chip_ded_err_i,

  // External Multi-Chip Collective Bridge Interface
  output logic                coll_req_valid_o,
  output logic [2:0]          coll_op_o,
  output logic [1:0]          coll_red_func_o,
  output logic [2:0]          coll_root_o,
  output logic [10:0]         coll_sram_src_o,
  output logic [10:0]         coll_sram_dst_o,
  output logic [15:0]         coll_len_o,
  output logic [31:0]         coll_tag_o,
  input  logic                coll_done_i,
  input  logic                coll_fault_i,

  // Exported Status Pins for Direct Testbench Inspection
  output logic                cp_busy_o,
  output logic                cp_halted_o,
  output logic                cp_exc_o,
  output logic [3:0]          exc_cause_o,
  output logic [31:0]         perf_cycles_o
);

  import mlu_pkg::*;

  // ---------------------------------------------------------------------------
  // 1. Instruction Memory (IMEM) & Command Queue Ring Buffer
  // ---------------------------------------------------------------------------
  logic [127:0] imem_q [0:IMEM_DEPTH-1];
  logic [31:0]  cmdq_q [0:CMDQ_DEPTH-1]; // {inst_limit[15:0], base_pc[15:0]}
  logic [CMDQ_W-1:0] cmdq_head_q, cmdq_tail_q;
  logic [CMDQ_W:0]   cmdq_used_q;

  // Control, Interrupt, Exception, & Performance Registers
  logic        ctrl_en_q;
  logic [4:0]  irq_en_q, irq_status_q;
  logic [3:0]  exc_cause_q;
  logic [31:0] exc_pc_q, exc_inst_lo_q;
  logic [31:0] perf_cycles_q, perf_issued_q;
  logic [3:0]  core_mask_q;
  logic [31:0] watchdog_q;

  // Hardware 4-Level Scalar Loop Stack (3-bit sp tracks 0..4 without wrap!)
  logic [2:0]      loop_sp_q;
  logic [PC_W-1:0] loop_pc_q  [0:3];
  logic [15:0]     loop_rem_q [0:3];

  // Execution FSM
  typedef enum logic [2:0] {
    CP_IDLE      = 3'd0,
    CP_FETCH     = 3'd1,
    CP_DRAIN_CFG = 3'd2,
    CP_COLL_WAIT = 3'd3,
    CP_DRAIN_END = 3'd4,
    CP_FAULT     = 3'd5
  } cp_state_e;

  cp_state_e       state_q;
  logic [PC_W-1:0] pc_q;
  logic [15:0]     pc_limit_q;
  logic            halted_q;
  logic [3:0]      pending_cores_q;
  logic            in_multi_issue_q;

  // ---------------------------------------------------------------------------
  // 2. Instruction Fetch & Legal BANG ISA Opcode Validator
  // ---------------------------------------------------------------------------
  wire [127:0] raw_inst = imem_q[pc_q];
  mlu_inst_t   dec;
  assign dec = raw_inst;

  function automatic logic is_legal_opcode(input mlu_opcode_e opc);
    case (opc)
      OP_NOP, OP_SYNC_IPU, OP_SYNC_CLUSTER, OP_PWR_GATE_CFG,
      OP_LOOP_BEGIN, OP_LOOP_END, OP_SET_CFG, OP_HALT,
      OP_BANG_MATMUL, OP_BANG_CONV2D, OP_BANG_SPARSE_MM,
      OP_BANG_QUANT_MM, OP_BANG_GEMM_TILE,
      OP_BANG_VADD, OP_BANG_VMUL, OP_BANG_SOFTMAX, OP_BANG_ROPE,
      OP_BANG_RMSNORM, OP_BANG_SWIGLU, OP_BANG_QUANT_STAT,
      OP_BANG_VSUB, OP_BANG_VRELU, OP_BANG_VMAX,
      OP_BANG_VREQUANT, OP_BANG_VCONV_Q2I8, OP_BANG_VCONV_I82Q,
      OP_BANG_MEMCPY_1D, OP_BANG_MEMCPY_2D, OP_BANG_GATHER,
      OP_BANG_SCATTER, OP_BANG_DECOMP_DMA, OP_BANG_TRANSPOSE,
      OP_MPU_BCAST_SRAM, OP_MPU_ALLREDUCE,
      OP_LLM_KV_PACK, OP_LLM_SPEC_VERIFY: is_legal_opcode = 1'b1;
      default: is_legal_opcode = 1'b0;
    endcase
  endfunction

  wire inst_legal     = is_legal_opcode(dec.opcode);
  wire is_halt        = (dec.opcode == OP_HALT);
  wire is_set_cfg     = (dec.opcode == OP_SET_CFG);
  wire is_loop_begin  = (dec.opcode == OP_LOOP_BEGIN);
  wire is_loop_end    = (dec.opcode == OP_LOOP_END);
  wire is_ext_coll    = (dec.opcode == OP_MPU_ALLREDUCE) && (dec.src_space == MEM_SPACE_MLULK);
  wire is_local_mpu   = (dec.engine == ENG_MPU_COL) && !is_ext_coll;
  wire is_ipu_inst    = inst_legal && !is_halt && !is_set_cfg &&
                        !is_loop_begin && !is_loop_end && !is_ext_coll && !is_local_mpu;

  // Target IPU dispatch mask (single core from dec.dep_mask/core_mask or multi-core broadcast)
  wire [3:0] target_cores = (dec.opcode == OP_SYNC_CLUSTER) ? core_mask_q :
                            (dec.src1_or_strd[15:12] != 4'd0 && dec.opcode == OP_SYNC_IPU) ? core_mask_q :
                            (core_mask_q == 4'd0 ? 4'b0001 : core_mask_q);
  wire [3:0] eff_issue_mask = in_multi_issue_q ? pending_cores_q : target_cores;

  // Combinational outputs to mlu_chip_top & collective bridge
  assign ipu_inst_valid_o = (state_q == CP_FETCH && ctrl_en_q && is_ipu_inst) ? eff_issue_mask : 4'd0;
  assign mpu_cmd_valid_o  = (state_q == CP_FETCH && ctrl_en_q && is_local_mpu);
  assign mpu_cmd_inst_o   = raw_inst;
  for (genvar c = 0; c < 4; c++) begin : g_ipu_broadcast
    assign ipu_inst_o[c] = raw_inst;
  end

  assign union_task_mask_o = (core_mask_q == 4'd0) ? 4'b0001 : core_mask_q;
  assign coll_req_valid_o  = (state_q == CP_COLL_WAIT);
  assign coll_op_o         = dec.src1_or_strd[2:0];
  assign coll_red_func_o   = dec.src1_or_strd[4:3];
  assign coll_root_o       = dec.src1_or_strd[7:5];
  assign coll_sram_src_o   = dec.src0_addr[13:3];
  assign coll_sram_dst_o   = dec.dst_addr[13:3];
  assign coll_len_o        = (dec.len_or_dims == 16'd0) ? 16'd8 : dec.len_or_dims;
  assign coll_tag_o        = {24'hC011_00, dec.tag_id};

  assign irq_o         = |(irq_status_q & irq_en_q);
  assign cp_busy_o     = (state_q != CP_IDLE && state_q != CP_FAULT) || (cmdq_used_q != '0);
  assign cp_halted_o   = halted_q;
  assign cp_exc_o      = (state_q == CP_FAULT);
  assign exc_cause_o   = exc_cause_q;
  assign perf_cycles_o = perf_cycles_q;

  // ---------------------------------------------------------------------------
  // 3. MMIO Read Multiplexer
  //    0x4000..0x7FFF: IMEM[0..1023], 0x8000..0xFFFF: IMEM[0..2047]
  // ---------------------------------------------------------------------------
  wire            mmio_is_imem   = mmio_addr_i[15] || (mmio_addr_i[15:14] == 2'b01);
  wire [PC_W-1:0] imem_mmio_idx  = mmio_addr_i[15] ? mmio_addr_i[PC_W+3:4] : {1'b0, mmio_addr_i[13:4]};
  wire [1:0]      imem_mmio_word = mmio_addr_i[3:2];
  always_comb begin
    mmio_rdata_o = 32'd0;
    if (mmio_is_imem) begin
      mmio_rdata_o = imem_q[imem_mmio_idx][imem_mmio_word*32 +: 32];
    end else begin
      case (mmio_addr_i[7:0])
        8'h00: mmio_rdata_o = {31'd0, ctrl_en_q};
        8'h04: mmio_rdata_o = {24'd0, 4'(cmdq_used_q), cp_exc_o, halted_q, (state_q == CP_IDLE), cp_busy_o};
        8'h08: mmio_rdata_o = {28'd0, cmdq_head_q};
        8'h0C: mmio_rdata_o = {28'd0, cmdq_tail_q};
        8'h10: mmio_rdata_o = {27'd0, irq_en_q};
        8'h14: mmio_rdata_o = {27'd0, irq_status_q};
        8'h18: mmio_rdata_o = {28'd0, exc_cause_q};
        8'h1C: mmio_rdata_o = exc_pc_q;
        8'h20: mmio_rdata_o = exc_inst_lo_q;
        8'h24: mmio_rdata_o = perf_cycles_q;
        8'h28: mmio_rdata_o = perf_issued_q;
        8'h2C: mmio_rdata_o = {28'd0, core_mask_q};
        default: mmio_rdata_o = 32'd0;
      endcase
    end
  end

  // ---------------------------------------------------------------------------
  // 4. Sequential Command Queue, Fetch/Loop/CSR Execution, & Exception Unit
  // ---------------------------------------------------------------------------
  wire mmio_soft_rst = mmio_valid_i && mmio_we_i && (mmio_addr_i == 16'h0000) && mmio_wdata_i[1];
  wire mmio_cmd_push = mmio_valid_i && mmio_we_i && (mmio_addr_i == 16'h000C) && (cmdq_used_q < (CMDQ_W+1)'(CMDQ_DEPTH));
  wire [3:0] ipu_rem = eff_issue_mask & ~ipu_inst_ready_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ctrl_en_q            <= 1'b1;
      irq_en_q             <= 5'b11111;
      irq_status_q         <= 5'd0;
      exc_cause_q          <= 4'd0;
      exc_pc_q             <= 32'd0;
      exc_inst_lo_q        <= 32'd0;
      perf_cycles_q        <= 32'd0;
      perf_issued_q        <= 32'd0;
      core_mask_q          <= 4'b0001;
      watchdog_q           <= 32'd0;
      cmdq_head_q          <= '0;
      cmdq_tail_q          <= '0;
      cmdq_used_q          <= '0;
      loop_sp_q            <= 3'd0;
      state_q              <= CP_IDLE;
      pc_q                 <= '0;
      pc_limit_q           <= 16'd0;
      halted_q             <= 1'b0;
      pending_cores_q      <= 4'd0;
      in_multi_issue_q     <= 1'b0;
      wram_ping_pong_sel_o <= 1'b0;
      mfu_idx_offset_o     <= {16'd24, 16'd16, 16'd8, 16'd0};
      mfu_decomp_bitmap_o  <= 8'hFF;
      vfu_cos_sin_lut_o    <= 128'd0;
      for (int i = 0; i < 4; i++) begin
        loop_pc_q[i]  <= '0;
        loop_rem_q[i] <= 16'd0;
      end
    end else if (mmio_soft_rst) begin
      state_q              <= CP_IDLE;
      exc_cause_q          <= 4'd0;
      irq_status_q         <= 5'd0;
      halted_q             <= 1'b0;
      loop_sp_q            <= 3'd0;
      watchdog_q           <= 32'd0;
      in_multi_issue_q     <= 1'b0;
      cmdq_head_q          <= '0;
      cmdq_tail_q          <= '0;
      cmdq_used_q          <= '0;
    end else begin
      // Direct 128-bit IMEM Load Port
      if (imem_load_we_i) begin
        imem_q[imem_load_addr_i] <= imem_load_wdata_i;
      end

      // MMIO Writes
      if (mmio_valid_i && mmio_we_i) begin
        if (mmio_is_imem) begin
          imem_q[imem_mmio_idx][imem_mmio_word*32 +: 32] <= mmio_wdata_i;
        end else begin
          case (mmio_addr_i[7:0])
            8'h00: begin
              ctrl_en_q <= mmio_wdata_i[0];
              if (mmio_wdata_i[2]) irq_status_q <= 5'd0;
            end
            8'h0C: begin
              if (cmdq_used_q < (CMDQ_W+1)'(CMDQ_DEPTH)) begin
                cmdq_q[cmdq_tail_q] <= mmio_wdata_i;
                cmdq_tail_q         <= cmdq_tail_q + 1'b1;
                cmdq_used_q         <= cmdq_used_q + 1'b1;
              end
            end
            8'h10: irq_en_q     <= mmio_wdata_i[4:0];
            8'h14: irq_status_q <= irq_status_q & ~mmio_wdata_i[4:0];
            8'h2C: core_mask_q  <= mmio_wdata_i[3:0];
            default: ;
          endcase
        end
      end

      // Hardware RAS Exception: ECC Double-Bit Error
      if (chip_ded_err_i && state_q != CP_FAULT) begin
        state_q         <= CP_FAULT;
        exc_cause_q     <= 4'd2;
        exc_pc_q        <= {{(32-PC_W){1'b0}}, pc_q};
        exc_inst_lo_q   <= raw_inst[31:0];
        irq_status_q[3] <= 1'b1;
        irq_status_q[2] <= 1'b1;
      end else if (state_q != CP_IDLE && state_q != CP_FAULT && ctrl_en_q) begin
        perf_cycles_q <= perf_cycles_q + 32'd1;
        if (watchdog_q >= WATCHDOG_LIM) begin
          state_q         <= CP_FAULT;
          exc_cause_q     <= 4'd4;
          exc_pc_q        <= {{(32-PC_W){1'b0}}, pc_q};
          exc_inst_lo_q   <= raw_inst[31:0];
          irq_status_q[2] <= 1'b1;
        end else begin
          watchdog_q <= watchdog_q + 32'd1;
        end
      end

      // Main Command Execution FSM
      if (!(chip_ded_err_i && state_q != CP_FAULT) && !(state_q != CP_IDLE && state_q != CP_FAULT && watchdog_q >= WATCHDOG_LIM)) begin
        case (state_q)
          CP_IDLE: begin
            watchdog_q <= 32'd0;
            if (ctrl_en_q && (cmdq_used_q != '0)) begin
              pc_q         <= cmdq_q[cmdq_head_q][PC_W-1:0];
              pc_limit_q   <= cmdq_q[cmdq_head_q][31:16];
              halted_q     <= 1'b0;
              loop_sp_q    <= 3'd0;
              state_q      <= CP_FETCH;
            end
          end

          CP_FETCH: if (ctrl_en_q) begin
            if ((pc_limit_q != 16'd0) && ({{(16-PC_W){1'b0}}, pc_q} >= pc_limit_q)) begin
              // Out-of-bounds PC exception trap
              state_q         <= CP_FAULT;
              exc_cause_q     <= 4'd3;
              exc_pc_q        <= {{(32-PC_W){1'b0}}, pc_q};
              exc_inst_lo_q   <= raw_inst[31:0];
              irq_status_q[2] <= 1'b1;
            end else if (!inst_legal) begin
              // Precise Illegal Opcode Exception Trap
              state_q         <= CP_FAULT;
              exc_cause_q     <= 4'd1;
              exc_pc_q        <= {{(32-PC_W){1'b0}}, pc_q};
              exc_inst_lo_q   <= raw_inst[31:0];
              irq_status_q[2] <= 1'b1;
            end else if (is_halt) begin
              state_q <= CP_DRAIN_END;
            end else if (is_set_cfg || is_ext_coll) begin
              state_q <= CP_DRAIN_CFG;
            end else if (is_loop_begin) begin
              if (loop_sp_q < 3'd4) begin
                loop_pc_q[loop_sp_q[1:0]]  <= pc_q + 1'b1;
                loop_rem_q[loop_sp_q[1:0]] <= (dec.len_or_dims == 16'd0) ? 16'd1 : dec.len_or_dims;
                loop_sp_q                  <= loop_sp_q + 3'd1;
              end
              pc_q          <= pc_q + 1'b1;
              perf_issued_q <= perf_issued_q + 32'd1;
            end else if (is_loop_end) begin
              perf_issued_q <= perf_issued_q + 32'd1;
              if (loop_sp_q != 3'd0 && loop_rem_q[loop_sp_q[1:0] - 2'd1] > 16'd1) begin
                loop_rem_q[loop_sp_q[1:0] - 2'd1] <= loop_rem_q[loop_sp_q[1:0] - 2'd1] - 16'd1;
                pc_q                              <= loop_pc_q[loop_sp_q[1:0] - 2'd1];
              end else begin
                if (loop_sp_q != 3'd0) loop_sp_q <= loop_sp_q - 3'd1;
                pc_q <= pc_q + 1'b1;
              end
            end else if (is_local_mpu) begin
              if (mpu_cmd_ready_i) begin
                pc_q          <= pc_q + 1'b1;
                perf_issued_q <= perf_issued_q + 32'd1;
                watchdog_q    <= 32'd0;
              end
            end else begin
              // Standard IPU instruction (supports single-core or multi-core broadcast)
              if (ipu_rem == 4'd0) begin
                in_multi_issue_q <= 1'b0;
                pc_q             <= pc_q + 1'b1;
                perf_issued_q    <= perf_issued_q + 32'd1;
                watchdog_q       <= 32'd0;
              end else begin
                in_multi_issue_q <= 1'b1;
                pending_cores_q  <= ipu_rem;
              end
            end
          end

          CP_DRAIN_CFG: begin
            if (!chip_busy_i) begin
              watchdog_q <= 32'd0;
              if (is_set_cfg) begin
                case (dec.dst_addr[3:0])
                  4'd0: wram_ping_pong_sel_o    <= dec.src0_addr[0];
                  4'd1: vfu_cos_sin_lut_o[31:0]  <= dec.src0_addr;
                  4'd2: vfu_cos_sin_lut_o[63:32] <= dec.src0_addr;
                  4'd3: vfu_cos_sin_lut_o[95:64] <= dec.src0_addr;
                  4'd4: vfu_cos_sin_lut_o[127:96]<= dec.src0_addr;
                  4'd5: begin
                    mfu_decomp_bitmap_o      <= dec.src0_addr[7:0];
                    mfu_idx_offset_o[31:0]   <= {dec.src1_or_strd, dec.len_or_dims};
                  end
                  4'd6: vfu_cos_sin_lut_o <= {4{dec.src0_addr}};
                  4'd7: core_mask_q       <= dec.src0_addr[3:0];
                  default: ;
                endcase
                pc_q          <= pc_q + 1'b1;
                perf_issued_q <= perf_issued_q + 32'd1;
                state_q       <= CP_FETCH;
              end else begin
                state_q <= CP_COLL_WAIT;
              end
            end
          end

          CP_COLL_WAIT: begin
            if (coll_fault_i) begin
              state_q         <= CP_FAULT;
              exc_cause_q     <= 4'd5;
              exc_pc_q        <= {{(32-PC_W){1'b0}}, pc_q};
              exc_inst_lo_q   <= raw_inst[31:0];
              irq_status_q[4] <= 1'b1;
              irq_status_q[2] <= 1'b1;
            end else if (coll_done_i) begin
              pc_q          <= pc_q + 1'b1;
              perf_issued_q <= perf_issued_q + 32'd1;
              watchdog_q    <= 32'd0;
              state_q       <= CP_FETCH;
            end
          end

          CP_DRAIN_END: begin
            if (!chip_busy_i) begin
              halted_q        <= 1'b1;
              irq_status_q[0] <= 1'b1;
              cmdq_head_q     <= cmdq_head_q + 1'b1;
              cmdq_used_q     <= cmdq_used_q + (CMDQ_W+1)'(mmio_cmd_push) - 1'b1;
              state_q         <= CP_IDLE;
            end
          end

          CP_FAULT: ;
          default: state_q <= CP_IDLE;
        endcase
      end
    end
  end

  wire _unused_ok = &{1'b0, pc_limit_q, dec.prec, dec.sparse_mode, dec.dst_space, dec.dep_mask};

endmodule : mlu_cmd_processor
