`timescale 1ns/1ps
`include "uvm_macros.svh"

module tb_cdc_multiclock_soc;
  import uvm_pkg::*;
  import mlu_pkg::*;

  // Three genuinely asynchronous, prime-ratio clock domains:
  //   CLK_MODE=0 (GHz Core): host=3.7ns (270MHz), core=1.0ns (1.0GHz), hbm=2.3ns (435MHz)
  //   CLK_MODE=1 (Inverted): host=1.1ns (909MHz), core=4.3ns (233MHz), hbm=1.7ns (588MHz)
  int clk_mode = 0;
  int bp_mode  = 0;

  logic host_clk = 1'b0;
  logic core_clk = 1'b0;
  logic hbm_clk  = 1'b0;

  initial begin
    void'($value$plusargs("CLK_MODE=%d", clk_mode));
    void'($value$plusargs("BACKPRESSURE=%d", bp_mode));
  end

  always #(clk_mode ? 0.55 : 1.85) host_clk = ~host_clk;
  always #(clk_mode ? 2.15 : 0.50) core_clk = ~core_clk;
  always #(clk_mode ? 0.85 : 1.15) hbm_clk  = ~hbm_clk;

  logic arst_n = 1'b0;

  // Domain 1: Host AXI4-Lite Slave ports
  logic        awvalid, awready, wvalid, wready, bvalid, bready;
  logic [15:0] awaddr, araddr;
  logic [31:0] wdata, rdata;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic        arvalid, arready, rvalid, rready;

  // Domain 3: HBM AXI4 Master ports
  logic        m_awvalid, m_awready, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready;
  logic [3:0]  m_awid, m_bid, m_arid, m_rid;
  logic [31:0] m_awaddr, m_araddr;
  logic [7:0]  m_awlen, m_arlen, m_wstrb;
  logic [2:0]  m_awsize, m_arsize;
  logic [1:0]  m_awburst, m_arburst, m_bresp, m_rresp;
  logic [63:0] m_wdata, m_rdata;
  logic        m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;

  logic        irq_h, cp_busy_h, cp_halted_h, cp_exc_h, sec_h, ded_h;
  logic [31:0] perf_cycles, retired_insts, mac_ops, axi_wr_txns, axi_rd_txns, cdc_drops;

  // Behavioral AXI4 HBM Slave running in hbm_clk domain
  logic [63:0] hbm_mem [0:1023];
  int          hbm_cyc;
  logic [31:0] slv_awaddr_q, slv_araddr_q;
  logic        slv_aw_have_q, slv_w_have_q, slv_rd_pend_q;
  logic [63:0] slv_wdata_q;
  logic [2:0]  slv_rd_delay_q;

  always @(posedge hbm_clk or negedge arst_n) begin
    if (!arst_n) begin
      hbm_cyc        <= 0;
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
      hbm_cyc <= hbm_cyc + 1;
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

  assign m_awready = !slv_aw_have_q && !m_bvalid && (!bp_mode || ((hbm_cyc % 3) != 0));
  assign m_wready  = !slv_w_have_q  && !m_bvalid && (!bp_mode || ((hbm_cyc % 3) != 1));
  assign m_arready = !slv_rd_pend_q && !m_rvalid && (!bp_mode || ((hbm_cyc % 2) == 0));

  mlu_multidomain_soc_top #(
    .CHIP_CLUSTER_ID (4'd0),
    .IMEM_DEPTH      (256),
    .AXI_ID_W        (4),
    .ENABLE_ICG      (1'b1)
  ) dut (
    .host_clk_i            (host_clk),
    .core_clk_i            (core_clk),
    .hbm_clk_i             (hbm_clk),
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
    .irq_host_o            (irq_h),
    .cp_busy_host_o        (cp_busy_h),
    .cp_halted_host_o      (cp_halted_h),
    .cp_exc_host_o         (cp_exc_h),
    .chip_sec_err_host_o   (sec_h),
    .chip_ded_err_host_o   (ded_h),
    .perf_cycles_o         (perf_cycles),
    .total_retired_insts_o (retired_insts),
    .total_mac_ops_o       (mac_ops),
    .axi_wr_txns_o         (axi_wr_txns),
    .axi_rd_txns_o         (axi_rd_txns),
    .cdc_req_drops_o       (cdc_drops)
  );

  // Host-Domain AXI4-Lite Tasks (strictly clocked by host_clk)
  task automatic axil_write(input logic [15:0] addr, input logic [31:0] data, input bit w_first);
    @(negedge host_clk);
    wstrb  = 4'hF;
    bready = 1'b1;
    if (w_first) begin
      wvalid = 1'b1; wdata = data; awvalid = 1'b0;
      do @(posedge host_clk); while (!wready);
      @(negedge host_clk); wvalid = 1'b0;
      awvalid = 1'b1; awaddr = addr;
      do @(posedge host_clk); while (!awready);
      @(negedge host_clk); awvalid = 1'b0;
    end else begin
      awvalid = 1'b1; awaddr = addr; wvalid = 1'b1; wdata = data;
      do @(posedge host_clk); while (!awready || !wready);
      @(negedge host_clk); awvalid = 1'b0; wvalid = 1'b0;
    end
    while (!bvalid) @(posedge host_clk);
    if (bresp !== 2'b00) `uvm_error("CDC_AXIL", "Non-OKAY BRESP")
    @(negedge host_clk);
  endtask

  task automatic axil_read(input logic [15:0] addr, output logic [31:0] data);
    @(negedge host_clk);
    arvalid = 1'b1; araddr = addr; rready = 1'b1;
    do @(posedge host_clk); while (!arready);
    @(negedge host_clk); arvalid = 1'b0;
    while (!rvalid) @(posedge host_clk);
    data = rdata;
    if (rresp !== 2'b00) `uvm_error("CDC_AXIL", "Non-OKAY RRESP")
    @(negedge host_clk);
  endtask

  task automatic axil_load_inst(input int pc, input logic [127:0] inst);
    for (int w = 0; w < 4; w++) begin
      axil_write(16'h4000 + 16'(pc * 16 + w * 4), inst[w*32 +: 32], (w == 2));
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

  class cdc_multiclock_test extends uvm_test;
    `uvm_component_utils(cdc_multiclock_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    task run_phase(uvm_phase phase);
      logic [31:0] rd_val, exp_dot;
      logic [63:0] got_res, got_vec;
      int corrupt_exp = 0;
      phase.raise_objection(this);
      void'($value$plusargs("CORRUPT_EXP=%d", corrupt_exp));

      awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
      awaddr = 0; araddr = 0; wdata = 0; wstrb = 4'hF;
      for (int i = 0; i < 1024; i++) hbm_mem[i] = 64'd0;

      // Activation vector (32 x INT8 = 4 x 64b words) at GDRAM 0x0000: all = 5
      for (int b = 0; b < 4; b++) hbm_mem[b] = 64'h0505_0505_0505_0505;
      // Weight vector (32 x INT8 = 4 x 64b words) at GDRAM 0x0100: all = 6
      // Dot product = 32 * 5 * 6 = 960 (0x3C0)
      for (int b = 0; b < 4; b++) hbm_mem[32 + b] = 64'h0606_0606_0606_0606;
      // Vector operands for 7-stage DEEP_PIPE VFU VADD at GDRAM 0x0200 (4 x 64b = 2x128b):
      // A lanes = [10, 20, 30, 40, 50, 60, 70, 80], B lanes = [1, 2, 3, 4, 5, 6, 7, 8]
      hbm_mem[64] = {16'd40, 16'd30, 16'd20, 16'd10};
      hbm_mem[65] = {16'd80, 16'd70, 16'd60, 16'd50};
      hbm_mem[66] = {16'd4,  16'd3,  16'd2,  16'd1};
      hbm_mem[67] = {16'd8,  16'd7,  16'd6,  16'd5};

      arst_n = 1'b0;
      #40;
      arst_n = 1'b1;
      repeat (8) @(negedge host_clk);

      // Program IMEM across host_clk -> core_clk Gray-coded CDC FIFO!
      axil_load_inst(0, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'd0, 8'd1, 32'd64,  32'd0,     16'd0, 16'd4));
      axil_load_inst(1, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_GDRAM, MEM_SPACE_SRAM, 4'd0, 8'd2, 32'd0,   32'h0100,  16'd0, 16'd4));
      axil_load_inst(2, mk_inst(OP_SYNC_IPU,       ENG_ICU_CTRL,PREC_INT8, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'd0, 8'd3, 32'd0,   32'd0,     16'd0, 16'd0));
      axil_load_inst(3, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'd0, 8'd4, 32'd256, 32'h0200,  16'd0, 16'd4));
      axil_load_inst(4, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM,  MEM_SPACE_WRAM, 4'd0, 8'd5, 32'd0,   32'd0,     16'd0, 16'd1));
      axil_load_inst(5, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM,  MEM_SPACE_WRAM, 4'd0, 8'd6, 32'd1024,32'd8,     16'd0, 16'd1));
      axil_load_inst(6, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM,  MEM_SPACE_WRAM, 4'd0, 8'd7, 32'd2048,32'd16,    16'd0, 16'd1));
      axil_load_inst(7, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_SRAM,  MEM_SPACE_WRAM, 4'd0, 8'd8, 32'd3072,32'd24,    16'd0, 16'd1));
      axil_load_inst(8, mk_inst(OP_SYNC_IPU,       ENG_ICU_CTRL,PREC_INT8, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'd0, 8'd9, 32'd0,   32'd0,     16'd0, 16'd0));
      axil_load_inst(9, mk_inst(OP_SET_CFG,        ENG_ICU_CTRL,PREC_INT8, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'd0, 8'd10,32'd0,   32'd1,     16'd0, 16'd0));
      // 3-Stage GHz TFU GEMM_TILE -> NRAM row 3 (byte 192)
      axil_load_inst(10, mk_inst(OP_BANG_GEMM_TILE, ENG_TFU_MAT, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd11, 32'd192, 32'd64,  16'd0, 16'h0101));
      // 7-Stage GHz VFU VADD: NRAM byte 256 (A+B) -> NRAM byte 320
      axil_load_inst(11, mk_inst(OP_BANG_VADD,      ENG_VFU_VEC, PREC_FP16, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd12, 32'd320, 32'd256, 16'd0, 16'd8));
      axil_load_inst(12, mk_inst(OP_SYNC_IPU,       ENG_ICU_CTRL,PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'd0, 8'd13, 32'd0,   32'd0,   16'd0, 16'd0));
      // Write both TFU and VFU results back across core_clk -> hbm_clk CDC FIFO!
      axil_load_inst(13, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_GDRAM, 4'd0, 8'd14, 32'h0400, 32'd192, 16'd0, 16'd1));
      axil_load_inst(14, mk_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_GDRAM, 4'd0, 8'd15, 32'h0408, 32'd320, 16'd0, 16'd2));
      axil_load_inst(15, mk_inst(OP_HALT,           ENG_ICU_CTRL,PREC_INT8, MEM_SPACE_NRAM, MEM_SPACE_NRAM,  4'd0, 8'd16, 32'd0,    32'd0,   16'd0, 16'd0));

      // Ring CMDQ doorbell across CDC (base_pc=0, limit=16)
      axil_write(16'h000C, {16'd16, 16'd0}, 1'b0);

      for (int t = 0; t < 8000; t++) begin
        axil_read(16'h0004, rd_val);
        if (rd_val[2]) break;
      end
      // Wait for HBM CDC write FIFO to fully drain into hbm_mem
      repeat (40) @(posedge hbm_clk);

      if (!cp_halted_h || cp_exc_h)
        `uvm_error("CDC_SOC", $sformatf("Bad stop state halted=%0b exc=%0b", cp_halted_h, cp_exc_h))
      if (cdc_drops != 32'd0)
        `uvm_error("CDC_DROP", $sformatf("Non-zero CDC request drops: %0d", cdc_drops))

      exp_dot = corrupt_exp ? 32'd777 : 32'd960;
      got_res = hbm_mem[128]; // 0x0400
      got_vec = hbm_mem[129]; // 0x0408 (lanes 0..3: 11, 22, 33, 44)
      if (got_res[31:0] !== exp_dot)
        `uvm_error("CDC_GEMM", $sformatf("Async GEMM mismatch: want=%0d got=%0d", exp_dot, got_res[31:0]))
      if (got_vec !== {16'd44, 16'd33, 16'd22, 16'd11})
        `uvm_error("CDC_VFU", $sformatf("Async 7-stage VFU VADD mismatch: got=%h", got_vec))
      if (hbm_mem[130] !== {16'd88, 16'd77, 16'd66, 16'd55})
        `uvm_error("CDC_VFU", $sformatf("Async 7-stage VFU VADD hi mismatch: got=%h", hbm_mem[130]))

      `uvm_info("NEW_UVM_PASS", $sformatf(
        "CDC_MULTICLOCK_PASS clk_mode=%0d bp=%0d cycles=%0d macs=%0d axi_rd=%0d axi_wr=%0d cdc_drops=%0d dot=%0d vec_lo=%h",
        clk_mode, bp_mode, perf_cycles, mac_ops, axi_rd_txns, axi_wr_txns, cdc_drops, got_res[31:0], got_vec
      ), UVM_LOW)
      phase.drop_objection(this);
    endtask
  endclass

  initial run_test();
endmodule : tb_cdc_multiclock_soc
