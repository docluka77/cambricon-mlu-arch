// =============================================================================
// File: rtl/mlu_ipu_core.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Stage 7B — Cambricon IPU (Intelligent Processing Unit) Tensor
//              Processor Core integrating:
//              - mlu_bang_icu (128-bit BANG ISA Decoder & Multi-Queue Scoreboard)
//              - mlu_pmu_clock_gate (Dynamic Clock/Power Gating & Energy Telemetry)
//              - mlu_nram_banked_scratchpad (8-Bank 64b Private NRAM w/ Transpose)
//              - mlu_wram_weight_buffer (Ping-Pong 4-Bank Private WRAM w/ Sparsity)
//              - mlu_tfu_fractal_mac (Multi-Precision Sparse & Quantized Tensor MAC)
//              - mlu_vfu_sfu_pipe (8-Lane Vector & Special Function Unit Pipeline)
//              - mlu_mfu_dma_engine (1D/2D Strided, Gather/Scatter & Decomp DMA)
// =============================================================================
`include "mlu_pkg.sv"

module mlu_ipu_core #(
  parameter logic [1:0] CORE_ID    = 2'd0,
  parameter logic [3:0] CLUSTER_ID = 4'd0
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // Upstream BANG ISA Instruction Dispatch Stream
  input  logic         inst_valid_i,
  output logic         inst_ready_o,
  input  logic [127:0] inst_i,

  // Ping-Pong WRAM Buffer Select & Decompression/Gather Config Inputs
  input  logic         wram_ping_pong_sel_i,
  input  logic [63:0]  mfu_idx_offset_i,
  input  logic [7:0]   mfu_decomp_bitmap_i,
  input  logic [127:0] vfu_cos_sin_lut_i,

  // Cluster Shared SRAM Port (to/from MPU Core)
  output logic         sram_req_valid_o,
  output logic         sram_req_we_o,
  output logic [10:0]  sram_req_addr_o,
  output logic [63:0]  sram_req_wdata_o,
  input  logic         sram_req_grant_i,
  input  logic         sram_resp_valid_i,
  input  logic [63:0]  sram_resp_rdata_i,

  // MPU 1-to-4 Single-Cycle Multi-Cast Broadcast Input
  input  logic         mpu_bcast_valid_i,
  input  logic [10:0]  mpu_bcast_addr_i,
  input  logic [255:0] mpu_bcast_data_i,

  // External HBM2e/HBM3e GDRAM Memory Interface
  output logic         gdram_req_valid_o,
  output logic         gdram_req_we_o,
  output logic [31:0]  gdram_req_addr_o,
  output logic [63:0]  gdram_req_wdata_o,
  input  logic         gdram_resp_valid_i,
  input  logic [63:0]  gdram_resp_rdata_i,

  // Cluster Hardware Union-Task Sync Barrier Handshake (OP_SYNC_CLUSTER)
  output logic         cluster_sync_req_o,
  input  logic         cluster_sync_ack_i,

  // ECC Fault Injection & Aggregated Core RAS Telemetry
  input  logic [2:0]   err_inject_bank_i,
  input  logic [71:0]  err_inject_mask_i,
  output logic         core_sec_err_o,
  output logic         core_ded_err_o,

  // Hardware Performance & Energy Counters
  output logic         core_busy_o,
  output logic [31:0]  inst_retired_cnt_o,
  output logic [31:0]  active_mac_cycles_o,
  output logic [31:0]  gated_saved_cycles_o,
  output logic [31:0]  total_mac_ops_o,
  output logic [31:0]  zero_skip_cnt_o
);

  // ---------------------------------------------------------------------------
  // 1. Internal Interconnect Wires & Engine Control Signals
  // ---------------------------------------------------------------------------
  logic [4:0]       eng_cmd_valid;
  logic [4:0]       eng_cmd_ready;
  logic [127:0]     eng_cmd_inst;
  logic [4:0]       icu_dispatch_mask;
  logic             pwr_gate_cfg_valid;
  logic [7:0]       idle_threshold;
  logic [4:0]       eng_done_valid;
  logic [4:0][7:0]  eng_done_tag;
  logic [4:0]       icu_queue_busy;
  logic             icu_hazard_stall;
  logic [31:0]      icu_hazard_stall_cnt;
  // Internal per-engine completion wires (clean single-driver discipline: zero $_ALDFF_PN_)
  logic             tfu_done_valid;
  logic [7:0]       tfu_done_tag;
  logic             vec_done_valid_q;
  logic [7:0]       vec_done_tag_q;
  logic             mfu_done_valid;
  logic [7:0]       mfu_done_tag;
  logic             llm_done_valid;
  logic [7:0]       llm_done_tag;
  logic             vfu_unit_busy_unused;
  logic             vfu_unit_done_unused;
  logic [7:0]       vfu_unit_tag_unused;

  logic             col_busy_q, llm_busy_q;
  logic [7:0]       col_tag_q;

  assign eng_done_valid = {llm_done_valid, col_busy_q, mfu_done_valid, vec_done_valid_q, tfu_done_valid};
  assign eng_done_tag[0] = tfu_done_tag;
  assign eng_done_tag[1] = vec_done_tag_q;
  assign eng_done_tag[2] = mfu_done_tag;
  assign eng_done_tag[3] = col_tag_q;
  assign eng_done_tag[4] = llm_done_tag;

  // PMU Clock Gate & Energy Wires
  logic [4:0]       eng_busy_vec;
  logic [2:0]       mem_active_vec;
  logic [4:0]       eng_clk_en;
  logic [2:0]       sram_slp;
  logic [2:0]       sram_dslp;
  logic [2:0]       sram_wake_ready;
  logic [31:0]      sram_sleep_cycles;

  // TFU Wires
  logic             tfu_busy;
  logic             tfu_stream_valid;
  logic             tfu_stream_ready;
  logic [255:0]     tfu_nram_act;
  logic [255:0]     tfu_wram_wt;
  logic [31:0]      tfu_wram_sparse_meta;
  logic [15:0]      tfu_quant_scale;
  logic [7:0]       tfu_quant_zp;
  logic [255:0]     tfu_result_data;
  logic             tfu_result_valid;

  // A vector occupies four consecutive NRAM words (A low/high, B low/high).
  // The first two words at dst_addr receive the eight-lane result.
  typedef enum logic [2:0] {
    VEC_IDLE, VEC_FETCH, VEC_ISSUE, VEC_EXEC, VEC_WRITE
  } vec_state_e;
  vec_state_e       vec_state_q;
  mlu_pkg::mlu_inst_t vec_cmd_q;
  logic [127:0]     vec_lut_q, vec_result_q;
  logic [255:0]     vec_operands_q;
  logic [3:0]       vec_read_mask_q, vec_resp_mask_q;
  logic [1:0]       vec_write_mask_q;
  logic             vec_read_selected, vec_write_selected, vec_unit_ready;
  logic [3:0]       vec_read_grants, vec_missing;
  logic [1:0]       vec_write_grants;

  // VFU Wires
  logic             vfu_busy;
  logic [127:0]     vfu_vec_a;
  logic [127:0]     vfu_vec_b;
  logic [127:0]     vfu_vec_out;
  logic             vfu_vec_out_valid;
  logic [31:0]      vfu_softmax_sum;
  logic [15:0]      vfu_softmax_max;
  logic [15:0]      vfu_absmax;
  logic [15:0]      vfu_min_val;
  logic [15:0]      vfu_max_val;
  logic [15:0]      vfu_dyn_scale;

  // Dual-Pipe MFU Wires: Pipe 2A = IO-DMA (GDRAM <-> On-Chip), Pipe 2B = Move-DMA (On-Chip <-> On-Chip)
  mlu_pkg::mlu_inst_t eng_cmd_dec;
  assign eng_cmd_dec = eng_cmd_inst;
  wire              dma_cmd_is_io = (eng_cmd_dec.src_space == mlu_pkg::MEM_SPACE_GDRAM) ||
                                    (eng_cmd_dec.dst_space == mlu_pkg::MEM_SPACE_GDRAM);
  logic             io_dma_cmd_ready, move_dma_cmd_ready;
  logic             io_dma_busy, move_dma_busy;
  logic             io_dma_done_valid, move_dma_done_valid;
  logic [7:0]       io_dma_done_tag, move_dma_done_tag;
  logic             move_done_pend_q;
  logic [7:0]       move_done_tag_q;

  logic             mfu_busy;
  logic             mfu_rd_req_valid;
  logic [2:0]       mfu_rd_req_space;
  logic [31:0]      mfu_rd_req_addr;
  logic             mfu_rd_resp_valid;
  logic [63:0]      mfu_rd_resp_data;
  logic             mfu_wr_req_valid;
  logic [2:0]       mfu_wr_req_space;
  logic [31:0]      mfu_wr_req_addr;
  logic [63:0]      mfu_wr_req_data;
  logic             mfu_transpose_mode;
  logic [31:0]      mfu_comp_bytes_rd;
  logic [31:0]      mfu_uncomp_bytes_wr;

  logic             mv_rd_req_valid;
  logic [2:0]       mv_rd_req_space;
  logic [31:0]      mv_rd_req_addr;
  logic             mv_rd_resp_valid;
  logic [63:0]      mv_rd_resp_data;
  logic             mv_wr_req_valid;
  logic [2:0]       mv_wr_req_space;
  logic [31:0]      mv_wr_req_addr;
  logic [63:0]      mv_wr_req_data;
  logic             mv_transpose_mode;
  logic [31:0]      mv_comp_bytes_rd;
  logic [31:0]      mv_uncomp_bytes_wr;

  assign eng_cmd_ready[2] = dma_cmd_is_io ? io_dma_cmd_ready : move_dma_cmd_ready;
  assign mfu_done_valid   = io_dma_done_valid | move_dma_done_valid | move_done_pend_q;
  assign mfu_done_tag     = io_dma_done_valid   ? io_dma_done_tag :
                            move_done_pend_q    ? move_done_tag_q :
                                                  move_dma_done_tag;

  // Cambricon-LLM Flash-KV & Speculative Decoding Engine Wires
  logic [127:0]     llm_kv_dequant_out;
  logic [63:0]      llm_kv_packed_out;
  logic             llm_flash_req_valid;
  logic [31:0]      llm_flash_page_addr;
  logic [7:0]       llm_accepted_bitmap;
  logic [3:0]       llm_accepted_len;
  logic [2:0]       llm_bonus_token_idx;
  logic [31:0]      llm_total_accepted_tokens;
  logic [31:0]      llm_total_kv_bytes_saved;
  logic [31:0]      llm_flash_ecc_err_cnt;

  // NRAM & WRAM Wires
  logic [7:0]       nram_req_valid;
  logic [7:0]       nram_req_we;
  logic [7:0][9:0]  nram_req_addr;
  logic [7:0][63:0] nram_req_wdata;
  logic [7:0]       nram_req_grant;
  logic [7:0][63:0] nram_resp_rdata;
  logic [7:0]       nram_resp_valid;
  logic             nram_conflict_stall;
  logic [31:0]      nram_conflict_cnt;
  logic             nram_sec_err;
  logic             nram_ded_err;

  logic             wram_dma_we;
  logic [8:0]       wram_dma_addr;
  logic [63:0]      wram_dma_wdata;
  logic             wram_sparse_meta_we;
  logic [31:0]      wram_sparse_meta_wdata;
  logic             wram_tfu_rd_en;
  logic [6:0]       wram_tfu_rd_addr;
  logic [255:0]     wram_tfu_weight_vec;
  logic [31:0]      wram_tfu_sparse_meta;
  logic             wram_tfu_weight_valid;
  logic             wram_sec_err;
  logic             wram_ded_err;

  // ---------------------------------------------------------------------------
  // 2. BANG ISA Instruction Control Unit (ICU) & Scoreboard
  // ---------------------------------------------------------------------------
  mlu_bang_icu #(
    .SCOREBOARD_SLOTS (8)
  ) u_bang_icu (
    .clk_i                (clk_i),
    .rst_ni               (rst_ni),
    .inst_valid_i         (inst_valid_i),
    .inst_ready_o         (inst_ready_o),
    .inst_i               (inst_i),
    .eng_cmd_valid_o      (eng_cmd_valid),
    .eng_cmd_ready_i      (eng_cmd_ready),
    .eng_cmd_inst_o       (eng_cmd_inst),
    .icu_dispatch_mask_o  (icu_dispatch_mask),
    .pwr_gate_cfg_valid_o (pwr_gate_cfg_valid),
    .idle_threshold_o     (idle_threshold),
    .cluster_sync_req_o   (cluster_sync_req_o),
    .cluster_sync_ack_i   (cluster_sync_ack_i),
    .eng_done_valid_i     (eng_done_valid),
    .eng_done_tag_i       (eng_done_tag),
    .queue_busy_o         (icu_queue_busy),
    .hazard_stall_o       (icu_hazard_stall),
    .inst_retired_cnt_o   (inst_retired_cnt_o),
    .hazard_stall_cnt_o   (icu_hazard_stall_cnt)
  );
  // ---------------------------------------------------------------------------
  // 3. Dynamic Clock/Power Gating & Energy Telemetry Controller (PMU)
  // ---------------------------------------------------------------------------
  assign eng_busy_vec   = {llm_busy_q, col_busy_q, mfu_busy, vfu_busy, tfu_busy};
  assign mem_active_vec = {sram_req_valid_o | mpu_bcast_valid_i,
                           wram_dma_we | wram_tfu_rd_en,
                           |nram_req_valid};

  mlu_pmu_clock_gate #(
    .DEFAULT_IDLE_THRESH (8'd8)
  ) u_pmu_clock_gate (
    .clk_i                (clk_i),
    .rst_ni               (rst_ni),
    .eng_busy_i           (eng_busy_vec),
    .icu_dispatch_mask_i  (icu_dispatch_mask),
    .mem_active_i         (mem_active_vec),
    .pwr_gate_cfg_valid_i (pwr_gate_cfg_valid),
    .idle_threshold_i     (idle_threshold),
    .eng_clk_en_o         (eng_clk_en),
    .sram_slp_o           (sram_slp),
    .sram_dslp_o          (sram_dslp),
    .sram_wake_ready_o    (sram_wake_ready),
    .active_mac_cycles_o  (active_mac_cycles_o),
    .gated_saved_cycles_o (gated_saved_cycles_o),
    .sram_sleep_cycles_o  (sram_sleep_cycles)
  );

  // ---------------------------------------------------------------------------
  // 4. Tensor Function Unit (TFU) — Fractal Multi-Precision Sparse/Quant MAC
  // ---------------------------------------------------------------------------
  assign tfu_quant_scale = (vfu_dyn_scale != 16'd0) ? vfu_dyn_scale : 16'h0100;
  assign tfu_quant_zp    = 8'h00;

  mlu_tfu_fractal_mac #(
    .PIPELINE_EN (1'b1),
    .PIPE_STAGES (3)
  ) u_tfu_fractal_mac (
    .clk_i              (clk_i),
    .rst_ni             (rst_ni),
    .cmd_valid_i        (eng_cmd_valid[0]),
    .cmd_ready_o        (eng_cmd_ready[0]),
    .cmd_inst_i         (eng_cmd_inst),
    .stream_valid_i     (tfu_stream_valid),
    .stream_ready_o     (tfu_stream_ready),
    .nram_act_i         (tfu_nram_act),
    .wram_wt_i          (tfu_wram_wt),
    .wram_sparse_meta_i (tfu_wram_sparse_meta),
    .quant_scale_i      (tfu_quant_scale),
    .quant_zp_i         (tfu_quant_zp),
    .tfu_busy_o         (tfu_busy),
    .result_data_o      (tfu_result_data),
    .result_valid_o     (tfu_result_valid),
    .done_valid_o       (tfu_done_valid),
    .done_tag_o         (tfu_done_tag),
    .zero_skip_cnt_o    (zero_skip_cnt_o),
    .total_mac_ops_o    (total_mac_ops_o)
  );

  // ---------------------------------------------------------------------------
  // 5. Vector & Special Function Unit (VFU/SFU) — 8-Lane Pipeline
  // ---------------------------------------------------------------------------
  assign eng_cmd_ready[1] = (vec_state_q == VEC_IDLE);
  assign vfu_busy = (vec_state_q != VEC_IDLE);
  assign vec_read_grants = vec_read_selected ? nram_req_grant[3:0] : 4'b0;
  assign vec_write_grants = vec_write_selected ? nram_req_grant[1:0] : 2'b0;
  assign vec_missing = vec_resp_mask_q & ~nram_resp_valid[3:0];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      vec_state_q       <= VEC_IDLE;
      vec_cmd_q         <= '0;
      vec_lut_q         <= '0;
      vec_operands_q    <= '0;
      vec_result_q      <= '0;
      vec_read_mask_q   <= '0;
      vec_resp_mask_q   <= '0;
      vec_write_mask_q  <= '0;
      vec_done_valid_q  <= 1'b0;
      vec_done_tag_q    <= '0;
    end else begin
      vec_done_valid_q  <= 1'b0;
      vec_resp_mask_q   <= vec_read_grants;
      case (vec_state_q)
        VEC_IDLE: if (eng_cmd_valid[1]) begin
          vec_cmd_q       <= eng_cmd_inst;
          vec_lut_q       <= vfu_cos_sin_lut_i;
          vec_read_mask_q <= 4'b1111;
          vec_state_q     <= VEC_FETCH;
        end
        VEC_FETCH: begin
          // Responses belong only to lanes granted to this command one cycle ago.
          vec_read_mask_q <= (vec_read_mask_q & ~vec_read_grants) | vec_missing;
          for (int b = 0; b < 4; b++) begin
            if (vec_resp_mask_q[b] && nram_resp_valid[b])
              vec_operands_q[b*64 +: 64] <= nram_resp_rdata[b];
          end
          if (!(|vec_read_mask_q) && !(|vec_missing))
            vec_state_q <= VEC_ISSUE;
        end
        VEC_ISSUE: if (vec_unit_ready)
          vec_state_q <= VEC_EXEC;
        VEC_EXEC: if (vfu_vec_out_valid) begin
          vec_result_q     <= vfu_vec_out;
          vec_write_mask_q <= 2'b11;
          vec_state_q      <= VEC_WRITE;
        end
        VEC_WRITE: begin
          vec_write_mask_q <= vec_write_mask_q & ~vec_write_grants;
          if ((vec_write_mask_q & ~vec_write_grants) == 2'b00) begin
            vec_done_valid_q <= 1'b1;
            vec_done_tag_q   <= vec_cmd_q.tag_id;
            vec_state_q      <= VEC_IDLE;
          end
        end
        default: vec_state_q <= VEC_IDLE;
      endcase
    end
  end

  mlu_vfu_sfu_pipe #(
    .DEEP_PIPE (1'b1)
  ) u_vfu_sfu_pipe (
    .clk_i           (clk_i),
    .rst_ni          (rst_ni),
    .cmd_valid_i     (vec_state_q == VEC_ISSUE),
    .cmd_ready_o     (vec_unit_ready),
    .cmd_inst_i      (vec_cmd_q),
    .vec_a_i         (vec_operands_q[127:0]),
    .vec_b_i         (vec_operands_q[255:128]),
    .cos_sin_lut_i   (vec_lut_q),
    .vec_out_o       (vfu_vec_out),
    .vec_out_valid_o (vfu_vec_out_valid),
    .softmax_sum_o   (vfu_softmax_sum),
    .softmax_max_o   (vfu_softmax_max),
    .absmax_o        (vfu_absmax),
    .min_val_o       (vfu_min_val),
    .max_val_o       (vfu_max_val),
    .dyn_scale_o     (vfu_dyn_scale),
    .vfu_busy_o      (vfu_unit_busy_unused),
    .done_valid_o    (vfu_unit_done_unused),
    .done_tag_o      (vfu_unit_tag_unused)
  );

  // ---------------------------------------------------------------------------
  // 6. Dual-Pipe Memory Function Unit (MLUarch05/06 IO-DMA + Move-DMA)
  //    - u_mfu_dma_engine  (IO-DMA Pipe):   Off-chip GDRAM <-> NRAM/WRAM/SRAM
  //    - u_move_dma_engine (Move-DMA Pipe): On-chip NRAM <-> WRAM <-> SRAM
  // ---------------------------------------------------------------------------
  mlu_mfu_dma_engine u_mfu_dma_engine (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .cmd_valid_i             (eng_cmd_valid[2] && dma_cmd_is_io),
    .cmd_ready_o             (io_dma_cmd_ready),
    .cmd_inst_i              (eng_cmd_inst),
    .idx_offset_i            (mfu_idx_offset_i),
    .decomp_bitmap_i         (mfu_decomp_bitmap_i),
    .rd_req_valid_o          (mfu_rd_req_valid),
    .rd_req_space_o          (mfu_rd_req_space),
    .rd_req_addr_o           (mfu_rd_req_addr),
    .rd_resp_valid_i         (mfu_rd_resp_valid),
    .rd_resp_data_i          (mfu_rd_resp_data),
    .wr_req_valid_o          (mfu_wr_req_valid),
    .wr_req_space_o          (mfu_wr_req_space),
    .wr_req_addr_o           (mfu_wr_req_addr),
    .wr_req_data_o           (mfu_wr_req_data),
    .nram_transpose_mode_o   (mfu_transpose_mode),
    .mfu_busy_o              (io_dma_busy),
    .compressed_bytes_rd_o   (mfu_comp_bytes_rd),
    .uncompressed_bytes_wr_o (mfu_uncomp_bytes_wr),
    .done_valid_o            (io_dma_done_valid),
    .done_tag_o              (io_dma_done_tag)
  );

  mlu_mfu_dma_engine u_move_dma_engine (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .cmd_valid_i             (eng_cmd_valid[2] && !dma_cmd_is_io),
    .cmd_ready_o             (move_dma_cmd_ready),
    .cmd_inst_i              (eng_cmd_inst),
    .idx_offset_i            (mfu_idx_offset_i),
    .decomp_bitmap_i         (mfu_decomp_bitmap_i),
    .rd_req_valid_o          (mv_rd_req_valid),
    .rd_req_space_o          (mv_rd_req_space),
    .rd_req_addr_o           (mv_rd_req_addr),
    .rd_resp_valid_i         (mv_rd_resp_valid),
    .rd_resp_data_i          (mv_rd_resp_data),
    .wr_req_valid_o          (mv_wr_req_valid),
    .wr_req_space_o          (mv_wr_req_space),
    .wr_req_addr_o           (mv_wr_req_addr),
    .wr_req_data_o           (mv_wr_req_data),
    .nram_transpose_mode_o   (mv_transpose_mode),
    .mfu_busy_o              (move_dma_busy),
    .compressed_bytes_rd_o   (mv_comp_bytes_rd),
    .uncompressed_bytes_wr_o (mv_uncomp_bytes_wr),
    .done_valid_o            (move_dma_done_valid),
    .done_tag_o              (move_dma_done_tag)
  );
  // ---------------------------------------------------------------------------
  // 7. Private 8-Bank NRAM Scratchpad & 4-Bank Ping-Pong WRAM Weight Buffer
  // ---------------------------------------------------------------------------
  mlu_nram_banked_scratchpad #(
    .NUM_BANKS  (8),
    .BANK_DEPTH (128),
    .DATA_W     (64),
    .ECC_W      (72)
  ) u_nram_scratchpad (
    .clk               (clk_i),
    .rst_n             (rst_ni),
    .req_valid_i       (nram_req_valid),
    .req_we_i          (nram_req_we),
    .req_addr_i        (nram_req_addr),
    .req_wdata_i       (nram_req_wdata),
    .req_grant_o       (nram_req_grant),
    .resp_rdata_o      (nram_resp_rdata),
    .resp_valid_o      (nram_resp_valid),
    .swizzle_en_i      (1'b1),
    .transpose_en_i    (mfu_transpose_mode | mv_transpose_mode),
    .conflict_stall_o  (nram_conflict_stall),
    .conflict_cnt_o    (nram_conflict_cnt),
    .err_inject_bank_i (err_inject_bank_i),
    .err_inject_mask_i (err_inject_mask_i),
    .sec_err_o         (nram_sec_err),
    .ded_err_o         (nram_ded_err)
  );

  mlu_wram_weight_buffer #(
    .NUM_BANKS  (4),
    .BANK_DEPTH (128),
    .DATA_W     (64),
    .ECC_W      (72),
    .META_W     (32)
  ) u_wram_weight_buffer (
    .clk                 (clk_i),
    .rst_n               (rst_ni),
    .ping_pong_sel_i     (wram_ping_pong_sel_i),
    .dma_we_i            (wram_dma_we),
    .dma_addr_i          (wram_dma_addr),
    .dma_wdata_i         (wram_dma_wdata),
    .sparse_meta_we_i    (wram_sparse_meta_we),
    .sparse_meta_wdata_i (wram_sparse_meta_wdata),
    .tfu_rd_en_i         (wram_tfu_rd_en),
    .tfu_rd_addr_i       (wram_tfu_rd_addr),
    .tfu_weight_vec_o    (wram_tfu_weight_vec),
    .tfu_sparse_meta_o   (wram_tfu_sparse_meta),
    .tfu_weight_valid_o  (wram_tfu_weight_valid),
    .err_inject_bank_i   (err_inject_bank_i[1:0]),
    .err_inject_mask_i   (err_inject_mask_i),
    .sec_err_o           (wram_sec_err),
    .ded_err_o           (wram_ded_err)
  );

  // ---------------------------------------------------------------------------
  // 8. Local ENG_MPU_COL ([3]) Responder & Cambricon-LLM Flash-KV Engine ([4])
  // ---------------------------------------------------------------------------
  assign eng_cmd_ready[3]  = ~col_busy_q;
  assign llm_busy_q        = llm_done_valid;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      col_busy_q <= 1'b0;
      col_tag_q  <= 8'd0;
    end else begin
      col_busy_q <= eng_cmd_valid[3] & eng_cmd_ready[3];
      if (eng_cmd_valid[3] && eng_cmd_ready[3]) begin
        col_tag_q <= eng_cmd_inst[103:96];
      end
    end
  end

  mlu_cambricon_llm_flash_kv #(
    .KV_RING_DEPTH (16)
  ) u_cambricon_llm_flash_kv (
    .clk_i                   (clk_i),
    .rst_ni                  (rst_ni),
    .cmd_valid_i             (eng_cmd_valid[4]),
    .cmd_ready_o             (eng_cmd_ready[4]),
    .opcode_i                (eng_cmd_inst[127:122]),
    .prec_i                  (eng_cmd_inst[118:116]),
    .cmd_tag_i               (eng_cmd_inst[103:96]),
    .kv_wr_slot_i            (eng_cmd_inst[67:64]),
    .flash_base_page_i       (eng_cmd_inst[95:64]),
    .kv_fp16_in_i            (vfu_vec_a),
    .kv_rd_en_i              (1'b0),
    .kv_rd_addr_i            (4'd0),
    .kv_dequant_out_o        (llm_kv_dequant_out),
    .kv_packed_out_o         (llm_kv_packed_out),
    .flash_req_valid_o       (llm_flash_req_valid),
    .flash_page_addr_o       (llm_flash_page_addr),
    .flash_ecc_clean_i       (1'b1),
    .draft_prob_i            (vfu_vec_a),
    .target_prob_i           (vfu_vec_b),
    .tree_mask_i             ((eng_cmd_inst[23:16] != 8'd0) ? eng_cmd_inst[23:16] : 8'hFF),
    .accept_thresh_i         (eng_cmd_inst[15:0]),
    .done_valid_o            (llm_done_valid),
    .done_tag_o              (llm_done_tag),
    .accepted_bitmap_o       (llm_accepted_bitmap),
    .accepted_len_o          (llm_accepted_len),
    .bonus_token_idx_o       (llm_bonus_token_idx),
    .total_accepted_tokens_o (llm_total_accepted_tokens),
    .total_kv_bytes_saved_o  (llm_total_kv_bytes_saved),
    .flash_ecc_err_cnt_o     (llm_flash_ecc_err_cnt)
  );
  // ---------------------------------------------------------------------------
  // 9. NRAM, WRAM, Cluster Shared SRAM, & GDRAM Data-Path Routing
  //    Supports true concurrent IO-DMA (GDRAM) + Move-DMA (On-Chip) across
  //    8 independent NRAM banks with 1-entry conflict-retry latches.
  // ---------------------------------------------------------------------------
  logic [6:0] tfu_row_cnt_q;
  logic       tfu_is_tile_q;
  logic [6:0] tfu_src0_base_q, tfu_dst_row_q, tfu_wram_base_q;
  logic [6:0] tfu_k_beats_q, tfu_kb_q, tfu_wram_off_q;
  logic       tfu_fetch_issued, tfu_fetch_valid_q;
  logic [6:0] tfu_read_row, tfu_wram_read_row;

  // Dual-DMA NRAM read/write pending & conflict-retry registers
  logic [2:0]  io_nram_rd_bank_q, mv_nram_rd_bank_q;
  logic        io_nram_rd_pend_q, mv_nram_rd_pend_q;
  logic        io_nram_wr_retry_q, mv_nram_wr_retry_q;
  logic [9:0]  io_nram_wr_addr_q,  mv_nram_wr_addr_q;
  logic [63:0] io_nram_wr_data_q,  mv_nram_wr_data_q;
  logic        io_nram_rd_retry_q, mv_nram_rd_retry_q;
  logic [9:0]  io_nram_rd_addr_q,  mv_nram_rd_addr_q;
  logic        io_nram_wr_gnt, mv_nram_wr_gnt, io_nram_rd_gnt, mv_nram_rd_gnt;

  // Dual-DMA WRAM write retry registers
  logic        io_wram_wr_retry_q, mv_wram_wr_retry_q;
  logic [8:0]  io_wram_wr_addr_q,  mv_wram_wr_addr_q;
  logic [63:0] io_wram_wr_data_q,  mv_wram_wr_data_q;

  // Dual-DMA + Multi-IPU Shared SRAM retry & response owner registers
  logic        io_sram_wr_retry_q, io_sram_rd_retry_q;
  logic [10:0] io_sram_wr_addr_q,  io_sram_rd_addr_q;
  logic [63:0] io_sram_wr_data_q;
  logic        sram_wr_retry_q, sram_rd_retry_q;
  logic [10:0] sram_wr_retry_addr_q, sram_rd_retry_addr_q;
  logic [63:0] sram_wr_retry_data_q;
  logic        sram_rd_is_io_q;

  // Effective DMA requests (live or pending retry)
  wire        io_nram_wr_req = io_nram_wr_retry_q || (mfu_wr_req_valid && (mfu_wr_req_space == mlu_pkg::MEM_SPACE_NRAM));
  wire [9:0]  io_nram_wr_adr = io_nram_wr_retry_q ? io_nram_wr_addr_q : mfu_wr_req_addr[12:3];
  wire [63:0] io_nram_wr_dat = io_nram_wr_retry_q ? io_nram_wr_data_q : mfu_wr_req_data;

  wire        mv_nram_wr_req = mv_nram_wr_retry_q || (mv_wr_req_valid && (mv_wr_req_space == mlu_pkg::MEM_SPACE_NRAM));
  wire [9:0]  mv_nram_wr_adr = mv_nram_wr_retry_q ? mv_nram_wr_addr_q : mv_wr_req_addr[12:3];
  wire [63:0] mv_nram_wr_dat = mv_nram_wr_retry_q ? mv_nram_wr_data_q : mv_wr_req_data;

  wire        io_nram_rd_req = io_nram_rd_retry_q || (mfu_rd_req_valid && (mfu_rd_req_space == mlu_pkg::MEM_SPACE_NRAM));
  wire [9:0]  io_nram_rd_adr = io_nram_rd_retry_q ? io_nram_rd_addr_q : mfu_rd_req_addr[12:3];

  wire        mv_nram_rd_req = mv_nram_rd_retry_q || (mv_rd_req_valid && (mv_rd_req_space == mlu_pkg::MEM_SPACE_NRAM));
  wire [9:0]  mv_nram_rd_adr = mv_nram_rd_retry_q ? mv_nram_rd_addr_q : mv_rd_req_addr[12:3];

  wire        io_wram_wr_req = io_wram_wr_retry_q || (mfu_wr_req_valid && (mfu_wr_req_space == mlu_pkg::MEM_SPACE_WRAM));
  wire [8:0]  io_wram_wr_adr = io_wram_wr_retry_q ? io_wram_wr_addr_q : mfu_wr_req_addr[11:3];
  wire [63:0] io_wram_wr_dat = io_wram_wr_retry_q ? io_wram_wr_data_q : mfu_wr_req_data;

  wire        mv_wram_wr_req = mv_wram_wr_retry_q || (mv_wr_req_valid && (mv_wr_req_space == mlu_pkg::MEM_SPACE_WRAM));
  wire [8:0]  mv_wram_wr_adr = mv_wram_wr_retry_q ? mv_wram_wr_addr_q : mv_wr_req_addr[11:3];
  wire [63:0] mv_wram_wr_dat = mv_wram_wr_retry_q ? mv_wram_wr_data_q : mv_wr_req_data;

  wire        io_wram_wr_gnt = !mpu_bcast_valid_i && io_wram_wr_req;
  wire        mv_wram_wr_gnt = !mpu_bcast_valid_i && !io_wram_wr_req && mv_wram_wr_req;

  wire        io_sram_wr_req = io_sram_wr_retry_q || (mfu_wr_req_valid && (mfu_wr_req_space == mlu_pkg::MEM_SPACE_SRAM));
  wire [10:0] io_sram_wr_adr = io_sram_wr_retry_q ? io_sram_wr_addr_q : mfu_wr_req_addr[13:3];
  wire [63:0] io_sram_wr_dat = io_sram_wr_retry_q ? io_sram_wr_data_q : mfu_wr_req_data;

  wire        io_sram_rd_req = io_sram_rd_retry_q || (mfu_rd_req_valid && (mfu_rd_req_space == mlu_pkg::MEM_SPACE_SRAM));
  wire [10:0] io_sram_rd_adr = io_sram_rd_retry_q ? io_sram_rd_addr_q : mfu_rd_req_addr[13:3];

  wire        mv_sram_wr_req = sram_wr_retry_q || (mv_wr_req_valid && (mv_wr_req_space == mlu_pkg::MEM_SPACE_SRAM));
  wire [10:0] mv_sram_wr_adr = sram_wr_retry_q ? sram_wr_retry_addr_q : mv_wr_req_addr[13:3];
  wire [63:0] mv_sram_wr_dat = sram_wr_retry_q ? sram_wr_retry_data_q : mv_wr_req_data;

  wire        mv_sram_rd_req = sram_rd_retry_q || (mv_rd_req_valid && (mv_rd_req_space == mlu_pkg::MEM_SPACE_SRAM));
  wire [10:0] mv_sram_rd_adr = sram_rd_retry_q ? sram_rd_retry_addr_q : mv_rd_req_addr[13:3];

  // Shared SRAM arbiter selection (priority: io_wr > mv_wr > io_rd > mv_rd)
  wire sel_io_sram_wr = io_sram_wr_req;
  wire sel_mv_sram_wr = !sel_io_sram_wr && mv_sram_wr_req;
  wire sel_io_sram_rd = !sel_io_sram_wr && !sel_mv_sram_wr && io_sram_rd_req;
  wire sel_mv_sram_rd = !sel_io_sram_wr && !sel_mv_sram_wr && !sel_io_sram_rd && mv_sram_rd_req;

  wire tfu_launch          = eng_cmd_valid[0] && eng_cmd_ready[0];
  wire tfu_launch_tile     = (eng_cmd_inst[127:122] == mlu_pkg::OP_BANG_GEMM_TILE);
  wire [6:0] tfu_launch_kb = (eng_cmd_inst[6:0] == 7'd0) ? 7'd1 : eng_cmd_inst[6:0];
  wire [6:0] tfu_next_kb   = ((tfu_kb_q + 7'd1) >= tfu_k_beats_q) ? 7'd0 : (tfu_kb_q + 7'd1);
  wire [6:0] tfu_next_woff = tfu_wram_off_q + 7'd1;

  assign mfu_busy = io_dma_busy | move_dma_busy | move_done_pend_q |
                    io_nram_wr_retry_q | mv_nram_wr_retry_q |
                    io_nram_rd_retry_q | mv_nram_rd_retry_q |
                    io_wram_wr_retry_q | mv_wram_wr_retry_q |
                    io_sram_wr_retry_q | io_sram_rd_retry_q |
                    sram_wr_retry_q    | sram_rd_retry_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      tfu_row_cnt_q        <= 7'd0;
      tfu_is_tile_q        <= 1'b0;
      tfu_src0_base_q      <= 7'd0;
      tfu_dst_row_q        <= 7'd0;
      tfu_wram_base_q      <= 7'd0;
      tfu_k_beats_q        <= 7'd1;
      tfu_kb_q             <= 7'd0;
      tfu_wram_off_q       <= 7'd0;
      tfu_fetch_valid_q    <= 1'b0;
      move_done_pend_q     <= 1'b0;
      move_done_tag_q      <= 8'd0;
      io_nram_rd_bank_q    <= 3'd0;
      mv_nram_rd_bank_q    <= 3'd0;
      io_nram_rd_pend_q    <= 1'b0;
      mv_nram_rd_pend_q    <= 1'b0;
      io_nram_wr_retry_q   <= 1'b0;
      mv_nram_wr_retry_q   <= 1'b0;
      io_nram_wr_addr_q    <= 10'd0;
      mv_nram_wr_addr_q    <= 10'd0;
      io_nram_wr_data_q    <= 64'd0;
      mv_nram_wr_data_q    <= 64'd0;
      io_nram_rd_retry_q   <= 1'b0;
      mv_nram_rd_retry_q   <= 1'b0;
      io_nram_rd_addr_q    <= 10'd0;
      mv_nram_rd_addr_q    <= 10'd0;
      io_wram_wr_retry_q   <= 1'b0;
      mv_wram_wr_retry_q   <= 1'b0;
      io_wram_wr_addr_q    <= 9'd0;
      mv_wram_wr_addr_q    <= 9'd0;
      io_wram_wr_data_q    <= 64'd0;
      mv_wram_wr_data_q    <= 64'd0;
      io_sram_wr_retry_q   <= 1'b0;
      io_sram_rd_retry_q   <= 1'b0;
      io_sram_wr_addr_q    <= 11'd0;
      io_sram_rd_addr_q    <= 11'd0;
      io_sram_wr_data_q    <= 64'd0;
      sram_wr_retry_q      <= 1'b0;
      sram_rd_retry_q      <= 1'b0;
      sram_wr_retry_addr_q <= 11'd0;
      sram_rd_retry_addr_q <= 11'd0;
      sram_wr_retry_data_q <= 64'd0;
      sram_rd_is_io_q      <= 1'b0;
    end else begin
      tfu_fetch_valid_q <= tfu_fetch_issued && (&nram_req_grant[3:0]);
      if (tfu_launch) begin
        tfu_row_cnt_q   <= eng_cmd_inst[38:32];
        tfu_is_tile_q   <= tfu_launch_tile;
        tfu_src0_base_q <= eng_cmd_inst[44:38];
        tfu_dst_row_q   <= eng_cmd_inst[76:70];
        tfu_wram_base_q <= eng_cmd_inst[22:16];
        tfu_k_beats_q   <= tfu_launch_kb;
        tfu_kb_q        <= 7'd0;
        tfu_wram_off_q  <= 7'd0;
      end else if (tfu_stream_valid && tfu_stream_ready) begin
        tfu_row_cnt_q  <= tfu_row_cnt_q + 7'd1;
        if (tfu_is_tile_q) begin
          tfu_kb_q       <= tfu_next_kb;
          tfu_wram_off_q <= tfu_next_woff;
        end
      end

      // Dual-DMA simultaneous completion deferral buffer
      if (io_dma_done_valid && move_dma_done_valid) begin
        move_done_pend_q <= 1'b1;
        move_done_tag_q  <= move_dma_done_tag;
      end else if (!io_dma_done_valid && move_done_pend_q) begin
        move_done_pend_q <= 1'b0;
      end

      // NRAM read pending & conflict retries (checks both port grant AND swizzled bank grant!)
      io_nram_rd_pend_q <= io_nram_rd_gnt && nram_req_grant[io_nram_rd_adr[2:0]];
      if (io_nram_rd_gnt && nram_req_grant[io_nram_rd_adr[2:0]]) io_nram_rd_bank_q <= io_nram_rd_adr[2:0];
      mv_nram_rd_pend_q <= mv_nram_rd_gnt && nram_req_grant[mv_nram_rd_adr[2:0]];
      if (mv_nram_rd_gnt && nram_req_grant[mv_nram_rd_adr[2:0]]) mv_nram_rd_bank_q <= mv_nram_rd_adr[2:0];

      if (io_nram_wr_req && !(io_nram_wr_gnt && nram_req_grant[io_nram_wr_adr[2:0]])) begin
        io_nram_wr_retry_q <= 1'b1;
        io_nram_wr_addr_q  <= io_nram_wr_adr;
        io_nram_wr_data_q  <= io_nram_wr_dat;
      end else if (io_nram_wr_gnt && nram_req_grant[io_nram_wr_adr[2:0]]) begin
        io_nram_wr_retry_q <= 1'b0;
      end

      if (mv_nram_wr_req && !(mv_nram_wr_gnt && nram_req_grant[mv_nram_wr_adr[2:0]])) begin
        mv_nram_wr_retry_q <= 1'b1;
        mv_nram_wr_addr_q  <= mv_nram_wr_adr;
        mv_nram_wr_data_q  <= mv_nram_wr_dat;
      end else if (mv_nram_wr_gnt && nram_req_grant[mv_nram_wr_adr[2:0]]) begin
        mv_nram_wr_retry_q <= 1'b0;
      end

      if (io_nram_rd_req && !(io_nram_rd_gnt && nram_req_grant[io_nram_rd_adr[2:0]])) begin
        io_nram_rd_retry_q <= 1'b1;
        io_nram_rd_addr_q  <= io_nram_rd_adr;
      end else if (io_nram_rd_gnt && nram_req_grant[io_nram_rd_adr[2:0]]) begin
        io_nram_rd_retry_q <= 1'b0;
      end

      if (mv_nram_rd_req && !(mv_nram_rd_gnt && nram_req_grant[mv_nram_rd_adr[2:0]])) begin
        mv_nram_rd_retry_q <= 1'b1;
        mv_nram_rd_addr_q  <= mv_nram_rd_adr;
      end else if (mv_nram_rd_gnt && nram_req_grant[mv_nram_rd_adr[2:0]]) begin
        mv_nram_rd_retry_q <= 1'b0;
      end

      // WRAM write retries for IO-DMA and Move-DMA
      if (io_wram_wr_req && !io_wram_wr_gnt) begin
        io_wram_wr_retry_q <= 1'b1;
        io_wram_wr_addr_q  <= io_wram_wr_adr;
        io_wram_wr_data_q  <= io_wram_wr_dat;
      end else if (io_wram_wr_gnt) begin
        io_wram_wr_retry_q <= 1'b0;
      end

      if (mv_wram_wr_req && !mv_wram_wr_gnt) begin
        mv_wram_wr_retry_q <= 1'b1;
        mv_wram_wr_addr_q  <= mv_wram_wr_adr;
        mv_wram_wr_data_q  <= mv_wram_wr_dat;
      end else if (mv_wram_wr_gnt) begin
        mv_wram_wr_retry_q <= 1'b0;
      end

      // Shared SRAM retries for both IO-DMA and Move-DMA + response owner tracking
      if (io_sram_wr_req && !(sel_io_sram_wr && sram_req_grant_i)) begin
        io_sram_wr_retry_q <= 1'b1;
        io_sram_wr_addr_q  <= io_sram_wr_adr;
        io_sram_wr_data_q  <= io_sram_wr_dat;
      end else if (sel_io_sram_wr && sram_req_grant_i) begin
        io_sram_wr_retry_q <= 1'b0;
      end

      if (mv_sram_wr_req && !(sel_mv_sram_wr && sram_req_grant_i)) begin
        sram_wr_retry_q      <= 1'b1;
        sram_wr_retry_addr_q <= mv_sram_wr_adr;
        sram_wr_retry_data_q <= mv_sram_wr_dat;
      end else if (sel_mv_sram_wr && sram_req_grant_i) begin
        sram_wr_retry_q <= 1'b0;
      end

      if (io_sram_rd_req && !(sel_io_sram_rd && sram_req_grant_i)) begin
        io_sram_rd_retry_q <= 1'b1;
        io_sram_rd_addr_q  <= io_sram_rd_adr;
      end else if (sel_io_sram_rd && sram_req_grant_i) begin
        io_sram_rd_retry_q <= 1'b0;
      end

      if (mv_sram_rd_req && !(sel_mv_sram_rd && sram_req_grant_i)) begin
        sram_rd_retry_q      <= 1'b1;
        sram_rd_retry_addr_q <= mv_sram_rd_adr;
      end else if (sel_mv_sram_rd && sram_req_grant_i) begin
        sram_rd_retry_q <= 1'b0;
      end

      if ((sel_io_sram_rd || sel_mv_sram_rd) && sram_req_grant_i) begin
        sram_rd_is_io_q <= sel_io_sram_rd;
      end
    end
  end

  // Dispatch prefetches the first synchronous SRAM row. Advance only when the
  // TFU consumes both operands and retry any cycle lost to another NRAM client.
  assign tfu_read_row = tfu_launch ? (tfu_launch_tile ? eng_cmd_inst[44:38] : eng_cmd_inst[38:32]) :
                        tfu_is_tile_q ? (tfu_src0_base_q + ((tfu_stream_ready && tfu_stream_valid) ? tfu_next_kb : tfu_kb_q)) :
                        (tfu_row_cnt_q + 7'(tfu_stream_ready && tfu_stream_valid));
  assign tfu_wram_read_row = tfu_launch ? (tfu_launch_tile ? eng_cmd_inst[22:16] : eng_cmd_inst[38:32]) :
                             tfu_is_tile_q ? (tfu_wram_base_q + ((tfu_stream_ready && tfu_stream_valid) ? tfu_next_woff : tfu_wram_off_q)) :
                             (tfu_row_cnt_q + 7'(tfu_stream_ready && tfu_stream_valid));
  assign wram_tfu_rd_en   = tfu_fetch_issued;
  assign wram_tfu_rd_addr = tfu_wram_read_row;
  assign tfu_stream_valid = tfu_fetch_valid_q && wram_tfu_weight_valid &&
                            (&nram_resp_valid[3:0]);
  assign tfu_nram_act         = {nram_resp_rdata[3], nram_resp_rdata[2],
                                 nram_resp_rdata[1], nram_resp_rdata[0]};
  assign tfu_wram_wt          = wram_tfu_weight_vec;
  assign tfu_wram_sparse_meta = wram_tfu_sparse_meta;

  assign vfu_vec_a = {nram_resp_rdata[1], nram_resp_rdata[0]};
  assign vfu_vec_b = {nram_resp_rdata[3], nram_resp_rdata[2]};

  // WRAM Shadow Write from MPU Broadcast, IO-DMA, or Move-DMA
  assign wram_dma_we = mpu_bcast_valid_i | io_wram_wr_req | mv_wram_wr_req;
  assign wram_dma_addr = mpu_bcast_valid_i ? mpu_bcast_addr_i[8:0] :
                         io_wram_wr_req    ? io_wram_wr_adr : mv_wram_wr_adr;
  assign wram_dma_wdata = mpu_bcast_valid_i ? mpu_bcast_data_i[63:0] :
                          io_wram_wr_req    ? io_wram_wr_dat : mv_wram_wr_dat;
  assign wram_sparse_meta_we = wram_dma_we;
  assign wram_sparse_meta_wdata = wram_dma_wdata[31:0];

  // NRAM 8-Bank Concurrent Request Multiplexer
  // Allows simultaneous IO-DMA, Move-DMA, and Compute accesses on distinct banks!
  always_comb begin
    tfu_fetch_issued   = 1'b0;
    vec_read_selected  = 1'b0;
    vec_write_selected = 1'b0;
    io_nram_wr_gnt     = 1'b0;
    mv_nram_wr_gnt     = 1'b0;
    io_nram_rd_gnt     = 1'b0;
    mv_nram_rd_gnt     = 1'b0;
    for (int b = 0; b < 8; b++) begin
      nram_req_valid[b] = 1'b0;
      nram_req_we[b]    = 1'b0;
      nram_req_addr[b]  = {tfu_row_cnt_q, b[2:0]};
      nram_req_wdata[b] = 64'd0;
    end

    // Tier 1: High-priority single-cycle multi-bank writebacks (banks 0..3 / 2..3)
    if (mpu_bcast_valid_i) begin
      for (int b = 0; b < 4; b++) begin
        nram_req_valid[b] = 1'b1;
        nram_req_we[b]    = 1'b1;
        nram_req_addr[b]  = {mpu_bcast_addr_i[6:0], b[2:0]};
        nram_req_wdata[b] = mpu_bcast_data_i[b*64 +: 64];
      end
    end else if (tfu_result_valid) begin
      for (int b = 0; b < 4; b++) begin
        nram_req_valid[b] = 1'b1;
        nram_req_we[b]    = 1'b1;
        nram_req_addr[b]  = {tfu_is_tile_q ? tfu_dst_row_q : tfu_row_cnt_q, b[2:0]};
        nram_req_wdata[b] = tfu_result_data[b*64 +: 64];
      end
    end else if (llm_done_valid) begin
      nram_req_valid[2] = 1'b1;
      nram_req_we[2]    = 1'b1;
      nram_req_wdata[2] = llm_kv_packed_out;
      nram_req_valid[3] = 1'b1;
      nram_req_we[3]    = 1'b1;
      nram_req_wdata[3] = {llm_total_accepted_tokens[31:0], 17'd0,
                           llm_bonus_token_idx, llm_accepted_len, llm_accepted_bitmap};
    end

    // Tier 2: Independent per-bank Dual-DMA accesses (IO-DMA & Move-DMA run concurrently!)
    if (io_nram_wr_req && !nram_req_valid[io_nram_wr_adr[2:0]]) begin
      io_nram_wr_gnt                      = 1'b1;
      nram_req_valid[io_nram_wr_adr[2:0]] = 1'b1;
      nram_req_we[io_nram_wr_adr[2:0]]    = 1'b1;
      nram_req_addr[io_nram_wr_adr[2:0]]  = io_nram_wr_adr;
      nram_req_wdata[io_nram_wr_adr[2:0]] = io_nram_wr_dat;
    end
    if (mv_nram_wr_req && !nram_req_valid[mv_nram_wr_adr[2:0]]) begin
      mv_nram_wr_gnt                      = 1'b1;
      nram_req_valid[mv_nram_wr_adr[2:0]] = 1'b1;
      nram_req_we[mv_nram_wr_adr[2:0]]    = 1'b1;
      nram_req_addr[mv_nram_wr_adr[2:0]]  = mv_nram_wr_adr;
      nram_req_wdata[mv_nram_wr_adr[2:0]] = mv_nram_wr_dat;
    end
    if (io_nram_rd_req && !nram_req_valid[io_nram_rd_adr[2:0]]) begin
      io_nram_rd_gnt                      = 1'b1;
      nram_req_valid[io_nram_rd_adr[2:0]] = 1'b1;
      nram_req_we[io_nram_rd_adr[2:0]]    = 1'b0;
      nram_req_addr[io_nram_rd_adr[2:0]]  = io_nram_rd_adr;
    end
    if (mv_nram_rd_req && !nram_req_valid[mv_nram_rd_adr[2:0]]) begin
      mv_nram_rd_gnt                      = 1'b1;
      nram_req_valid[mv_nram_rd_adr[2:0]] = 1'b1;
      nram_req_we[mv_nram_rd_adr[2:0]]    = 1'b0;
      nram_req_addr[mv_nram_rd_adr[2:0]]  = mv_nram_rd_adr;
    end

    // Tier 3: VFU/TFU accesses on banks 0..3 when those banks are free
    if ((vec_state_q == VEC_WRITE) && !(|(nram_req_valid[1:0] & vec_write_mask_q))) begin
      vec_write_selected = 1'b1;
      for (int b = 0; b < 2; b++) begin
        if (vec_write_mask_q[b]) begin
          nram_req_valid[b] = 1'b1;
          nram_req_we[b]    = 1'b1;
          nram_req_addr[b]  = vec_cmd_q.dst_addr[12:3] + 10'(b);
          nram_req_wdata[b] = vec_result_q[b*64 +: 64];
        end
      end
    end else if ((tfu_launch || tfu_stream_ready) && !(|nram_req_valid[3:0])) begin
      tfu_fetch_issued = 1'b1;
      for (int b = 0; b < 4; b++) begin
        nram_req_valid[b] = 1'b1;
        nram_req_we[b]    = 1'b0;
        nram_req_addr[b]  = {tfu_read_row, b[2:0]};
      end
    end else if ((vec_state_q == VEC_FETCH) && !(|(nram_req_valid[3:0] & vec_read_mask_q))) begin
      vec_read_selected = 1'b1;
      for (int b = 0; b < 4; b++) begin
        if (vec_read_mask_q[b]) begin
          nram_req_valid[b] = 1'b1;
          nram_req_we[b]    = 1'b0;
          if ((b >= 2) && (vec_cmd_q.src1_or_strd[15:3] != 13'd0))
            nram_req_addr[b] = vec_cmd_q.src1_or_strd[12:3] + 10'(b - 2);
          else
            nram_req_addr[b] = vec_cmd_q.src0_addr[12:3] + 10'(b);
        end
      end
    end
  end

  // External Cluster Shared SRAM & GDRAM Routing (Dual-DMA + Multi-IPU retry)
  assign sram_req_valid_o = sel_io_sram_wr | sel_mv_sram_wr | sel_io_sram_rd | sel_mv_sram_rd;
  assign sram_req_we_o    = sel_io_sram_wr | sel_mv_sram_wr;
  assign sram_req_addr_o  = sel_io_sram_wr ? io_sram_wr_adr :
                            sel_mv_sram_wr ? mv_sram_wr_adr :
                            sel_io_sram_rd ? io_sram_rd_adr : mv_sram_rd_adr;
  assign sram_req_wdata_o = sel_io_sram_wr ? io_sram_wr_dat : mv_sram_wr_dat;

  wire mfu_gdram_rd = mfu_rd_req_valid && (mfu_rd_req_space == mlu_pkg::MEM_SPACE_GDRAM);
  wire mfu_gdram_wr = mfu_wr_req_valid && (mfu_wr_req_space == mlu_pkg::MEM_SPACE_GDRAM);
  assign gdram_req_valid_o = mfu_gdram_rd | mfu_gdram_wr;
  assign gdram_req_we_o    = mfu_gdram_wr;
  assign gdram_req_addr_o  = mfu_gdram_wr ? mfu_wr_req_addr : mfu_rd_req_addr;
  assign gdram_req_wdata_o = mfu_wr_req_data;

  // Demux read responses strictly to the originating DMA pipe (IO-DMA vs Move-DMA)
  wire io_sram_resp_v = sram_resp_valid_i && sram_rd_is_io_q;
  wire mv_sram_resp_v = sram_resp_valid_i && !sram_rd_is_io_q;

  assign mfu_rd_resp_valid = io_nram_rd_pend_q | io_sram_resp_v | gdram_resp_valid_i;
  assign mfu_rd_resp_data  = io_nram_rd_pend_q ? nram_resp_rdata[io_nram_rd_bank_q] :
                             (io_sram_resp_v   ? sram_resp_rdata_i : gdram_resp_rdata_i);

  assign mv_rd_resp_valid  = mv_nram_rd_pend_q | mv_sram_resp_v;
  assign mv_rd_resp_data   = mv_nram_rd_pend_q ? nram_resp_rdata[mv_nram_rd_bank_q] :
                             sram_resp_rdata_i;

  assign core_sec_err_o = nram_sec_err | wram_sec_err;
  assign core_ded_err_o = nram_ded_err | wram_ded_err;
  assign core_busy_o    = (|icu_queue_busy) | (|eng_busy_vec) | icu_hazard_stall;

  wire _unused_ok = &{1'b0, CORE_ID, CLUSTER_ID, mpu_bcast_addr_i[10:9],
                      eng_cmd_dec.opcode, eng_cmd_dec.engine, eng_cmd_dec.prec,
                      eng_cmd_dec.sparse_mode, eng_cmd_dec.dep_mask, eng_cmd_dec.tag_id,
                      eng_cmd_dec.dst_addr, eng_cmd_dec.src0_addr, eng_cmd_dec.src1_or_strd,
                      eng_cmd_dec.len_or_dims,
                      icu_hazard_stall_cnt, eng_clk_en, sram_slp, sram_dslp, sram_wake_ready,
                      sram_sleep_cycles, vfu_softmax_sum, vfu_softmax_max, vfu_absmax,
                      vfu_min_val, vfu_max_val, mfu_comp_bytes_rd, mfu_uncomp_bytes_wr,
                      mv_comp_bytes_rd, mv_uncomp_bytes_wr,
                      mv_rd_req_addr[31:14], mv_rd_req_addr[2:0],
                      mv_wr_req_addr[31:14], mv_wr_req_addr[2:0],
                      vfu_unit_busy_unused, vfu_unit_done_unused, vfu_unit_tag_unused,
                      nram_req_grant, nram_resp_valid, nram_conflict_stall, nram_conflict_cnt,
                      wram_tfu_weight_valid, llm_kv_dequant_out, llm_flash_req_valid,
                      llm_flash_page_addr, llm_total_kv_bytes_saved, llm_flash_ecc_err_cnt};

endmodule : mlu_ipu_core
