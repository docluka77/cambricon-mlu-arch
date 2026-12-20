// =============================================================================
// File: rtl/mlu_multidomain_soc_top.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Commercial 3-Clock-Domain Asynchronous SoC Top-Level:
//              - Domain 1 (host_clk_i): ARM IHI 0022E AXI4-Lite Host CSR/IMEM
//              - Domain 2 (core_clk_i): 1.0+ GHz Cambricon MTP Cluster + CP + ICG
//              - Domain 3 (hbm_clk_i):  ARM IHI 0022E AXI4 64-bit HBM2e/3e Master
//              All clock crossings use formally proven Gray-coded dual-clock
//              FIFOs (mlu_async_fifo_cdc) and 2-stage MTBF synchronizers
//              (mlu_cdc_sync), with per-domain DFT reset synchronizers.
// =============================================================================
`include "mlu_pkg.sv"

module mlu_multidomain_soc_top #(
  parameter logic [3:0]  CHIP_CLUSTER_ID = 4'd0,
  parameter int unsigned IMEM_DEPTH      = 2048,
  parameter int unsigned AXI_ID_W        = 4,
  parameter bit          ENABLE_ICG      = 1'b1,
  localparam int unsigned PC_W           = $clog2(IMEM_DEPTH)
) (
  // Three Independent Asynchronous Clock Domains + Shared Async Reset & DFT
  input  logic                  host_clk_i,
  input  logic                  core_clk_i,
  input  logic                  hbm_clk_i,
  input  logic                  arst_ni,
  input  logic                  dft_scan_mode_i,
  input  logic                  dft_test_en_i,

  // ---------------------------------------------------------------------------
  // Domain 1 (host_clk_i): AXI4-Lite Slave (Host CSR & IMEM Programming)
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
  // Domain 3 (hbm_clk_i): AXI4 Master (External HBM2e/HBM3e GDRAM Channel)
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

  // Optional Direct Core-Domain IMEM Fast-Load
  input  logic                  imem_load_we_i,
  input  logic [PC_W-1:0]       imem_load_addr_i,
  input  logic [127:0]          imem_load_wdata_i,

  // Synchronized Host-Domain Status & Interrupts
  output logic                  irq_host_o,
  output logic                  cp_busy_host_o,
  output logic                  cp_halted_host_o,
  output logic                  cp_exc_host_o,
  output logic                  chip_sec_err_host_o,
  output logic                  chip_ded_err_host_o,

  // Telemetry & CDC Integrity Counters
  output logic [31:0]           perf_cycles_o,
  output logic [31:0]           total_retired_insts_o,
  output logic [31:0]           total_mac_ops_o,
  output logic [31:0]           axi_wr_txns_o,
  output logic [31:0]           axi_rd_txns_o,
  output logic [31:0]           cdc_req_drops_o
);

  // ---------------------------------------------------------------------------
  // 1. Per-Domain DFT Reset Synchronizers (Async-Assert, Sync-Deassert)
  // ---------------------------------------------------------------------------
  logic host_rst_n, core_rst_n, hbm_rst_n;

  mlu_reset_sync #(.STAGES(2)) u_host_rst_sync (
    .clk_i(host_clk_i), .arst_ni(arst_ni), .scan_mode_i(dft_scan_mode_i), .rst_no(host_rst_n)
  );
  mlu_reset_sync #(.STAGES(2)) u_core_rst_sync (
    .clk_i(core_clk_i), .arst_ni(arst_ni), .scan_mode_i(dft_scan_mode_i), .rst_no(core_rst_n)
  );
  mlu_reset_sync #(.STAGES(2)) u_hbm_rst_sync (
    .clk_i(hbm_clk_i), .arst_ni(arst_ni), .scan_mode_i(dft_scan_mode_i), .rst_no(hbm_rst_n)
  );

  // ---------------------------------------------------------------------------
  // 2. Domain 1 (host_clk_i) <-> Domain 2 (core_clk_i): AXI4-Lite CDC Bridge
  // ---------------------------------------------------------------------------
  logic        h_aw_held_q, h_w_held_q;
  logic [15:0] h_aw_addr_q;
  logic [31:0] h_w_data_q;
  logic        h_req_inflight_q;
  logic        h_inflight_is_wr_q;
  logic        h_bvalid_q, h_rvalid_q;
  logic [31:0] h_rdata_q;

  logic        mmio_req_wvalid, mmio_req_wready, mmio_req_wfull_u;
  logic [48:0] mmio_req_wdata;
  logic        mmio_req_rvalid, mmio_req_rready, mmio_req_rempty_u;
  logic [48:0] mmio_req_rdata;

  logic        mmio_rsp_wvalid, mmio_rsp_wready, mmio_rsp_wfull_u;
  logic [31:0] mmio_rsp_wdata;
  logic        mmio_rsp_rvalid, mmio_rsp_rready, mmio_rsp_rempty_u;
  logic [31:0] mmio_rsp_rdata;

  wire h_aw_fire    = s_axil_awvalid_i && s_axil_awready_o;
  wire h_w_fire     = s_axil_wvalid_i  && s_axil_wready_o;
  wire h_ar_fire    = s_axil_arvalid_i && s_axil_arready_o;
  wire h_wr_ready   = (h_aw_held_q || h_aw_fire) && (h_w_held_q || h_w_fire) &&
                      !h_req_inflight_q && !h_bvalid_q && mmio_req_wready;

  assign s_axil_awready_o = host_rst_n && !h_aw_held_q && !h_req_inflight_q && !h_bvalid_q;
  assign s_axil_wready_o  = host_rst_n && !h_w_held_q  && !h_req_inflight_q && !h_bvalid_q;
  assign s_axil_bvalid_o  = h_bvalid_q;
  assign s_axil_bresp_o   = 2'b00;

  assign s_axil_arready_o = host_rst_n && !h_req_inflight_q && !h_rvalid_q &&
                            !h_wr_ready && mmio_req_wready;
  assign s_axil_rvalid_o  = h_rvalid_q;
  assign s_axil_rdata_o   = h_rdata_q;
  assign s_axil_rresp_o   = 2'b00;

  assign mmio_req_wvalid  = h_wr_ready || h_ar_fire;
  assign mmio_req_wdata   = {h_wr_ready,
                             h_wr_ready ? (h_aw_held_q ? h_aw_addr_q : s_axil_awaddr_i) : s_axil_araddr_i,
                             h_w_held_q ? h_w_data_q : s_axil_wdata_i};
  assign mmio_rsp_rready  = h_req_inflight_q;

  always_ff @(posedge host_clk_i or negedge host_rst_n) begin
    if (!host_rst_n) begin
      h_aw_held_q        <= 1'b0;
      h_w_held_q         <= 1'b0;
      h_aw_addr_q        <= 16'd0;
      h_w_data_q         <= 32'd0;
      h_req_inflight_q   <= 1'b0;
      h_inflight_is_wr_q <= 1'b0;
      h_bvalid_q         <= 1'b0;
      h_rvalid_q         <= 1'b0;
      h_rdata_q          <= 32'd0;
    end else begin
      if (h_bvalid_q && s_axil_bready_i) h_bvalid_q <= 1'b0;
      if (h_rvalid_q && s_axil_rready_i) h_rvalid_q <= 1'b0;

      if (h_wr_ready) begin
        h_aw_held_q        <= 1'b0;
        h_w_held_q         <= 1'b0;
        h_req_inflight_q   <= 1'b1;
        h_inflight_is_wr_q <= 1'b1;
      end else if (h_ar_fire) begin
        h_req_inflight_q   <= 1'b1;
        h_inflight_is_wr_q <= 1'b0;
      end else begin
        if (h_aw_fire) begin
          h_aw_held_q <= 1'b1;
          h_aw_addr_q <= s_axil_awaddr_i;
        end
        if (h_w_fire) begin
          h_w_held_q <= 1'b1;
          h_w_data_q <= s_axil_wdata_i;
        end
      end

      if (h_req_inflight_q && mmio_rsp_rvalid) begin
        h_req_inflight_q <= 1'b0;
        if (h_inflight_is_wr_q) begin
          h_bvalid_q <= 1'b1;
        end else begin
          h_rvalid_q <= 1'b1;
          h_rdata_q  <= mmio_rsp_rdata;
        end
      end
    end
  end

  mlu_async_fifo_cdc #(.DATA_W(49), .ADDR_W(3)) u_cdc_mmio_req (
    .wclk_i(host_clk_i), .wrst_ni(host_rst_n),
    .wvalid_i(mmio_req_wvalid), .wready_o(mmio_req_wready), .wdata_i(mmio_req_wdata), .wfull_o(mmio_req_wfull_u),
    .rclk_i(core_clk_i), .rrst_ni(core_rst_n),
    .rvalid_o(mmio_req_rvalid), .rready_i(mmio_req_rready), .rdata_o(mmio_req_rdata), .rempty_o(mmio_req_rempty_u)
  );

  mlu_async_fifo_cdc #(.DATA_W(32), .ADDR_W(3)) u_cdc_mmio_rsp (
    .wclk_i(core_clk_i), .wrst_ni(core_rst_n),
    .wvalid_i(mmio_rsp_wvalid), .wready_o(mmio_rsp_wready), .wdata_i(mmio_rsp_wdata), .wfull_o(mmio_rsp_wfull_u),
    .rclk_i(host_clk_i), .rrst_ni(host_rst_n),
    .rvalid_o(mmio_rsp_rvalid), .rready_i(mmio_rsp_rready), .rdata_o(mmio_rsp_rdata), .rempty_o(mmio_rsp_rempty_u)
  );

  // ---------------------------------------------------------------------------
  // 3. Domain 2 (core_clk_i): Glitch-Free ICG, Command Processor & mlu_chip_top
  // ---------------------------------------------------------------------------
  logic        core_gclk;
  logic        core_irq, core_cp_busy, core_cp_halted, core_cp_exc;
  logic [3:0]  core_exc_cause_u;
  logic        core_chip_busy, core_chip_sec, core_chip_ded;
  logic [31:0] core_mmio_rdata;

  logic        gdram_req_valid, gdram_req_we;
  logic [31:0] gdram_req_addr;
  logic [63:0] gdram_req_wdata;
  logic        gdram_req_wready, gdram_req_wfull_u;
  logic        gdram_rsp_rvalid, gdram_rsp_rempty_u;
  logic [63:0] gdram_rsp_rdata;

  wire core_clk_wake = !ENABLE_ICG || core_cp_busy || core_chip_busy ||
                       mmio_req_rvalid || gdram_rsp_rvalid || imem_load_we_i;

  mlu_icg_cell u_core_icg (
    .clk_i     (core_clk_i),
    .en_i      (core_clk_wake),
    .test_en_i (dft_test_en_i),
    .gclk_o    (core_gclk)
  );

  // Consume MMIO request from host_clk domain and push immediate ACK/rdata back
  assign mmio_req_rready = mmio_req_rvalid && mmio_rsp_wready;
  assign mmio_rsp_wvalid = mmio_req_rready;
  assign mmio_rsp_wdata  = core_mmio_rdata;

  // Track CDC request overflow (should remain 0 under normal backpressure)
  always_ff @(posedge core_clk_i or negedge core_rst_n) begin
    if (!core_rst_n) begin
      cdc_req_drops_o <= 32'd0;
    end else if (gdram_req_valid && !gdram_req_wready) begin
      cdc_req_drops_o <= cdc_req_drops_o + 32'd1;
    end
  end

  logic [3:0]        ipu_inst_valid, ipu_inst_ready;
  logic [3:0][127:0] ipu_inst;
  logic              mpu_cmd_valid, mpu_cmd_ready;
  logic [127:0]      mpu_cmd_inst;
  logic [3:0]        union_task_mask;
  logic              wram_ping_pong_sel;
  logic [63:0]       mfu_idx_offset;
  logic [7:0]        mfu_decomp_bitmap;
  logic [127:0]      vfu_cos_sin_lut;
  logic              coll_req_u;
  logic [2:0]        coll_op_u, coll_root_u;
  logic [1:0]        coll_rf_u;
  logic [10:0]       coll_src_u, coll_dst_u;
  logic [15:0]       coll_len_u;
  logic [31:0]       coll_tag_u;

  mlu_cmd_processor #(
    .IMEM_DEPTH   (IMEM_DEPTH),
    .CMDQ_DEPTH   (16),
    .WATCHDOG_LIM (500000)
  ) u_cmd_proc (
    .clk_i                (core_gclk),
    .rst_ni               (core_rst_n),
    .mmio_valid_i         (mmio_req_rready),
    .mmio_we_i            (mmio_req_rdata[48]),
    .mmio_addr_i          (mmio_req_rdata[47:32]),
    .mmio_wdata_i         (mmio_req_rdata[31:0]),
    .mmio_rdata_o         (core_mmio_rdata),
    .irq_o                (core_irq),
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
    .chip_busy_i          (core_chip_busy),
    .chip_ded_err_i       (core_chip_ded),
    .coll_req_valid_o     (coll_req_u),
    .coll_op_o            (coll_op_u),
    .coll_red_func_o      (coll_rf_u),
    .coll_root_o          (coll_root_u),
    .coll_sram_src_o      (coll_src_u),
    .coll_sram_dst_o      (coll_dst_u),
    .coll_len_o           (coll_len_u),
    .coll_tag_o           (coll_tag_u),
    .coll_done_i          (1'b0),
    .coll_fault_i         (1'b0),
    .cp_busy_o            (core_cp_busy),
    .cp_halted_o          (core_cp_halted),
    .cp_exc_o             (core_cp_exc),
    .exc_cause_o          (core_exc_cause_u),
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
    .clk_i                      (core_gclk),
    .rst_ni                     (core_rst_n),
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
    .gdram_resp_valid_i         (gdram_rsp_rvalid),
    .gdram_resp_rdata_i         (gdram_rsp_rdata),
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
    .chip_sec_err_o             (core_chip_sec),
    .chip_ded_err_o             (core_chip_ded),
    .chip_busy_o                (core_chip_busy),
    .total_retired_insts_o      (total_retired_insts_o),
    .total_active_mac_cycles_o  (amac_u),
    .total_gated_saved_cycles_o (gsav_u),
    .total_mac_ops_o            (total_mac_ops_o),
    .union_barrier_cnt_o        (ubar_u),
    .routed_flit_cnt_o          (rflit_u),
    .c2c_crc_err_cnt_o          (ccrc_u),
    .c2c_retransmit_cnt_o       (cret_u)
  );

  // Synchronize Core Status & Interrupt Flags into Host Clock Domain
  mlu_cdc_sync #(.WIDTH(6), .STAGES(2), .RST_VAL(6'd0)) u_sync_core2host (
    .dst_clk_i  (host_clk_i),
    .dst_rst_ni (host_rst_n),
    .src_data_i ({core_irq, core_cp_busy, core_cp_halted, core_cp_exc, core_chip_sec, core_chip_ded}),
    .dst_data_o ({irq_host_o, cp_busy_host_o, cp_halted_host_o, cp_exc_host_o, chip_sec_err_host_o, chip_ded_err_host_o})
  );

  // ---------------------------------------------------------------------------
  // 4. Domain 2 (core_clk_i) <-> Domain 3 (hbm_clk_i): HBM AXI4 CDC Bridge
  // ---------------------------------------------------------------------------
  logic        hbm_req_rvalid, hbm_req_rready, hbm_req_rempty_u;
  logic [96:0] hbm_req_rdata;
  logic        hbm_rsp_wvalid, hbm_rsp_wready, hbm_rsp_wfull_u;
  logic [63:0] hbm_rsp_wdata;

  mlu_async_fifo_cdc #(.DATA_W(97), .ADDR_W(4)) u_cdc_gdram_req (
    .wclk_i(core_clk_i), .wrst_ni(core_rst_n),
    .wvalid_i(gdram_req_valid), .wready_o(gdram_req_wready),
    .wdata_i({gdram_req_we, gdram_req_addr, gdram_req_wdata}), .wfull_o(gdram_req_wfull_u),
    .rclk_i(hbm_clk_i), .rrst_ni(hbm_rst_n),
    .rvalid_o(hbm_req_rvalid), .rready_i(hbm_req_rready),
    .rdata_o(hbm_req_rdata), .rempty_o(hbm_req_rempty_u)
  );

  mlu_async_fifo_cdc #(.DATA_W(64), .ADDR_W(4)) u_cdc_gdram_rsp (
    .wclk_i(hbm_clk_i), .wrst_ni(hbm_rst_n),
    .wvalid_i(hbm_rsp_wvalid), .wready_o(hbm_rsp_wready),
    .wdata_i(hbm_rsp_wdata), .wfull_o(hbm_rsp_wfull_u),
    .rclk_i(core_clk_i), .rrst_ni(core_rst_n),
    .rvalid_o(gdram_rsp_rvalid), .rready_i(1'b1),
    .rdata_o(gdram_rsp_rdata), .rempty_o(gdram_rsp_rempty_u)
  );

  // HBM-Domain AXI4 Master FSM (strictly ordered RAW-safe, ARM IHI 0022E compliant)
  logic        h_aw_active_q, h_w_active_q, h_ar_active_q;
  logic [31:0] h_axi_addr_q;
  logic [63:0] h_axi_wdata_q;
  logic [3:0]  h_b_pend_q;

  wire h_req_is_wr  = hbm_req_rdata[96];
  wire h_axi_idle   = !h_aw_active_q && !h_w_active_q && !h_ar_active_q;
  wire h_can_issue_wr = hbm_req_rvalid &&  h_req_is_wr && h_axi_idle && (h_b_pend_q < 4'd15);
  wire h_can_issue_rd = hbm_req_rvalid && !h_req_is_wr && h_axi_idle && (h_b_pend_q == 4'd0);
  assign hbm_req_rready = h_can_issue_wr || h_can_issue_rd;

  assign m_axi_awvalid_o = hbm_rst_n && h_aw_active_q;
  assign m_axi_awid_o    = '0;
  assign m_axi_awaddr_o  = h_axi_addr_q;
  assign m_axi_awlen_o   = 8'd0;
  assign m_axi_awsize_o  = 3'b011;
  assign m_axi_awburst_o = 2'b01;

  assign m_axi_wvalid_o  = hbm_rst_n && h_w_active_q;
  assign m_axi_wdata_o   = h_axi_wdata_q;
  assign m_axi_wstrb_o   = 8'hFF;
  assign m_axi_wlast_o   = 1'b1;
  assign m_axi_bready_o  = hbm_rst_n;

  assign m_axi_arvalid_o = hbm_rst_n && h_ar_active_q;
  assign m_axi_arid_o    = '0;
  assign m_axi_araddr_o  = h_axi_addr_q;
  assign m_axi_arlen_o   = 8'd0;
  assign m_axi_arsize_o  = 3'b011;
  assign m_axi_arburst_o = 2'b01;

  assign m_axi_rready_o  = hbm_rst_n && hbm_rsp_wready;
  assign hbm_rsp_wvalid  = m_axi_rvalid_i && m_axi_rready_o;
  assign hbm_rsp_wdata   = m_axi_rdata_i;

  wire h_b_hs = m_axi_bvalid_i && m_axi_bready_o;

  always_ff @(posedge hbm_clk_i or negedge hbm_rst_n) begin
    if (!hbm_rst_n) begin
      h_aw_active_q <= 1'b0;
      h_w_active_q  <= 1'b0;
      h_ar_active_q <= 1'b0;
      h_axi_addr_q  <= 32'd0;
      h_axi_wdata_q <= 64'd0;
      h_b_pend_q    <= 4'd0;
      axi_wr_txns_o <= 32'd0;
      axi_rd_txns_o <= 32'd0;
    end else begin
      if (h_aw_active_q && m_axi_awready_i) h_aw_active_q <= 1'b0;
      if (h_w_active_q  && m_axi_wready_i)  h_w_active_q  <= 1'b0;
      if (h_ar_active_q && m_axi_arready_i) h_ar_active_q <= 1'b0;

      if (h_can_issue_wr) begin
        h_aw_active_q <= 1'b1;
        h_w_active_q  <= 1'b1;
        h_axi_addr_q  <= hbm_req_rdata[95:64];
        h_axi_wdata_q <= hbm_req_rdata[63:0];
        axi_wr_txns_o <= axi_wr_txns_o + 32'd1;
      end else if (h_can_issue_rd) begin
        h_ar_active_q <= 1'b1;
        h_axi_addr_q  <= hbm_req_rdata[95:64];
      end

      h_b_pend_q <= h_b_pend_q + (h_can_issue_wr ? 4'd1 : 4'd0) - (h_b_hs ? 4'd1 : 4'd0);

      if (hbm_rsp_wvalid) begin
        axi_rd_txns_o <= axi_rd_txns_o + 32'd1;
      end
    end
  end

  wire _unused_ok = &{1'b0, s_axil_wstrb_i, m_axi_bid_i, m_axi_bresp_i, m_axi_rid_i,
                      m_axi_rresp_i, m_axi_rlast_i, core_exc_cause_u,
                      mmio_req_wfull_u, mmio_req_rempty_u, mmio_rsp_wfull_u, mmio_rsp_rempty_u,
                      gdram_req_wfull_u, gdram_rsp_rempty_u, hbm_req_rempty_u, hbm_rsp_wfull_u,
                      coll_req_u, coll_op_u, coll_root_u, coll_rf_u, coll_src_u, coll_dst_u,
                      coll_len_u, coll_tag_u, mpu_dv_u, mpu_dt_u, ext_gr_u, ext_rd_u, ext_rv_u,
                      c2c_tv_u, c2c_tf_u, c2c_av_u, c2c_as_u, c2c_nv_u, c2c_ns_u,
                      amac_u, gsav_u, ubar_u, rflit_u, ccrc_u, cret_u};

endmodule : mlu_multidomain_soc_top
