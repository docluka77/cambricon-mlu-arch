// =============================================================================
// File: rtl/mlu_programmable_soc.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Complete Programmable Cambricon Single-Chip SoC and 4-Chip
//              Distributed Tensor-Parallel System:
//              1. mlu_programmable_soc:
//                 - mlu_cmd_processor (MMIO Command Queue, 2048x128b IMEM,
//                   4-level hardware loop stack, dynamic CSR, IRQ, exceptions)
//                 - mlu_chip_top (4x IPU Core + MPU + Cluster Shared SRAM +
//                   MFU DMA + TFU MatMul/Tile + VFU Vector/SFU/Requant)
//                 - 8192x64b (64 KB) synchronous HBM/GDRAM channel model
//              2. mlu_4chip_programmable_system:
//                 - 4x mlu_programmable_soc (Ranks 0..3)
//                 - Hardware Multi-Chunk Collective SRAM Bridge (INT32 & Q8.8)
//                 - Real 4-Node mlu_collective_fabric over CRC-16 + Replay +
//                   Link-Reset-Resilient PCS Links (all 7 CNCL ops)
// =============================================================================

module mlu_programmable_soc #(
  parameter logic [3:0]  CHIP_CLUSTER_ID = 4'd0,
  parameter int unsigned IMEM_DEPTH      = 2048,
  parameter int unsigned GDRAM_WORDS     = 8192,
  parameter bit          INJECT_MPU_SRAM = 1'b0,
  localparam int unsigned PC_W           = $clog2(IMEM_DEPTH),
  localparam int unsigned GDRAM_AW       = $clog2(GDRAM_WORDS)
) (
  input  logic                clk_i,
  input  logic                rst_ni,

  // Host MMIO Interface (Control, Command Queue Doorbell, IRQ, Exceptions, IMEM)
  input  logic                mmio_valid_i,
  input  logic                mmio_we_i,
  input  logic [15:0]         mmio_addr_i,
  input  logic [31:0]         mmio_wdata_i,
  output logic [31:0]         mmio_rdata_o,
  output logic                irq_o,

  // Fast Direct 128-bit IMEM Program Loader
  input  logic                imem_load_we_i,
  input  logic [PC_W-1:0]     imem_load_addr_i,
  input  logic [127:0]        imem_load_wdata_i,

  // Host Direct GDRAM / HBM Preload & Result Readback Port (word-addressed)
  input  logic                host_gdram_we_i,
  input  logic [GDRAM_AW-1:0] host_gdram_addr_i,
  input  logic [63:0]         host_gdram_wdata_i,
  output logic [63:0]         host_gdram_rdata_o,

  // External Collective Bridge Interface (connects to mlu_4chip_programmable_system)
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

  // External Shared SRAM Port (for Collective Bridge or Host SRAM inspection)
  input  logic                ext_sram_valid_i,
  input  logic                ext_sram_we_i,
  input  logic [10:0]         ext_sram_addr_i,
  input  logic [63:0]         ext_sram_wdata_i,
  output logic                ext_sram_grant_o,
  output logic [63:0]         ext_sram_rdata_o,
  output logic                ext_sram_rvalid_o,

  // ECC Fault Injection & SoC Telemetry
  input  logic [2:0]          err_inject_bank_i,
  input  logic [71:0]         err_inject_mask_i,
  output logic                cp_busy_o,
  output logic                cp_halted_o,
  output logic                cp_exc_o,
  output logic [3:0]          exc_cause_o,
  output logic                chip_sec_err_o,
  output logic                chip_ded_err_o,
  output logic [31:0]         perf_cycles_o,
  output logic [31:0]         total_retired_insts_o,
  output logic [31:0]         total_mac_ops_o
);

  // Command Processor <-> mlu_chip_top wires
  logic [3:0]        ipu_inst_valid, ipu_inst_ready;
  logic [3:0][127:0] ipu_inst;
  logic              mpu_cmd_valid, mpu_cmd_ready;
  logic [127:0]      mpu_cmd_inst;
  logic [3:0]        union_task_mask;
  logic              wram_ping_pong_sel;
  logic [63:0]       mfu_idx_offset;
  logic [7:0]        mfu_decomp_bitmap;
  logic [127:0]      vfu_cos_sin_lut;
  logic              chip_busy;

  // Chip <-> Synchronous GDRAM / HBM Channel
  logic              gdram_req_valid, gdram_req_we;
  logic [31:0]       gdram_req_addr;
  logic [63:0]       gdram_req_wdata;
  logic              gdram_resp_valid_q;
  logic [63:0]       gdram_resp_rdata_q;

  logic [63:0]       gdram_mem [0:GDRAM_WORDS-1];

  // Host readback is combinational for instant post-run verification;
  // Chip GDRAM reads are 1-cycle synchronous matching mlu_mtp_cluster lockstep.
  assign host_gdram_rdata_o = gdram_mem[host_gdram_addr_i];

  wire [GDRAM_AW-1:0] chip_gdram_waddr = gdram_req_addr[GDRAM_AW+2:3];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      gdram_resp_valid_q <= 1'b0;
      gdram_resp_rdata_q <= 64'd0;
    end else begin
      gdram_resp_valid_q <= 1'b0;
      if (host_gdram_we_i) begin
        gdram_mem[host_gdram_addr_i] <= host_gdram_wdata_i;
      end
      if (gdram_req_valid) begin
        if (gdram_req_we) begin
          gdram_mem[chip_gdram_waddr] <= gdram_req_wdata;
        end else begin
          gdram_resp_valid_q <= 1'b1;
          gdram_resp_rdata_q <= gdram_mem[chip_gdram_waddr];
        end
      end
    end
  end

  mlu_cmd_processor #(
    .IMEM_DEPTH   (IMEM_DEPTH),
    .CMDQ_DEPTH   (16),
    .WATCHDOG_LIM (500000)
  ) u_cmd_proc (
    .clk_i                (clk_i),
    .rst_ni               (rst_ni),
    .mmio_valid_i         (mmio_valid_i),
    .mmio_we_i            (mmio_we_i),
    .mmio_addr_i          (mmio_addr_i),
    .mmio_wdata_i         (mmio_wdata_i),
    .mmio_rdata_o         (mmio_rdata_o),
    .irq_o                (irq_o),
    .imem_load_we_i       (imem_load_we_i),
    .imem_load_addr_i     (imem_load_addr_i),
    .imem_load_wdata_i    (imem_load_wdata_i),
    .ipu_inst_valid_o     (ipu_inst_valid),
    .ipu_inst_ready_i     (ipu_inst_ready),
    .ipu_inst_o           (ipu_inst),
    .mpu_cmd_valid_o      (mpu_cmd_valid),
    .mpu_cmd_ready_i      (mpu_cmd_ready),
    .mpu_cmd_inst_o       (mpu_cmd_inst),
    .union_task_mask_o    (union_task_mask),
    .wram_ping_pong_sel_o (wram_ping_pong_sel),
    .mfu_idx_offset_o     (mfu_idx_offset),
    .mfu_decomp_bitmap_o  (mfu_decomp_bitmap),
    .vfu_cos_sin_lut_o    (vfu_cos_sin_lut),
    .chip_busy_i          (chip_busy),
    .chip_ded_err_i       (chip_ded_err_o),
    .coll_req_valid_o     (coll_req_valid_o),
    .coll_op_o            (coll_op_o),
    .coll_red_func_o      (coll_red_func_o),
    .coll_root_o          (coll_root_o),
    .coll_sram_src_o      (coll_sram_src_o),
    .coll_sram_dst_o      (coll_sram_dst_o),
    .coll_len_o           (coll_len_o),
    .coll_tag_o           (coll_tag_o),
    .coll_done_i          (coll_done_i),
    .coll_fault_i         (coll_fault_i),
    .cp_busy_o            (cp_busy_o),
    .cp_halted_o          (cp_halted_o),
    .cp_exc_o             (cp_exc_o),
    .exc_cause_o          (exc_cause_o),
    .perf_cycles_o        (perf_cycles_o)
  );

  // Unused telemetry / C2C tie-offs for clean zero-warning lint
  logic        mpu_done_valid_unused;
  logic [7:0]  mpu_done_tag_unused;
  logic        c2c_tx_valid_unused, c2c_ack_valid_unused, c2c_nack_valid_unused;
  logic [127:0] c2c_tx_flit_unused;
  logic [4:0]  c2c_ack_seq_unused, c2c_nack_seq_unused;
  logic [31:0] active_mac_unused, gated_saved_unused, union_bar_unused;
  logic [31:0] routed_flit_unused, c2c_crc_unused, c2c_retrans_unused;

  mlu_chip_top #(
    .CHIP_CLUSTER_ID (CHIP_CLUSTER_ID),
    .NUM_IPUS        (4),
    .INJECT_MPU_SRAM (INJECT_MPU_SRAM)
  ) u_chip (
    .clk_i                      (clk_i),
    .rst_ni                     (rst_ni),
    .ipu_inst_valid_i           (ipu_inst_valid),
    .ipu_inst_ready_o           (ipu_inst_ready),
    .ipu_inst_i                 (ipu_inst),
    .mpu_cmd_valid_i            (mpu_cmd_valid),
    .mpu_cmd_ready_o            (mpu_cmd_ready),
    .mpu_cmd_inst_i             (mpu_cmd_inst),
    .mpu_done_valid_o           (mpu_done_valid_unused),
    .mpu_done_tag_o             (mpu_done_tag_unused),
    .union_task_mask_i          (union_task_mask),
    .wram_ping_pong_sel_i       (wram_ping_pong_sel),
    .mfu_idx_offset_i           (mfu_idx_offset),
    .mfu_decomp_bitmap_i        (mfu_decomp_bitmap),
    .vfu_cos_sin_lut_i          (vfu_cos_sin_lut),
    .noc_allreduce_en_i         (1'b1),
    .ext_sram_valid_i           (ext_sram_valid_i),
    .ext_sram_we_i              (ext_sram_we_i),
    .ext_sram_addr_i            (ext_sram_addr_i),
    .ext_sram_wdata_i           (ext_sram_wdata_i),
    .ext_sram_grant_o           (ext_sram_grant_o),
    .ext_sram_rdata_o           (ext_sram_rdata_o),
    .ext_sram_rvalid_o          (ext_sram_rvalid_o),
    .gdram_req_valid_o          (gdram_req_valid),
    .gdram_req_we_o             (gdram_req_we),
    .gdram_req_addr_o           (gdram_req_addr),
    .gdram_req_wdata_o          (gdram_req_wdata),
    .gdram_resp_valid_i         (gdram_resp_valid_q),
    .gdram_resp_rdata_i         (gdram_resp_rdata_q),
    .c2c_tx_valid_o             (c2c_tx_valid_unused),
    .c2c_tx_flit_o              (c2c_tx_flit_unused),
    .c2c_rx_valid_i             (1'b0),
    .c2c_rx_flit_i              (128'd0),
    .c2c_err_inject_crc_i       (1'b0),
    .c2c_ack_valid_o            (c2c_ack_valid_unused),
    .c2c_ack_seq_o              (c2c_ack_seq_unused),
    .c2c_nack_valid_o           (c2c_nack_valid_unused),
    .c2c_nack_seq_o             (c2c_nack_seq_unused),
    .c2c_replay_trigger_i       (1'b0),
    .c2c_replay_seq_i           (5'd0),
    .err_inject_bank_i          (err_inject_bank_i),
    .err_inject_mask_i          (err_inject_mask_i),
    .chip_sec_err_o             (chip_sec_err_o),
    .chip_ded_err_o             (chip_ded_err_o),
    .chip_busy_o                (chip_busy),
    .total_retired_insts_o      (total_retired_insts_o),
    .total_active_mac_cycles_o  (active_mac_unused),
    .total_gated_saved_cycles_o (gated_saved_unused),
    .total_mac_ops_o            (total_mac_ops_o),
    .union_barrier_cnt_o        (union_bar_unused),
    .routed_flit_cnt_o          (routed_flit_unused),
    .c2c_crc_err_cnt_o          (c2c_crc_unused),
    .c2c_retransmit_cnt_o       (c2c_retrans_unused)
  );

  wire _unused_ok = &{1'b0, gdram_req_addr[31:GDRAM_AW+3], gdram_req_addr[2:0],
                      mpu_done_valid_unused, mpu_done_tag_unused,
                      c2c_tx_valid_unused, c2c_tx_flit_unused,
                      c2c_ack_valid_unused, c2c_ack_seq_unused,
                      c2c_nack_valid_unused, c2c_nack_seq_unused,
                      active_mac_unused, gated_saved_unused, union_bar_unused,
                      routed_flit_unused, c2c_crc_unused, c2c_retrans_unused};

endmodule : mlu_programmable_soc

/* verilator lint_off DECLFILENAME */
// =============================================================================
// 4-Chip Distributed Tensor-Parallel Programmable MLU System
// =============================================================================
module mlu_4chip_programmable_system #(
  parameter int unsigned IMEM_DEPTH     = 2048,
  parameter int unsigned GDRAM_WORDS    = 8192,
  parameter int unsigned WINDOW_DEPTH   = 4,
  parameter int unsigned TIMEOUT_CYCLES = 8,
  localparam int unsigned PC_W          = $clog2(IMEM_DEPTH),
  localparam int unsigned GDRAM_AW      = $clog2(GDRAM_WORDS)
) (
  input  logic                          clk_i,
  input  logic                          rst_ni,

  // Per-Chip Host MMIO Interfaces (4 chips)
  input  logic [3:0]                    mmio_valid_i,
  input  logic [3:0]                    mmio_we_i,
  input  logic [3:0][15:0]              mmio_addr_i,
  input  logic [3:0][31:0]              mmio_wdata_i,
  output logic [3:0][31:0]              mmio_rdata_o,
  output logic [3:0]                    irq_o,

  // Per-Chip Direct 128-bit IMEM Loaders
  input  logic [3:0]                    imem_load_we_i,
  input  logic [3:0][PC_W-1:0]          imem_load_addr_i,
  input  logic [3:0][127:0]             imem_load_wdata_i,

  // Per-Chip Direct GDRAM / HBM Host Access
  input  logic [3:0]                    host_gdram_we_i,
  input  logic [3:0][GDRAM_AW-1:0]      host_gdram_addr_i,
  input  logic [3:0][63:0]              host_gdram_wdata_i,
  output logic [3:0][63:0]              host_gdram_rdata_o,

  // Physical 4-Node PCS Ring Link Fault Injection (0->1->2->3->0)
  input  logic [3:0]                    link_up_i,
  input  logic [3:0]                    link_corrupt_i,
  input  logic [3:0]                    link_drop_ack_i,
  input  logic [3:0]                    link_reset_i,

  // System Status & Collective PCS Telemetry
  output logic [3:0]                    cp_busy_o,
  output logic [3:0]                    cp_halted_o,
  output logic [3:0]                    cp_exc_o,
  output logic [3:0][3:0]               exc_cause_o,
  output logic [3:0][31:0]              perf_cycles_o,
  output logic [3:0][31:0]              total_retired_insts_o,
  output logic [3:0][31:0]              total_mac_ops_o,
  output logic [31:0]                   coll_ops_completed_o,
  output logic [31:0]                   coll_pcs_flits_o,
  output logic [31:0]                   coll_pcs_retries_o,
  output logic [31:0]                   coll_pcs_crc_errs_o,
  output logic [31:0]                   coll_pcs_resets_o,
  output logic                          coll_fabric_fault_o
);

  function automatic logic [15:0] sat16_s34(input logic signed [33:0] v);
    if (v > 34'sd32767)       sat16_s34 = 16'h7FFF;
    else if (v < -34'sd32768) sat16_s34 = 16'h8000;
    else                      sat16_s34 = v[15:0];
  endfunction

  // Per-chip collective request & SRAM bridge ports
  logic [3:0]        coll_req_valid;
  logic [3:0][2:0]   coll_op;
  logic [3:0][1:0]   coll_rf;
  logic [3:0][2:0]   coll_root;
  logic [3:0][10:0]  coll_src, coll_dst;
  logic [3:0][15:0]  coll_len;
  logic [3:0][31:0]  coll_tag;
  logic [3:0]        coll_done_q;

  logic [3:0]        sram_valid, sram_we, sram_grant, sram_rvalid;
  logic [3:0][10:0]  sram_addr;
  logic [3:0][63:0]  sram_wdata, sram_rdata;

  // Real 4-node PCS collective fabric wires
  logic                    fab_valid_i, fab_ready_o, fab_fault;
  logic [3:0]              fab_valid_o, fab_ready_i;
  logic [3:0]              fab_tx, fab_rx, fab_retry, fab_dup, fab_crc, fab_pcs_rst;
  logic [3:0][7:0][31:0]   fab_data_q;
  logic [3:0][7:0][33:0]   fab_result_o, fab_res_q;

  assign coll_fabric_fault_o = fab_fault;

  typedef enum logic [2:0] {
    CB_IDLE       = 3'd0,
    CB_RD_SRAM    = 3'd1,
    CB_FAB_LAUNCH = 3'd2,
    CB_FAB_WAIT   = 3'd3,
    CB_WR_SRAM    = 3'd4,
    CB_BAR_WAIT   = 3'd5
  } cb_state_e;

  cb_state_e   cb_state_q;
  logic [2:0]  cb_op_q;
  logic [1:0]  cb_rf_q, cb_root_q;
  logic        cb_q88_mode_q;
  logic [10:0] cb_src_q, cb_dst_q;
  logic [12:0] cb_num_chunks_q, cb_chunk_q;
  logic [31:0] cb_tag_q;
  logic [2:0]  cb_widx_q;
  logic [3:0]  cb_sent_q, cb_got_q;
  logic [3:0]  bar_req_seen;

  wire [2:0]  words_per_chunk = cb_q88_mode_q ? 3'd2 : 3'd4;
  wire [10:0] chunk_word_off  = cb_q88_mode_q ? {cb_chunk_q[9:0], 1'b0} : {cb_chunk_q[8:0], 2'b00};

  // Detect barrier initiation from any rank
  always_comb begin
    bar_req_seen = 4'd0;
    for (int r = 0; r < 4; r++) begin
      bar_req_seen[r] = coll_req_valid[r] && (coll_op[r] == 3'd6);
    end
  end

  wire all_data_coll = (&coll_req_valid) && (coll_op[0] != 3'd6);

  // Combinational SRAM bridge drive
  always_comb begin
    for (int r = 0; r < 4; r++) begin
      sram_valid[r] = 1'b0;
      sram_we[r]    = 1'b0;
      sram_addr[r]  = 11'd0;
      sram_wdata[r] = 64'd0;
      if (cb_state_q == CB_RD_SRAM && !cb_sent_q[r]) begin
        sram_valid[r] = 1'b1;
        sram_we[r]    = 1'b0;
        sram_addr[r]  = cb_src_q + chunk_word_off + {8'd0, cb_widx_q};
      end else if (cb_state_q == CB_WR_SRAM && !cb_sent_q[r]) begin
        sram_valid[r] = 1'b1;
        sram_we[r]    = 1'b1;
        sram_addr[r]  = cb_dst_q + chunk_word_off + {8'd0, cb_widx_q};
        if (cb_q88_mode_q) begin
          sram_wdata[r] = {
            sat16_s34($signed(fab_res_q[r][{cb_widx_q[0], 2'd3}])),
            sat16_s34($signed(fab_res_q[r][{cb_widx_q[0], 2'd2}])),
            sat16_s34($signed(fab_res_q[r][{cb_widx_q[0], 2'd1}])),
            sat16_s34($signed(fab_res_q[r][{cb_widx_q[0], 2'd0}]))
          };
        end else begin
          sram_wdata[r] = {
            fab_res_q[r][{cb_widx_q[1:0], 1'b1}][31:0],
            fab_res_q[r][{cb_widx_q[1:0], 1'b0}][31:0]
          };
        end
      end
    end
  end

  assign fab_valid_i = ((cb_state_q == CB_FAB_LAUNCH) || (cb_state_q == CB_IDLE && (|bar_req_seen) && (coll_done_q == 4'd0))) && fab_ready_o;
  assign fab_ready_i = (cb_state_q == CB_FAB_WAIT || cb_state_q == CB_BAR_WAIT) ? fab_valid_o : 4'd0;

  wire [2:0]  fab_op_mux   = (cb_state_q == CB_IDLE && (|bar_req_seen) && (coll_done_q == 4'd0)) ? 3'd6 : cb_op_q;
  wire [1:0]  fab_rf_mux   = (cb_state_q == CB_IDLE && (|bar_req_seen) && (coll_done_q == 4'd0)) ? 2'd0 : cb_rf_q;
  wire [1:0]  fab_root_mux = (cb_state_q == CB_IDLE && (|bar_req_seen) && (coll_done_q == 4'd0)) ? 2'd0 : cb_root_q;
  wire [31:0] fab_tag_mux  = (cb_state_q == CB_IDLE && (|bar_req_seen) && (coll_done_q == 4'd0)) ? 32'hBA77_0000 : (cb_tag_q + {19'd0, cb_chunk_q});

  // Telemetry & Bridge FSM
  logic [3:0] rd_sent_nxt, rd_got_nxt, wr_sent_nxt;
  always_comb begin
    rd_sent_nxt = cb_sent_q | (sram_valid & ~sram_we & sram_grant);
    rd_got_nxt  = cb_got_q  | sram_rvalid;
    wr_sent_nxt = cb_sent_q | (sram_valid & sram_we & sram_grant);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cb_state_q           <= CB_IDLE;
      cb_op_q              <= 3'd0;
      cb_rf_q              <= 2'd0;
      cb_root_q            <= 2'd0;
      cb_q88_mode_q        <= 1'b0;
      cb_src_q             <= 11'd0;
      cb_dst_q             <= 11'd0;
      cb_num_chunks_q      <= 13'd1;
      cb_chunk_q           <= 13'd0;
      cb_tag_q             <= 32'd0;
      cb_widx_q            <= 3'd0;
      cb_sent_q            <= 4'd0;
      cb_got_q             <= 4'd0;
      coll_done_q          <= 4'd0;
      fab_data_q           <= '0;
      fab_res_q            <= '0;
      coll_ops_completed_o <= 32'd0;
      coll_pcs_flits_o     <= 32'd0;
      coll_pcs_retries_o   <= 32'd0;
      coll_pcs_crc_errs_o  <= 32'd0;
      coll_pcs_resets_o    <= 32'd0;
    end else begin
      coll_done_q <= 4'd0;

      // Accumulate real PCS link telemetry across all 4 links
      coll_pcs_flits_o    <= coll_pcs_flits_o    + {30'd0, fab_rx[0]}      + {30'd0, fab_rx[1]}      + {30'd0, fab_rx[2]}      + {30'd0, fab_rx[3]};
      coll_pcs_retries_o  <= coll_pcs_retries_o  + {30'd0, fab_retry[0]}   + {30'd0, fab_retry[1]}   + {30'd0, fab_retry[2]}   + {30'd0, fab_retry[3]};
      coll_pcs_crc_errs_o <= coll_pcs_crc_errs_o + {30'd0, fab_crc[0]}     + {30'd0, fab_crc[1]}     + {30'd0, fab_crc[2]}     + {30'd0, fab_crc[3]};
      coll_pcs_resets_o   <= coll_pcs_resets_o   + {30'd0, fab_pcs_rst[0]} + {30'd0, fab_pcs_rst[1]} + {30'd0, fab_pcs_rst[2]} + {30'd0, fab_pcs_rst[3]};

      case (cb_state_q)
        CB_IDLE: begin
          if ((|bar_req_seen) && (coll_done_q == 4'd0) && fab_ready_o) begin
            cb_op_q    <= 3'd6;
            cb_state_q <= CB_BAR_WAIT;
          end else if (all_data_coll && (coll_done_q == 4'd0)) begin
            cb_op_q         <= coll_op[0];
            cb_rf_q         <= coll_rf[0];
            cb_root_q       <= coll_root[0][1:0];
            cb_q88_mode_q   <= coll_root[0][2];
            cb_src_q        <= coll_src[0];
            cb_dst_q        <= coll_dst[0];
            cb_num_chunks_q <= (coll_len[0] <= 16'd8) ? 13'd1 : 13'((coll_len[0] + 16'd7) >> 3);
            cb_chunk_q      <= 13'd0;
            cb_tag_q        <= coll_tag[0];
            cb_widx_q       <= 3'd0;
            cb_sent_q       <= 4'd0;
            cb_got_q        <= 4'd0;
            cb_state_q      <= CB_RD_SRAM;
          end
        end

        CB_BAR_WAIT: begin
          for (int r = 0; r < 4; r++) begin
            if (fab_valid_o[r]) coll_done_q[r] <= 1'b1;
          end
          if (&(fab_valid_o | cb_got_q)) begin
            cb_got_q             <= 4'd0;
            coll_ops_completed_o <= coll_ops_completed_o + 32'd1;
            cb_state_q           <= CB_IDLE;
          end else begin
            cb_got_q <= cb_got_q | fab_valid_o;
          end
        end

        CB_RD_SRAM: begin
          cb_sent_q <= rd_sent_nxt;
          cb_got_q  <= rd_got_nxt;
          for (int r = 0; r < 4; r++) begin
            if (sram_rvalid[r]) begin
              if (cb_q88_mode_q) begin
                for (int k = 0; k < 4; k++) begin
                  fab_data_q[r][{cb_widx_q[0], k[1:0]}] <= {{16{sram_rdata[r][16*k + 15]}}, sram_rdata[r][16*k +: 16]};
                end
              end else begin
                fab_data_q[r][{cb_widx_q[1:0], 1'b0}] <= sram_rdata[r][31:0];
                fab_data_q[r][{cb_widx_q[1:0], 1'b1}] <= sram_rdata[r][63:32];
              end
            end
          end
          if (&rd_got_nxt) begin
            cb_sent_q <= 4'd0;
            cb_got_q  <= 4'd0;
            if (cb_widx_q + 3'd1 >= words_per_chunk) begin
              cb_widx_q  <= 3'd0;
              cb_state_q <= CB_FAB_LAUNCH;
            end else begin
              cb_widx_q <= cb_widx_q + 3'd1;
            end
          end
        end

        CB_FAB_LAUNCH: begin
          if (fab_ready_o) begin
            cb_got_q   <= 4'd0;
            cb_state_q <= CB_FAB_WAIT;
          end
        end

        CB_FAB_WAIT: begin
          for (int r = 0; r < 4; r++) begin
            if (fab_valid_o[r]) fab_res_q[r] <= fab_result_o[r];
          end
          if (&(cb_got_q | fab_valid_o)) begin
            cb_got_q   <= 4'd0;
            cb_sent_q  <= 4'd0;
            cb_widx_q  <= 3'd0;
            cb_state_q <= CB_WR_SRAM;
          end else begin
            cb_got_q <= cb_got_q | fab_valid_o;
          end
        end

        CB_WR_SRAM: begin
          cb_sent_q <= wr_sent_nxt;
          if (&wr_sent_nxt) begin
            cb_sent_q <= 4'd0;
            if (cb_widx_q + 3'd1 >= words_per_chunk) begin
              cb_widx_q <= 3'd0;
              if (cb_chunk_q + 13'd1 >= cb_num_chunks_q) begin
                coll_done_q          <= 4'hF;
                coll_ops_completed_o <= coll_ops_completed_o + 32'd1;
                cb_state_q           <= CB_IDLE;
              end else begin
                cb_chunk_q <= cb_chunk_q + 13'd1;
                cb_state_q <= CB_RD_SRAM;
              end
            end else begin
              cb_widx_q <= cb_widx_q + 3'd1;
            end
          end
        end

        default: cb_state_q <= CB_IDLE;
      endcase
    end
  end

  // Instantiate 4 Programmable MLU SoCs (Ranks 0..3)
  logic [3:0]        soc_sec_unused, soc_ded_unused;
  logic [3:0][31:0]  fab_tag_unused;
  logic [3:0][3:0]   fab_epoch_unused;

  for (genvar r = 0; r < 4; r++) begin : gen_chip
    mlu_programmable_soc #(
      .CHIP_CLUSTER_ID (4'(r)),
      .IMEM_DEPTH      (IMEM_DEPTH),
      .GDRAM_WORDS     (GDRAM_WORDS)
    ) u_soc (
      .clk_i                 (clk_i),
      .rst_ni                (rst_ni),
      .mmio_valid_i          (mmio_valid_i[r]),
      .mmio_we_i             (mmio_we_i[r]),
      .mmio_addr_i           (mmio_addr_i[r]),
      .mmio_wdata_i          (mmio_wdata_i[r]),
      .mmio_rdata_o          (mmio_rdata_o[r]),
      .irq_o                 (irq_o[r]),
      .imem_load_we_i        (imem_load_we_i[r]),
      .imem_load_addr_i      (imem_load_addr_i[r]),
      .imem_load_wdata_i     (imem_load_wdata_i[r]),
      .host_gdram_we_i       (host_gdram_we_i[r]),
      .host_gdram_addr_i     (host_gdram_addr_i[r]),
      .host_gdram_wdata_i    (host_gdram_wdata_i[r]),
      .host_gdram_rdata_o    (host_gdram_rdata_o[r]),
      .coll_req_valid_o      (coll_req_valid[r]),
      .coll_op_o             (coll_op[r]),
      .coll_red_func_o       (coll_rf[r]),
      .coll_root_o           (coll_root[r]),
      .coll_sram_src_o       (coll_src[r]),
      .coll_sram_dst_o       (coll_dst[r]),
      .coll_len_o            (coll_len[r]),
      .coll_tag_o            (coll_tag[r]),
      .coll_done_i           (coll_done_q[r]),
      .coll_fault_i          (fab_fault),
      .ext_sram_valid_i      (sram_valid[r]),
      .ext_sram_we_i         (sram_we[r]),
      .ext_sram_addr_i       (sram_addr[r]),
      .ext_sram_wdata_i      (sram_wdata[r]),
      .ext_sram_grant_o      (sram_grant[r]),
      .ext_sram_rdata_o      (sram_rdata[r]),
      .ext_sram_rvalid_o     (sram_rvalid[r]),
      .err_inject_bank_i     (3'd0),
      .err_inject_mask_i     (72'd0),
      .cp_busy_o             (cp_busy_o[r]),
      .cp_halted_o           (cp_halted_o[r]),
      .cp_exc_o              (cp_exc_o[r]),
      .exc_cause_o           (exc_cause_o[r]),
      .chip_sec_err_o        (soc_sec_unused[r]),
      .chip_ded_err_o        (soc_ded_unused[r]),
      .perf_cycles_o         (perf_cycles_o[r]),
      .total_retired_insts_o (total_retired_insts_o[r]),
      .total_mac_ops_o       (total_mac_ops_o[r])
    );
  end

  // Instantiate Real 4-Node Reliable PCS Collective Fabric
  mlu_collective_fabric #(
    .NUM_RANKS      (4),
    .NUM_ELEMS      (8),
    .WINDOW_DEPTH   (WINDOW_DEPTH),
    .TIMEOUT_CYCLES (TIMEOUT_CYCLES)
  ) u_fabric (
    .clk           (clk_i),
    .rst_n         (rst_ni),
    .valid_i       (fab_valid_i),
    .ready_o       (fab_ready_o),
    .coll_op_i     (fab_op_mux),
    .red_func_i    (fab_rf_mux),
    .root_i        (fab_root_mux),
    .tag_i         (fab_tag_mux),
    .rank_arrive_i (bar_req_seen),
    .data_i        (fab_data_q),
    .up_i          (link_up_i),
    .corrupt_i     (link_corrupt_i),
    .drop_ack_i    (link_drop_ack_i),
    .link_reset_i  (link_reset_i),
    .ready_i       (fab_ready_i),
    .valid_o       (fab_valid_o),
    .tag_o         (fab_tag_unused),
    .epoch_o       (fab_epoch_unused),
    .result_o      (fab_result_o),
    .tx_o          (fab_tx),
    .rx_o          (fab_rx),
    .retry_o       (fab_retry),
    .dup_o         (fab_dup),
    .crc_o         (fab_crc),
    .pcs_reset_o   (fab_pcs_rst),
    .fault_o       (fab_fault)
  );

  wire _unused_sys = &{1'b0, fab_tx, fab_dup, soc_sec_unused, soc_ded_unused,
                       fab_tag_unused, fab_epoch_unused};

endmodule : mlu_4chip_programmable_system
/* verilator lint_on DECLFILENAME */
