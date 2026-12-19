`timescale 1ns/1ps
`include "uvm_macros.svh"

module tb_axi4_commercial_soc;
  import uvm_pkg::*;
  import mlu_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic arst_n = 1'b0;
  logic awvalid, awready, wvalid, wready, bvalid, bready;
  logic [15:0] awaddr, araddr;
  logic [31:0] wdata, rdata;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic arvalid, arready, rvalid, rready;

  // AXI4 Master (external HBM/GDRAM memory slave)
  logic        m_awvalid, m_awready, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready;
  logic [3:0]  m_awid, m_bid, m_arid, m_rid;
  logic [31:0] m_awaddr, m_araddr;
  logic [7:0]  m_awlen, m_arlen, m_wstrb;
  logic [2:0]  m_awsize, m_arsize;
  logic [1:0]  m_awburst, m_arburst, m_bresp, m_rresp;
  logic [63:0] m_wdata, m_rdata;
  logic        m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;

  logic        irq, cp_busy, cp_halted, cp_exc, sec_err, ded_err;
  logic [3:0]  exc_cause;
  logic [31:0] perf_cycles, retired_insts, mac_ops, axi_wr_txns, axi_rd_txns;

  // Behavioral AXI4 HBM Slave with optional variable backpressure & read latency
  logic [63:0] hbm_mem [0:1023];
  int bp_mode = 0;
  int cyc_cnt;
  logic [31:0] slv_awaddr_q, slv_araddr_q;
  logic        slv_aw_have_q, slv_w_have_q;
  logic [63:0] slv_wdata_q;
  logic [2:0]  slv_rd_delay_q;
  logic        slv_rd_pend_q;

  always @(posedge clk or negedge arst_n) begin
    if (!arst_n) begin
      cyc_cnt        <= 0;
      slv_aw_have_q  <= 1'b0;
      slv_w_have_q   <= 1'b0;
      m_bvalid       <= 1'b0;
      m_bresp        <= 2'b00;
      m_bid          <= 4'd0;
      slv_rd_pend_q  <= 1'b0;
      slv_rd_delay_q <= 3'd0;
      m_rvalid       <= 1'b0;
      m_rdata        <= 64'd0;
      m_rresp        <= 2'b00;
      m_rid          <= 4'd0;
      m_rlast        <= 1'b0;
    end else begin
      cyc_cnt <= cyc_cnt + 1;
      // AXI4 Write Slave
      if (m_bvalid && m_bready) m_bvalid <= 1'b0;
      if (m_awvalid && m_awready) begin
        slv_aw_have_q <= 1'b1;
        slv_awaddr_q  <= m_awaddr;
      end
      if (m_wvalid && m_wready) begin
        slv_w_have_q <= 1'b1;
        slv_wdata_q  <= m_wdata;
      end
      if ((slv_aw_have_q || (m_awvalid && m_awready)) &&
          (slv_w_have_q  || (m_wvalid  && m_wready))  && !m_bvalid) begin
        logic [31:0] wa;
        logic [63:0] wd;
        wa = slv_aw_have_q ? slv_awaddr_q : m_awaddr;
        wd = slv_w_have_q  ? slv_wdata_q  : m_wdata;
        hbm_mem[wa[12:3]] <= wd;
        slv_aw_have_q     <= 1'b0;
        slv_w_have_q      <= 1'b0;
        m_bvalid          <= 1'b1;
        m_bid             <= m_awid;
        m_bresp           <= 2'b00;
      end

      // AXI4 Read Slave (1-cycle or 3-cycle latency under backpressure)
      if (m_rvalid && m_rready) begin
        m_rvalid <= 1'b0;
        m_rlast  <= 1'b0;
      end
      if (m_arvalid && m_arready) begin
        slv_rd_pend_q  <= 1'b1;
        slv_araddr_q   <= m_araddr;
        slv_rd_delay_q <= bp_mode ? 3'd2 : 3'd0;
        m_rid          <= m_arid;
      end else if (slv_rd_pend_q) begin
        if (slv_rd_delay_q == 3'd0) begin
          slv_rd_pend_q <= 1'b0;
          m_rvalid      <= 1'b1;
          m_rlast       <= 1'b1;
          m_rdata       <= hbm_mem[slv_araddr_q[12:3]];
          m_rresp       <= 2'b00;
        end else begin
          slv_rd_delay_q <= slv_rd_delay_q - 3'd1;
        end
      end
    end
  end

  assign m_awready = !slv_aw_have_q && !m_bvalid && (!bp_mode || ((cyc_cnt % 3) != 0));
  assign m_wready  = !slv_w_have_q  && !m_bvalid && (!bp_mode || ((cyc_cnt % 3) != 1));
  assign m_arready = !slv_rd_pend_q && !m_rvalid && (!bp_mode || ((cyc_cnt % 2) == 0));

  mlu_axi4_soc_bridge #(
    .CHIP_CLUSTER_ID (4'd0),
    .IMEM_DEPTH      (256),
    .AXI_ID_W        (4),
    .ENABLE_ICG      (1'b1)
  ) dut (
    .clk_i                 (clk),
    .arst_ni               (arst_n),
    .dft_scan_mode_i       (1'b0),
    .dft_test_en_i         (1'b0),
    .s_axil_awvalid_i      (awvalid),
    .s_axil_awready_o      (awready),
    .s_axil_awaddr_i       (awaddr),
    .s_axil_wvalid_i       (wvalid),
    .s_axil_wready_o       (wready),
    .s_axil_wdata_i        (wdata),
    .s_axil_wstrb_i        (wstrb),
    .s_axil_bvalid_o       (bvalid),
    .s_axil_bready_i       (bready),
    .s_axil_bresp_o        (bresp),
    .s_axil_arvalid_i      (arvalid),
    .s_axil_arready_o      (arready),
    .s_axil_araddr_i       (araddr),
    .s_axil_rvalid_o       (rvalid),
    .s_axil_rready_i       (rready),
    .s_axil_rdata_o        (rdata),
    .s_axil_rresp_o        (rresp),
    .m_axi_awvalid_o       (m_awvalid),
    .m_axi_awready_i       (m_awready),
    .m_axi_awid_o          (m_awid),
    .m_axi_awaddr_o        (m_awaddr),
    .m_axi_awlen_o         (m_awlen),
    .m_axi_awsize_o        (m_awsize),
    .m_axi_awburst_o       (m_awburst),
    .m_axi_wvalid_o        (m_wvalid),
    .m_axi_wready_i        (m_wready),
    .m_axi_wdata_o         (m_wdata),
    .m_axi_wstrb_o         (m_wstrb),
    .m_axi_wlast_o         (m_wlast),
    .m_axi_bvalid_i        (m_bvalid),
    .m_axi_bready_o        (m_bready),
    .m_axi_bid_i           (m_bid),
    .m_axi_bresp_i         (m_bresp),
    .m_axi_arvalid_o       (m_arvalid),
    .m_axi_arready_i       (m_arready),
    .m_axi_arid_o          (m_arid),
    .m_axi_araddr_o        (m_araddr),
    .m_axi_arlen_o         (m_arlen),
    .m_axi_arsize_o        (m_arsize),
    .m_axi_arburst_o       (m_arburst),
    .m_axi_rvalid_i        (m_rvalid),
    .m_axi_rready_o        (m_rready),
    .m_axi_rid_i           (m_rid),
    .m_axi_rdata_i         (m_rdata),
    .m_axi_rresp_i         (m_rresp),
    .m_axi_rlast_i         (m_rlast),
    .imem_load_we_i        (1'b0),
    .imem_load_addr_i      (8'd0),
    .imem_load_wdata_i     (128'd0),
    .irq_o                 (irq),
    .cp_busy_o             (cp_busy),
    .cp_halted_o           (cp_halted),
    .cp_exc_o              (cp_exc),
    .exc_cause_o           (exc_cause),
    .chip_sec_err_o        (sec_err),
    .chip_ded_err_o        (ded_err),
    .perf_cycles_o         (perf_cycles),
    .total_retired_insts_o (retired_insts),
    .total_mac_ops_o       (mac_ops),
    .axi_wr_txns_o         (axi_wr_txns),
    .axi_rd_txns_o         (axi_rd_txns)
  );

  // Track Dual-DMA true concurrency inside IPU0!
  int dual_dma_overlap_cycles;
  always_ff @(posedge clk or negedge arst_n) begin
    if (!arst_n) begin
      dual_dma_overlap_cycles <= 0;
    end else if (dut.u_chip.u_mtp_cluster.gen_ipu_cores[0].u_ipu_core.io_dma_busy &&
                 dut.u_chip.u_mtp_cluster.gen_ipu_cores[0].u_ipu_core.move_dma_busy) begin
      dual_dma_overlap_cycles <= dual_dma_overlap_cycles + 1;
    end
  end

  task automatic axil_write(input logic [15:0] addr, input logic [31:0] data, input bit w_first);
    @(negedge clk);
    wstrb = 4'hF;
    bready = 1'b1;
    if (w_first) begin
      wvalid = 1'b1; wdata = data; awvalid = 1'b0;
      do @(posedge clk); while (!wready);
      @(negedge clk); wvalid = 1'b0;
      awvalid = 1'b1; awaddr = addr;
      do @(posedge clk); while (!awready);
      @(negedge clk); awvalid = 1'b0;
    end else begin
      awvalid = 1'b1; awaddr = addr; wvalid = 1'b1; wdata = data;
      do @(posedge clk); while (!awready || !wready);
      @(negedge clk); awvalid = 1'b0; wvalid = 1'b0;
    end
    while (!bvalid) @(posedge clk);
    if (bresp !== 2'b00) `uvm_error("AXIL", "Non-OKAY BRESP")
    @(negedge clk);
  endtask

  task automatic axil_read(input logic [15:0] addr, output logic [31:0] data);
    @(negedge clk);
    arvalid = 1'b1; araddr = addr; rready = 1'b1;
    do @(posedge clk); while (!arready);
    @(negedge clk); arvalid = 1'b0;
    while (!rvalid) @(posedge clk);
    data = rdata;
    if (rresp !== 2'b00) `uvm_error("AXIL", "Non-OKAY RRESP")
    @(negedge clk);
  endtask

  task automatic axil_load_inst(input int pc, input logic [127:0] inst);
    for (int w = 0; w < 4; w++) begin
      axil_write(16'h4000 + 16'(pc * 16 + w * 4), inst[w*32 +: 32], (w == 1));
    end
  endtask

  function automatic logic [127:0] mk_inst(
    mlu_opcode_e op, mlu_engine_e eng, mlu_prec_e prec,
    mlu_mem_space_e src_sp, mlu_mem_space_e dst_sp,
    logic [3:0] dep, logic [7:0] tag,
    logic [31:0] dst_a, logic [31:0] src0_a, logic [15:0] src1_s, logic [15:0] len
  );
    mlu_inst_t t = '0;
    t.opcode = op; t.engine = eng; t.prec = prec;
    t.src_space = src_sp; t.dst_space = dst_sp;
    t.dep_mask = dep; t.tag_id = tag;
    t.dst_addr = dst_a; t.src0_addr = src0_a;
    t.src1_or_strd = src1_s; t.len_or_dims = len;
    return t;
  endfunction

  class axi4_commercial_test extends uvm_test;
    `uvm_component_utils(axi4_commercial_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    task run_phase(uvm_phase phase);
      logic [31:0] rd_val;
      logic [63:0] got_res;
      logic [31:0] exp_dot;
      int corrupt_exp = 0;
      phase.raise_objection(this);
      void'($value$plusargs("BACKPRESSURE=%d", bp_mode));
      void'($value$plusargs("CORRUPT_EXP=%d", corrupt_exp));

      // Initialize AXI4-Lite & HBM memory
      awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
      awaddr = 0; araddr = 0; wdata = 0; wstrb = 4'hF;
      for (int i = 0; i < 1024; i++) hbm_mem[i] = 64'd0;

      // Activation vector (32 x INT8 = 4 x 64b words) at GDRAM byte 0x0000: all = 3
      for (int b = 0; b < 4; b++) hbm_mem[b] = 64'h0303_0303_0303_0303;
      // Weight vector (32 x INT8 = 4 x 64b words) at GDRAM byte 0x0100: all = 4
      // Dot product = 32 * 3 * 4 = 384 (0x180)
      for (int b = 0; b < 4; b++) hbm_mem[32 + b] = 64'h0404_0404_0404_0404;
      // Extra payload at GDRAM byte 0x0200 for concurrent IO-DMA vs Move-DMA test (8 beats)
      for (int b = 0; b < 8; b++) hbm_mem[64 + b] = 64'hCAFE_0000_0000_0000 | 64'(b + 1);

      arst_n = 1'b0;
      repeat (4) @(negedge clk);
      arst_n = 1'b1;
      repeat (4) @(negedge clk); // Wait for 2-stage mlu_reset_sync deassert

      // Program IMEM via AXI4-Lite (testing decoupled AW/W & W-before-AW!):
      // PC 0: IO-DMA GDRAM[0x0000] -> NRAM row 1 (byte 64, 4 beats)
      axil_load_inst(0, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'd0, 8'd1, 32'd64, 32'd0, 16'd0, 16'd4));
      // PC 1: IO-DMA GDRAM[0x0100] -> WRAM bank 0..3 (4x 1-beat or 4 beats into SRAM then Move-DMA!)
      axil_load_inst(1, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_GDRAM, MEM_SPACE_SRAM, 4'd0, 8'd2, 32'd0, 32'h0100, 16'd0, 16'd4));
      // PC 2: Sync IPU before concurrent IO-DMA + Move-DMA overlap phase
      axil_load_inst(2, mk_inst(OP_SYNC_IPU, ENG_ICU_CTRL, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd3, 32'd0, 32'd0, 16'd0, 16'd0));
      // PC 3: Move-DMA SRAM[0..3] -> NRAM row 2 (byte 128, 4 beats) — adjacent 64B row to row 1!
      axil_load_inst(3, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM, MEM_SPACE_NRAM, 4'd0, 8'd4, 32'd128, 32'd0, 16'd0, 16'd4));
      // PC 4: CONCURRENT IO-DMA GDRAM[0x0200] -> NRAM row 4 (byte 256, 8 beats) — runs SIMULTANEOUSLY with PC 3 Move-DMA!
      axil_load_inst(4, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'd0, 8'd5, 32'd256, 32'h0200, 16'd0, 16'd8));
      // PC 5: Sync IPU
      axil_load_inst(5, mk_inst(OP_SYNC_IPU, ENG_ICU_CTRL, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd6, 32'd0, 32'd0, 16'd0, 16'd0));
      // PC 6..9: Move-DMA weights SRAM[0..3] -> WRAM banks 0..3 (row 0)
      axil_load_inst(6, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM, MEM_SPACE_WRAM, 4'd0, 8'd7,  32'd0,    32'd0,  16'd0, 16'd1));
      axil_load_inst(7, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM, MEM_SPACE_WRAM, 4'd0, 8'd8,  32'd1024, 32'd8,  16'd0, 16'd1));
      axil_load_inst(8, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM, MEM_SPACE_WRAM, 4'd0, 8'd9,  32'd2048, 32'd16, 16'd0, 16'd1));
      axil_load_inst(9, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM, MEM_SPACE_WRAM, 4'd0, 8'd10, 32'd3072, 32'd24, 16'd0, 16'd1));
      // PC 10: SET_CFG wram_ping_pong_sel = 1
      axil_load_inst(10, mk_inst(OP_SET_CFG, ENG_ICU_CTRL, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd11, 32'd0, 32'd1, 16'd0, 16'd0));
      // PC 11: Pipelined Shared-Array TFU GEMM_TILE: NRAM row 1 x WRAM row 0 -> NRAM row 3 (byte 192), 1x1 beat
      axil_load_inst(11, mk_inst(OP_BANG_GEMM_TILE, ENG_TFU_MAT, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd12, 32'd192, 32'd64, 16'd0, 16'h0101));
      // PC 12: IO-DMA NRAM row 3 (byte 192) -> GDRAM[0x0400] (1 beat)
      axil_load_inst(12, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_GDRAM, 4'b0001, 8'd13, 32'h0400, 32'd192, 16'd0, 16'd1));
      // PC 13: IO-DMA NRAM row 4 (byte 256) -> GDRAM[0x0408] (verify concurrent DMA payload!)
      axil_load_inst(13, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_GDRAM, 4'd0, 8'd14, 32'h0408, 32'd256, 16'd0, 16'd1));
      // PC 14: HALT
      axil_load_inst(14, mk_inst(OP_HALT, ENG_ICU_CTRL, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd15, 32'd0, 32'd0, 16'd0, 16'd0));

      // Ring CMDQ doorbell via AXI4-Lite (base_pc=0, limit=15)
      axil_write(16'h000C, {16'd15, 16'd0}, 1'b0);

      // Poll AXI4-Lite STATUS register until halted
      for (int t = 0; t < 5000; t++) begin
        axil_read(16'h0004, rd_val);
        if (rd_val[2]) break; // halted
      end
      // Wait 10 cycles for AXI4 write FIFO to drain to HBM
      repeat (20) @(posedge clk);

      if (!cp_halted || cp_exc) `uvm_error("AXI4_SOC", $sformatf("Bad stop state halted=%0b exc=%0b cause=%0d", cp_halted, cp_exc, exc_cause))
      if (dual_dma_overlap_cycles == 0) `uvm_error("DUAL_DMA", "Expected concurrent IO-DMA + Move-DMA overlap cycles > 0!")

      exp_dot = corrupt_exp ? 32'd999 : 32'd384;
      got_res = hbm_mem[128]; // byte 0x0400 / 8 = 128
      if (got_res[31:0] !== exp_dot)
        `uvm_error("GEMM_RES", $sformatf("HBM GEMM mismatch: want=%0d got=%0d", exp_dot, got_res[31:0]))
      if (hbm_mem[129] !== 64'hCAFE_0000_0000_0001)
        `uvm_error("CONC_DMA", $sformatf("Concurrent IO-DMA payload mismatch: got=%h", hbm_mem[129]))

      `uvm_info("NEW_UVM_PASS", $sformatf(
        "AXI4_SOC_PASS bp=%0d cycles=%0d macs=%0d axi_rd=%0d axi_wr=%0d dual_dma_overlap=%0d dot=%0d",
        bp_mode, perf_cycles, mac_ops, axi_rd_txns, axi_wr_txns, dual_dma_overlap_cycles, got_res[31:0]
      ), UVM_LOW)
      phase.drop_objection(this);
    endtask
  endclass

  initial run_test();
endmodule : tb_axi4_commercial_soc
