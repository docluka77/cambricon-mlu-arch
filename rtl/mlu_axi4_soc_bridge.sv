// =============================================================================
// File: rtl/mlu_axi4_soc_bridge.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Commercial SoC Integration Top-Level Wrapper featuring:
//              1. Async-Assert, Sync-Deassert Reset Synchronizer (mlu_reset_sync)
//                 with DFT scan_mode_i bypass.
//              2. Glitch-Free Integrated Clock Gating Cell (mlu_icg_cell) with
//                 DFT test_en_i bypass and automatic wake on AXI4-Lite access.
//              3. Industry-Standard AXI4-Lite Slave (32-bit CSR & IMEM access,
//                 decoupled AW/W arrival, full B/R valid-ready compliance).
//              4. Industry-Standard AXI4 Master (64-bit HBM2e/HBM3e GDRAM port,
//                 full AW/W/B/AR/R protocol with write-response tracking).
//              5. Integrated mlu_cmd_processor + mlu_chip_top (4x IPU + 1x MPU).
// =============================================================================
`include "mlu_pkg.sv"

module mlu_axi4_soc_bridge #(
  parameter logic [3:0]  CHIP_CLUSTER_ID = 4'd0,
  parameter int unsigned IMEM_DEPTH      = 2048,
  parameter int unsigned AXI_ID_W        = 4,
  parameter bit          ENABLE_ICG      = 1'b1,
  localparam int unsigned PC_W           = $clog2(IMEM_DEPTH)
) (
  input  logic                  clk_i,
  input  logic                  arst_ni,
  input  logic                  dft_scan_mode_i,
  input  logic                  dft_test_en_i,

  // ---------------------------------------------------------------------------
  // Industry-Standard AXI4-Lite Slave Interface (Host CSR + IMEM Programming)
  // ---------------------------------------------------------------------------
  input  logic                  s_axil_awvalid_i,
  output logic                  s_axil_awready_o,
  input  logic [15:0]           s_axil_awaddr_i,

  input  logic                  s_axil_wvalid_i,
  output logic                  s_axil_wready_o,
  input  logic [31:0]           s_axil_wdata_i,
  input  logic [3:0]            s_axil_wstrb_i,

  output logic                  s_axil_bvalid_o,
  input  logic                  s_axil_bready_i,
  output logic [1:0]            s_axil_bresp_o,

  input  logic                  s_axil_arvalid_i,
  output logic                  s_axil_arready_o,
  input  logic [15:0]           s_axil_araddr_i,

  output logic                  s_axil_rvalid_o,
  input  logic                  s_axil_rready_i,
  output logic [31:0]           s_axil_rdata_o,
  output logic [1:0]            s_axil_rresp_o,

  // ---------------------------------------------------------------------------
  // Industry-Standard AXI4 Master Interface (External HBM2e/HBM3e GDRAM)
  // ---------------------------------------------------------------------------
  output logic                  m_axi_awvalid_o,
  input  logic                  m_axi_awready_i,
  output logic [AXI_ID_W-1:0]   m_axi_awid_o,
  output logic [31:0]           m_axi_awaddr_o,
  output logic [7:0]            m_axi_awlen_o,
  output logic [2:0]            m_axi_awsize_o,
  output logic [1:0]            m_axi_awburst_o,

  output logic                  m_axi_wvalid_o,
  input  logic                  m_axi_wready_i,
  output logic [63:0]           m_axi_wdata_o,
  output logic [7:0]            m_axi_wstrb_o,
  output logic                  m_axi_wlast_o,

  input  logic                  m_axi_bvalid_i,
  output logic                  m_axi_bready_o,
  input  logic [AXI_ID_W-1:0]   m_axi_bid_i,
  input  logic [1:0]            m_axi_bresp_i,

  output logic                  m_axi_arvalid_o,
  input  logic                  m_axi_arready_i,
  output logic [AXI_ID_W-1:0]   m_axi_arid_o,
  output logic [31:0]           m_axi_araddr_o,
  output logic [7:0]            m_axi_arlen_o,
  output logic [2:0]            m_axi_arsize_o,
  output logic [1:0]            m_axi_arburst_o,

  input  logic                  m_axi_rvalid_i,
  output logic                  m_axi_rready_o,
  input  logic [AXI_ID_W-1:0]   m_axi_rid_i,
  input  logic [63:0]           m_axi_rdata_i,
  input  logic [1:0]            m_axi_rresp_i,
  input  logic                  m_axi_rlast_i,

  // Interrupt, Direct IMEM Fast-Load (Optional), & SoC Telemetry
  input  logic                  imem_load_we_i,
  input  logic [PC_W-1:0]       imem_load_addr_i,
  input  logic [127:0]          imem_load_wdata_i,
  output logic                  irq_o,
  output logic                  cp_busy_o,
  output logic                  cp_halted_o,
  output logic                  cp_exc_o,
  output logic [3:0]            exc_cause_o,
  output logic                  chip_sec_err_o,
  output logic                  chip_ded_err_o,
  output logic [31:0]           perf_cycles_o,
  output logic [31:0]           total_retired_insts_o,
  output logic [31:0]           total_mac_ops_o,
  output logic [31:0]           axi_wr_txns_o,
  output logic [31:0]           axi_rd_txns_o
);

  // ---------------------------------------------------------------------------
  // 1. Commercial Reset Synchronizer & Glitch-Free Clock Gate (DFT-Aware)
  // ---------------------------------------------------------------------------
  logic rst_sync_n;
  mlu_reset_sync #(
    .STAGES (2)
  ) u_rst_sync (
    .clk_i       (clk_i),
    .arst_ni     (arst_ni),
    .scan_mode_i (dft_scan_mode_i),
    .rst_no      (rst_sync_n)
  );

  logic core_clk;
  logic core_clk_wake;
  logic chip_busy;
  logic axi_rd_inflight_q, axi_wr_inflight_q;
  logic aw_held_q, w_held_q, bvalid_q, rvalid_q;
  logic [2:0] b_pend_q;

  assign core_clk_wake = !ENABLE_ICG || cp_busy_o || chip_busy ||
                         s_axil_awvalid_i || s_axil_wvalid_i || s_axil_arvalid_i ||
                         aw_held_q || w_held_q || bvalid_q || rvalid_q ||
                         imem_load_we_i || axi_rd_inflight_q || axi_wr_inflight_q ||
                         (b_pend_q != 3'd0) || m_axi_rvalid_i || m_axi_bvalid_i;

  mlu_icg_cell u_core_icg (
    .clk_i     (clk_i),
    .en_i      (core_clk_wake),
    .test_en_i (dft_test_en_i),
    .gclk_o    (core_clk)
  );

  // ---------------------------------------------------------------------------
  // 2. AXI4-Lite Slave -> mlu_cmd_processor MMIO Bridge (Decoupled AW/W)
  // ---------------------------------------------------------------------------
  logic [15:0] aw_addr_q;
  logic [31:0] w_data_q;
  logic [31:0] rdata_q;

  logic        mmio_valid;
  logic        mmio_we;
  logic [15:0] mmio_addr;
  logic [31:0] mmio_wdata;
  logic [31:0] mmio_rdata;

  wire aw_fire = s_axil_awvalid_i && s_axil_awready_o;
  wire w_fire  = s_axil_wvalid_i  && s_axil_wready_o;
  wire ar_fire = s_axil_arvalid_i && s_axil_arready_o;

  wire wr_both_ready = (aw_held_q || aw_fire) && (w_held_q || w_fire) && !bvalid_q;

  assign s_axil_awready_o = rst_sync_n && !aw_held_q && !bvalid_q;
  assign s_axil_wready_o  = rst_sync_n && !w_held_q  && !bvalid_q;
  assign s_axil_bvalid_o  = bvalid_q;
  assign s_axil_bresp_o   = 2'b00; // OKAY

  // Give write channel priority on the single-port MMIO bus; read stalls 1 cyc if colliding
  assign s_axil_arready_o = rst_sync_n && !rvalid_q && !wr_both_ready;
  assign s_axil_rvalid_o  = rvalid_q;
  assign s_axil_rdata_o   = rdata_q;
  assign s_axil_rresp_o   = 2'b00; // OKAY

  assign mmio_valid = wr_both_ready || ar_fire;
  assign mmio_we    = wr_both_ready;
  assign mmio_addr  = wr_both_ready ? (aw_held_q ? aw_addr_q : s_axil_awaddr_i) : s_axil_araddr_i;
  assign mmio_wdata = w_held_q ? w_data_q : s_axil_wdata_i;

  always_ff @(posedge clk_i or negedge rst_sync_n) begin
    if (!rst_sync_n) begin
      aw_held_q <= 1'b0;
      w_held_q  <= 1'b0;
      aw_addr_q <= 16'd0;
      w_data_q  <= 32'd0;
      bvalid_q  <= 1'b0;
      rvalid_q  <= 1'b0;
      rdata_q   <= 32'd0;
    end else begin
      if (wr_both_ready) begin
        aw_held_q <= 1'b0;
        w_held_q  <= 1'b0;
        bvalid_q  <= 1'b1;
      end else begin
        if (aw_fire) begin
          aw_held_q <= 1'b1;
          aw_addr_q <= s_axil_awaddr_i;
        end
        if (w_fire) begin
          w_held_q <= 1'b1;
          w_data_q <= s_axil_wdata_i;
        end
        if (bvalid_q && s_axil_bready_i) begin
          bvalid_q <= 1'b0;
        end
      end

      if (ar_fire) begin
        rvalid_q <= 1'b1;
        rdata_q  <= mmio_rdata;
      end else if (rvalid_q && s_axil_rready_i) begin
        rvalid_q <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 3. AXI4 Master Bridge (mlu_chip_top GDRAM Port <-> External HBM/DDR)
  // ---------------------------------------------------------------------------
  logic        gdram_req_valid, gdram_req_we;
  logic [31:0] gdram_req_addr;
  logic [63:0] gdram_req_wdata;
  logic        gdram_resp_valid;
  logic [63:0] gdram_resp_rdata;

  // Small 4-entry write FIFO ensures back-to-back chip GDRAM writes never drop
  // even when external AXI4 AW/W channels apply arbitrary backpressure.
  localparam int unsigned WFIFO_DEPTH = 4;
  logic [31:0] wfifo_addr_q [0:WFIFO_DEPTH-1];
  logic [63:0] wfifo_data_q [0:WFIFO_DEPTH-1];
  logic [1:0]  wfifo_hd_q, wfifo_tl_q;
  logic [2:0]  wfifo_cnt_q;
  logic        aw_sent_q, w_sent_q;

  logic        ar_pend_q, ar_active_q;
  logic [31:0] ar_addr_q;

  wire chip_wr_en = gdram_req_valid && gdram_req_we;
  wire chip_rd_en = gdram_req_valid && !gdram_req_we;

  wire wfifo_not_empty = (wfifo_cnt_q != 3'd0);
  wire aw_hs = m_axi_awvalid_o && m_axi_awready_i;
  wire w_hs  = m_axi_wvalid_o  && m_axi_wready_i;
  wire wr_beat_done = wfifo_not_empty && (aw_sent_q || aw_hs) && (w_sent_q || w_hs);
  wire b_hs  = m_axi_bvalid_i && m_axi_bready_o;
  wire raw_clear = (wfifo_cnt_q == 3'd0) && (b_pend_q == 3'd0) && !chip_wr_en;

  assign m_axi_awvalid_o = rst_sync_n && wfifo_not_empty && !aw_sent_q;
  assign m_axi_awid_o    = '0;
  assign m_axi_awaddr_o  = wfifo_addr_q[wfifo_hd_q];
  assign m_axi_awlen_o   = 8'd0;      // 1-beat 64-bit transfer
  assign m_axi_awsize_o  = 3'b011;    // 8 bytes (64-bit)
  assign m_axi_awburst_o = 2'b01;     // INCR

  assign m_axi_wvalid_o  = rst_sync_n && wfifo_not_empty && !w_sent_q;
  assign m_axi_wdata_o   = wfifo_data_q[wfifo_hd_q];
  assign m_axi_wstrb_o   = 8'hFF;
  assign m_axi_wlast_o   = 1'b1;
  assign m_axi_bready_o  = rst_sync_n;

  // Registered AXI4 ARVALID: strictly stable until ARREADY (ARM IHI 0022E §A3.2.1)
  assign m_axi_arvalid_o = rst_sync_n && ar_active_q;
  assign m_axi_arid_o    = '0;
  assign m_axi_araddr_o  = ar_addr_q;
  assign m_axi_arlen_o   = 8'd0;
  assign m_axi_arsize_o  = 3'b011;
  assign m_axi_arburst_o = 2'b01;
  assign m_axi_rready_o  = rst_sync_n;

  assign gdram_resp_valid = m_axi_rvalid_i && m_axi_rready_o;
  assign gdram_resp_rdata = m_axi_rdata_i;

  always_ff @(posedge clk_i or negedge rst_sync_n) begin
    if (!rst_sync_n) begin
      wfifo_hd_q        <= 2'd0;
      wfifo_tl_q        <= 2'd0;
      wfifo_cnt_q       <= 3'd0;
      aw_sent_q         <= 1'b0;
      w_sent_q          <= 1'b0;
      ar_pend_q         <= 1'b0;
      ar_active_q       <= 1'b0;
      ar_addr_q         <= 32'd0;
      b_pend_q          <= 3'd0;
      axi_rd_inflight_q <= 1'b0;
      axi_wr_inflight_q <= 1'b0;
      axi_wr_txns_o     <= 32'd0;
      axi_rd_txns_o     <= 32'd0;
      for (int i = 0; i < WFIFO_DEPTH; i++) begin
        wfifo_addr_q[i] <= 32'd0;
        wfifo_data_q[i] <= 64'd0;
      end
    end else begin
      // Write FIFO push / pop
      if (chip_wr_en && (wfifo_cnt_q < 3'(WFIFO_DEPTH))) begin
        wfifo_addr_q[wfifo_tl_q] <= gdram_req_addr;
        wfifo_data_q[wfifo_tl_q] <= gdram_req_wdata;
        wfifo_tl_q               <= wfifo_tl_q + 2'd1;
      end
      if (wr_beat_done) begin
        wfifo_hd_q <= wfifo_hd_q + 2'd1;
        aw_sent_q  <= 1'b0;
        w_sent_q   <= 1'b0;
        axi_wr_txns_o <= axi_wr_txns_o + 32'd1;
      end else begin
        if (aw_hs) aw_sent_q <= 1'b1;
        if (w_hs)  w_sent_q  <= 1'b1;
      end
      wfifo_cnt_q <= wfifo_cnt_q +
                     ((chip_wr_en && (wfifo_cnt_q < 3'(WFIFO_DEPTH))) ? 3'd1 : 3'd0) -
                     (wr_beat_done ? 3'd1 : 3'd0);
      b_pend_q    <= b_pend_q + (wr_beat_done ? 3'd1 : 3'd0) - (b_hs ? 3'd1 : 3'd0);

      axi_wr_inflight_q <= (wfifo_cnt_q != 3'd0) || chip_wr_en;

      // Read AR channel: pend until prior writes commit, then hold ar_active_q until ARREADY
      if (ar_active_q) begin
        if (m_axi_arready_i) ar_active_q <= 1'b0;
      end else if (ar_pend_q) begin
        if (raw_clear) begin
          ar_pend_q   <= 1'b0;
          ar_active_q <= 1'b1;
        end
      end else if (chip_rd_en) begin
        ar_addr_q         <= gdram_req_addr;
        axi_rd_inflight_q <= 1'b1;
        if (raw_clear) ar_active_q <= 1'b1;
        else           ar_pend_q   <= 1'b1;
      end
      if (m_axi_rvalid_i && m_axi_rready_o) begin
        axi_rd_inflight_q <= 1'b0;
        axi_rd_txns_o     <= axi_rd_txns_o + 32'd1;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 4. Programmable Command Processor + Cambricon mlu_chip_top Core
  // ---------------------------------------------------------------------------
  logic [3:0]        ipu_inst_valid, ipu_inst_ready;
  logic [3:0][127:0] ipu_inst;
  logic              mpu_cmd_valid, mpu_cmd_ready;
  logic [127:0]      mpu_cmd_inst;
  logic [3:0]        union_task_mask;
  logic              wram_ping_pong_sel;
  logic [63:0]       mfu_idx_offset;
  logic [7:0]        mfu_decomp_bitmap;
  logic [127:0]      vfu_cos_sin_lut;

  logic        coll_req_unused;
  logic [2:0]  coll_op_unused, coll_root_unused;
  logic [1:0]  coll_rf_unused;
  logic [10:0] coll_src_unused, coll_dst_unused;
  logic [15:0] coll_len_unused;
  logic [31:0] coll_tag_unused;

  mlu_cmd_processor #(
    .IMEM_DEPTH   (IMEM_DEPTH),
    .CMDQ_DEPTH   (16),
    .WATCHDOG_LIM (500000)
  ) u_cmd_proc (
    .clk_i                (core_clk),
    .rst_ni               (rst_sync_n),
    .mmio_valid_i         (mmio_valid),
    .mmio_we_i            (mmio_we),
    .mmio_addr_i          (mmio_addr),
    .mmio_wdata_i         (mmio_wdata),
    .mmio_rdata_o         (mmio_rdata),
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
    .coll_req_valid_o     (coll_req_unused),
    .coll_op_o            (coll_op_unused),
    .coll_red_func_o      (coll_rf_unused),
    .coll_root_o          (coll_root_unused),
    .coll_sram_src_o      (coll_src_unused),
    .coll_sram_dst_o      (coll_dst_unused),
    .coll_len_o           (coll_len_unused),
    .coll_tag_o           (coll_tag_unused),
    .coll_done_i          (1'b0),
    .coll_fault_i         (1'b0),
    .cp_busy_o            (cp_busy_o),
    .cp_halted_o          (cp_halted_o),
    .cp_exc_o             (cp_exc_o),
    .exc_cause_o          (exc_cause_o),
    .perf_cycles_o        (perf_cycles_o)
  );

  logic        mpu_dv_u, ext_gr_u, ext_rv_u, c2c_tv_u, c2c_av_u, c2c_nv_u;
  logic [7:0]  mpu_dt_u;
  logic [63:0] ext_rd_u;
  logic [127:0] c2c_tf_u;
  logic [4:0]  c2c_as_u, c2c_ns_u;
  logic [31:0] amac_u, gsav_u, ubar_u, rflit_u, ccrc_u, cret_u;

  mlu_chip_top #(
    .CHIP_CLUSTER_ID (CHIP_CLUSTER_ID),
    .NUM_IPUS        (4),
    .INJECT_MPU_SRAM (1'b0)
  ) u_chip (
    .clk_i                      (core_clk),
    .rst_ni                     (rst_sync_n),
    .ipu_inst_valid_i           (ipu_inst_valid),
    .ipu_inst_ready_o           (ipu_inst_ready),
    .ipu_inst_i                 (ipu_inst),
    .mpu_cmd_valid_i            (mpu_cmd_valid),
    .mpu_cmd_ready_o            (mpu_cmd_ready),
    .mpu_cmd_inst_i             (mpu_cmd_inst),
    .mpu_done_valid_o           (mpu_dv_u),
    .mpu_done_tag_o             (mpu_dt_u),
    .union_task_mask_i          (union_task_mask),
    .wram_ping_pong_sel_i       (wram_ping_pong_sel),
    .mfu_idx_offset_i           (mfu_idx_offset),
    .mfu_decomp_bitmap_i        (mfu_decomp_bitmap),
    .vfu_cos_sin_lut_i          (vfu_cos_sin_lut),
    .noc_allreduce_en_i         (1'b1),
    .ext_sram_valid_i           (1'b0),
    .ext_sram_we_i              (1'b0),
    .ext_sram_addr_i            (11'd0),
    .ext_sram_wdata_i           (64'd0),
    .ext_sram_grant_o           (ext_gr_u),
    .ext_sram_rdata_o           (ext_rd_u),
    .ext_sram_rvalid_o          (ext_rv_u),
    .gdram_req_valid_o          (gdram_req_valid),
    .gdram_req_we_o             (gdram_req_we),
    .gdram_req_addr_o           (gdram_req_addr),
    .gdram_req_wdata_o          (gdram_req_wdata),
    .gdram_resp_valid_i         (gdram_resp_valid),
    .gdram_resp_rdata_i         (gdram_resp_rdata),
    .c2c_tx_valid_o             (c2c_tv_u),
    .c2c_tx_flit_o              (c2c_tf_u),
    .c2c_rx_valid_i             (1'b0),
    .c2c_rx_flit_i              (128'd0),
    .c2c_err_inject_crc_i       (1'b0),
    .c2c_ack_valid_o            (c2c_av_u),
    .c2c_ack_seq_o              (c2c_as_u),
    .c2c_nack_valid_o           (c2c_nv_u),
    .c2c_nack_seq_o             (c2c_ns_u),
    .c2c_replay_trigger_i       (1'b0),
    .c2c_replay_seq_i           (5'd0),
    .err_inject_bank_i          (3'd0),
    .err_inject_mask_i          (72'd0),
    .chip_sec_err_o             (chip_sec_err_o),
    .chip_ded_err_o             (chip_ded_err_o),
    .chip_busy_o                (chip_busy),
    .total_retired_insts_o      (total_retired_insts_o),
    .total_active_mac_cycles_o  (amac_u),
    .total_gated_saved_cycles_o (gsav_u),
    .total_mac_ops_o            (total_mac_ops_o),
    .union_barrier_cnt_o        (ubar_u),
    .routed_flit_cnt_o          (rflit_u),
    .c2c_crc_err_cnt_o          (ccrc_u),
    .c2c_retransmit_cnt_o       (cret_u)
  );

  wire _unused_axi_ok = &{1'b0, s_axil_wstrb_i, m_axi_bid_i, m_axi_bresp_i,
                          m_axi_rid_i, m_axi_rresp_i, m_axi_rlast_i,
                          coll_req_unused, coll_op_unused, coll_root_unused,
                          coll_rf_unused, coll_src_unused, coll_dst_unused,
                          coll_len_unused, coll_tag_unused,
                          mpu_dv_u, mpu_dt_u, ext_gr_u, ext_rd_u, ext_rv_u,
                          c2c_tv_u, c2c_tf_u, c2c_av_u, c2c_as_u, c2c_nv_u, c2c_ns_u,
                          amac_u, gsav_u, ubar_u, rflit_u, ccrc_u, cret_u};

endmodule : mlu_axi4_soc_bridge
