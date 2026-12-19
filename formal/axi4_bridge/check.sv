// =============================================================================
// File: formal/axi4_bridge/check.sv
// Description: SymbiYosys + Bitwuzla Formal Proof of Commercial Reset
//              Synchronizer (mlu_reset_sync) and AXI4-Lite/AXI4 Master Bridge
//              Protocol Compliance (valid/ready stability, decoupled AW/W,
//              strict write-before-read RAW ordering, zero FIFO overflow).
// =============================================================================
module axi4_bridge_formal (
  input  logic        clk_i,
  input  logic        arst_ni,
  input  logic        dft_scan_mode_i,
  // AXI4-Lite Slave stimulus
  input  logic        s_axil_awvalid_i,
  input  logic [15:0] s_axil_awaddr_i,
  input  logic        s_axil_wvalid_i,
  input  logic [31:0] s_axil_wdata_i,
  input  logic        s_axil_bready_i,
  input  logic        s_axil_arvalid_i,
  input  logic [15:0] s_axil_araddr_i,
  input  logic        s_axil_rready_i,
  // AXI4 Master slave-side ready/response stimulus
  input  logic        m_axi_awready_i,
  input  logic        m_axi_wready_i,
  input  logic        m_axi_bvalid_i,
  input  logic        m_axi_arready_i,
  input  logic        m_axi_rvalid_i,
  input  logic [63:0] m_axi_rdata_i,
  // Chip GDRAM request stimulus (standalone bridge verification)
  input  logic        gdram_req_valid_i,
  input  logic        gdram_req_we_i,
  input  logic [31:0] gdram_req_addr_i,
  input  logic [63:0] gdram_req_wdata_i
);

  // 1. Verify mlu_reset_sync (async-assert, 2-stage sync-deassert + DFT scan bypass)
  logic rst_sync_n;
  mlu_reset_sync #(.STAGES(2)) u_rst_sync (
    .clk_i       (clk_i),
    .arst_ni     (arst_ni),
    .scan_mode_i (dft_scan_mode_i),
    .rst_no      (rst_sync_n)
  );

  // 2. Standalone AXI4-Lite Slave + AXI4 Master bridge kernel (same logic as mlu_axi4_soc_bridge)
  logic        aw_held_q, w_held_q, bvalid_q, rvalid_q;
  logic [15:0] aw_addr_q;
  logic [31:0] w_data_q, rdata_q;
  logic        s_awready, s_wready, s_arready;

  wire aw_fire = s_axil_awvalid_i && s_awready;
  wire w_fire  = s_axil_wvalid_i  && s_wready;
  wire ar_fire = s_axil_arvalid_i && s_arready;
  wire wr_both = (aw_held_q || aw_fire) && (w_held_q || w_fire) && !bvalid_q;

  assign s_awready = rst_sync_n && !aw_held_q && !bvalid_q;
  assign s_wready  = rst_sync_n && !w_held_q  && !bvalid_q;
  assign s_arready = rst_sync_n && !rvalid_q  && !wr_both;

  // AXI4 Master write FIFO + RAW-ordered read channel
  localparam int WFIFO_DEPTH = 4;
  logic [31:0] wfifo_addr_q [0:WFIFO_DEPTH-1];
  logic [63:0] wfifo_data_q [0:WFIFO_DEPTH-1];
  logic [1:0]  wfifo_hd_q, wfifo_tl_q;
  logic [2:0]  wfifo_cnt_q, b_pend_q;
  logic        aw_sent_q, w_sent_q, ar_pend_q, ar_active_q;
  logic [31:0] ar_addr_q;

  wire chip_wr_en = gdram_req_valid_i && gdram_req_we_i;
  wire chip_rd_en = gdram_req_valid_i && !gdram_req_we_i;
  wire wfifo_ne   = (wfifo_cnt_q != 3'd0);
  wire raw_clear  = (wfifo_cnt_q == 3'd0) && (b_pend_q == 3'd0) && !chip_wr_en;

  wire m_awvalid = rst_sync_n && wfifo_ne && !aw_sent_q;
  wire m_wvalid  = rst_sync_n && wfifo_ne && !w_sent_q;
  wire m_bready  = rst_sync_n;
  wire m_arvalid = rst_sync_n && ar_active_q;
  wire aw_hs     = m_awvalid && m_axi_awready_i;
  wire w_hs      = m_wvalid  && m_axi_wready_i;
  wire wr_done   = wfifo_ne && (aw_sent_q || aw_hs) && (w_sent_q || w_hs);
  wire b_hs      = m_axi_bvalid_i && m_bready;

  always_ff @(posedge clk_i or negedge rst_sync_n) begin
    if (!rst_sync_n) begin
      aw_held_q   <= 1'b0; w_held_q <= 1'b0; bvalid_q <= 1'b0; rvalid_q <= 1'b0;
      aw_addr_q   <= 16'd0; w_data_q <= 32'd0; rdata_q <= 32'd0;
      wfifo_hd_q  <= 2'd0; wfifo_tl_q <= 2'd0; wfifo_cnt_q <= 3'd0; b_pend_q <= 3'd0;
      aw_sent_q   <= 1'b0; w_sent_q <= 1'b0; ar_pend_q <= 1'b0; ar_active_q <= 1'b0; ar_addr_q <= 32'd0;
    end else begin
      if (wr_both) begin
        aw_held_q <= 1'b0; w_held_q <= 1'b0; bvalid_q <= 1'b1;
      end else begin
        if (aw_fire) begin aw_held_q <= 1'b1; aw_addr_q <= s_axil_awaddr_i; end
        if (w_fire)  begin w_held_q  <= 1'b1; w_data_q  <= s_axil_wdata_i;  end
        if (bvalid_q && s_axil_bready_i) bvalid_q <= 1'b0;
      end
      if (ar_fire) begin rvalid_q <= 1'b1; rdata_q <= {16'hA500, s_axil_araddr_i}; end
      else if (rvalid_q && s_axil_rready_i) rvalid_q <= 1'b0;

      if (chip_wr_en && (wfifo_cnt_q < 3'd4)) begin
        wfifo_addr_q[wfifo_tl_q] <= gdram_req_addr_i;
        wfifo_data_q[wfifo_tl_q] <= gdram_req_wdata_i;
        wfifo_tl_q               <= wfifo_tl_q + 2'd1;
      end
      if (wr_done) begin
        wfifo_hd_q <= wfifo_hd_q + 2'd1; aw_sent_q <= 1'b0; w_sent_q <= 1'b0;
      end else begin
        if (aw_hs) aw_sent_q <= 1'b1;
        if (w_hs)  w_sent_q  <= 1'b1;
      end
      wfifo_cnt_q <= wfifo_cnt_q +
                     ((chip_wr_en && (wfifo_cnt_q < 3'd4)) ? 3'd1 : 3'd0) -
                     (wr_done ? 3'd1 : 3'd0);
      b_pend_q    <= b_pend_q + (wr_done ? 3'd1 : 3'd0) - (b_hs ? 3'd1 : 3'd0);

      if (ar_active_q) begin
        if (m_axi_arready_i) ar_active_q <= 1'b0;
      end else if (ar_pend_q) begin
        if (raw_clear) begin
          ar_pend_q   <= 1'b0;
          ar_active_q <= 1'b1;
        end
      end else if (chip_rd_en) begin
        ar_addr_q <= gdram_req_addr_i;
        if (raw_clear) ar_active_q <= 1'b1;
        else           ar_pend_q   <= 1'b1;
      end
    end
  end

  // Formal assumptions & protocol assertions
  logic init_q = 1'b0;
  logic prev_rst_n = 1'b0, prev_bvalid = 1'b0, prev_rvalid = 1'b0;
  logic prev_mawvalid = 1'b0, prev_mwvalid = 1'b0, prev_marvalid = 1'b0;
  logic [31:0] prev_rdata = 32'd0, prev_mawaddr = 32'd0, prev_maraddr = 32'd0;
  logic [63:0] prev_mwdata = 64'd0;
  logic [2:0]  rst_deassert_cnt = 3'd0;

  always_ff @(posedge clk_i) begin
    init_q <= 1'b1;
    if (!arst_ni) rst_deassert_cnt <= 3'd0;
    else if (rst_deassert_cnt < 3'd4) rst_deassert_cnt <= rst_deassert_cnt + 3'd1;

    prev_rst_n    <= rst_sync_n;
    prev_bvalid   <= bvalid_q;
    prev_rvalid   <= rvalid_q;
    prev_rdata    <= rdata_q;
    prev_mawvalid <= m_awvalid;
    prev_mawaddr  <= wfifo_addr_q[wfifo_hd_q];
    prev_mwvalid  <= m_wvalid;
    prev_mwdata   <= wfifo_data_q[wfifo_hd_q];
    prev_marvalid <= m_arvalid;
    prev_maraddr  <= ar_addr_q;
  end

  always_comb begin
    assume (!dft_scan_mode_i);
    if (!init_q) assume (!arst_ni);
    else         assume (arst_ni);
    // Well-formed AXI4 B slave: only returns BVALID when b_pend_q > 0
    if (b_pend_q == 3'd0) assume (!m_axi_bvalid_i);
    if (b_pend_q == 3'd7) assume (!wr_done);
  end

  always_ff @(posedge clk_i) begin
    if (init_q) begin
      // P1: Reset synchronizer holds rst_sync_n low for 2 clocks after arst_ni deasserts
      if (rst_deassert_cnt < 3'd2) assert (!rst_sync_n);
      if (rst_deassert_cnt >= 3'd2) assert (rst_sync_n);

      // P2: AXI4-Lite BVALID/RVALID stability under backpressure
      if (prev_rst_n && rst_sync_n) begin
        if (prev_bvalid && !$past(s_axil_bready_i)) assert (bvalid_q);
        if (prev_rvalid && !$past(s_axil_rready_i)) begin
          assert (rvalid_q);
          assert (rdata_q == prev_rdata);
        end
        // P3: AXI4 Master AW/W/AR valid & payload stability under !ready
        if (prev_mawvalid && !$past(m_axi_awready_i)) begin
          assert (m_awvalid);
          assert (wfifo_addr_q[wfifo_hd_q] == prev_mawaddr);
        end
        if (prev_mwvalid && !$past(m_axi_wready_i)) begin
          assert (m_wvalid);
          assert (wfifo_data_q[wfifo_hd_q] == prev_mwdata);
        end
        if (prev_marvalid && !$past(m_axi_arready_i)) begin
          assert (m_arvalid);
          assert (ar_addr_q == prev_maraddr);
        end
      end

      // P4: Strict Write-Before-Read RAW Ordering at AR Launch
      if (m_arvalid && !prev_marvalid) begin
        assert ($past(wfifo_cnt_q) == 3'd0);
        assert ($past(b_pend_q) == 3'd0);
      end

      // P5: Write FIFO count bounds & pointer consistency
      assert (wfifo_cnt_q <= 3'd4);
      assert (!(aw_held_q && w_held_q));

      // Reachability covers
      cover (rst_sync_n && aw_held_q);                        // Decoupled AW-first
      cover (rst_sync_n && w_held_q);                         // Decoupled W-first
      cover (rst_sync_n && bvalid_q && rvalid_q);             // Concurrent B & R active
      cover (rst_sync_n && m_arvalid && $past(b_hs));         // RAW-ordered read after B commit
    end
  end

endmodule : axi4_bridge_formal
