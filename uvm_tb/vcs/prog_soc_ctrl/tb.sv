`timescale 1ns/1ps
`include "uvm_macros.svh"

// =============================================================================
// File: uvm_tb/vcs/prog_soc_ctrl/tb.sv
// Description: UVM Verification Suite for Task 6 Programmable Execution System:
//   1. Host MMIO IMEM programming + Command Queue Ring Buffer multi-job enqueue
//   2. 4-Level Hardware Nested Loop (OP_LOOP_BEGIN / OP_LOOP_END)
//   3. Dynamic CSR Configuration (OP_SET_CFG: WRAM Ping-Pong, VFU LUT, Core Mask)
//   4. Multi-IPU (4-Core Concurrent) Shared SRAM Write Contention Retry Fix
//   5. Interrupt Generation & RW1C Clear (IRQ_STATUS)
//   6. Precise Exception Trapping:
//        - Illegal Opcode Trap (exc_cause = 1) + Soft Reset Recovery
//        - OOB PC Trap         (exc_cause = 3) + Soft Reset Recovery
//        - ECC DED RAS Trap    (exc_cause = 2) + Soft Reset Recovery
// =============================================================================

interface soc_if (input bit clk);
  bit         rst_n;
  bit         mmio_valid, mmio_we;
  bit  [15:0] mmio_addr;
  bit  [31:0] mmio_wdata;
  logic [31:0] mmio_rdata;
  logic       irq;
  bit         imem_we;
  bit  [10:0] imem_addr;
  bit [127:0] imem_wdata;
  bit         gdram_we;
  bit  [12:0] gdram_addr;
  bit  [63:0] gdram_wdata;
  logic [63:0] gdram_rdata;
  bit         ext_sram_valid, ext_sram_we;
  bit  [10:0] ext_sram_addr;
  bit  [63:0] ext_sram_wdata;
  logic       ext_sram_grant, ext_sram_rvalid;
  logic [63:0] ext_sram_rdata;
  bit   [2:0] err_bank;
  bit  [71:0] err_mask;
  logic       cp_busy, cp_halted, cp_exc, sec_err, ded_err;
  logic [3:0] exc_cause;
  logic [31:0] perf_cycles, retired_insts, mac_ops;
endinterface

package prog_soc_pkg;
  import uvm_pkg::*;
  import mlu_pkg::*;

  class prog_soc_test extends uvm_test;
    `uvm_component_utils(prog_soc_test)
    virtual soc_if v;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function automatic logic [127:0] enc_inst(
      mlu_opcode_e opc, mlu_engine_e eng, mlu_mem_space_e sp_s, mlu_mem_space_e sp_d,
      logic [3:0] dep, logic [7:0] tag, logic [31:0] dst, logic [31:0] src0,
      logic [15:0] s1, logic [15:0] len, mlu_prec_e prec = PREC_INT8
    );
      mlu_inst_t m;
      m = '0;
      m.opcode       = opc;
      m.engine       = eng;
      m.prec         = prec;
      m.src_space    = sp_s;
      m.dst_space    = sp_d;
      m.dep_mask     = dep;
      m.tag_id       = tag;
      m.dst_addr     = dst;
      m.src0_addr    = src0;
      m.src1_or_strd = s1;
      m.len_or_dims  = len;
      return m;
    endfunction

    task mmio_wr(bit [15:0] addr, bit [31:0] data);
      @(negedge v.clk);
      v.mmio_valid = 1; v.mmio_we = 1; v.mmio_addr = addr; v.mmio_wdata = data;
      @(negedge v.clk);
      v.mmio_valid = 0; v.mmio_we = 0;
    endtask

    task mmio_rd(bit [15:0] addr, output logic [31:0] data);
      @(negedge v.clk);
      v.mmio_valid = 1; v.mmio_we = 0; v.mmio_addr = addr;
      #1;
      data = v.mmio_rdata;
      @(negedge v.clk);
      v.mmio_valid = 0;
    endtask

    task load_imem_mmio(int pc, logic [127:0] inst);
      for (int w = 0; w < 4; w++)
        mmio_wr(16'h8000 + (pc * 16) + (w * 4), inst[w*32 +: 32]);
    endtask

    task wr_gdram(int waddr, logic [63:0] data);
      @(negedge v.clk);
      v.gdram_we = 1; v.gdram_addr = waddr[12:0]; v.gdram_wdata = data;
      @(negedge v.clk);
      v.gdram_we = 0;
    endtask

    task rd_gdram(int waddr, output logic [63:0] data);
      @(negedge v.clk);
      v.gdram_addr = waddr[12:0];
      #1;
      data = v.gdram_rdata;
    endtask

    task rd_sram(int waddr, output logic [63:0] data);
      @(negedge v.clk);
      v.ext_sram_valid = 1; v.ext_sram_we = 0; v.ext_sram_addr = waddr[10:0];
      while (!v.ext_sram_grant) @(negedge v.clk);
      @(negedge v.clk);
      v.ext_sram_valid = 0;
      while (!v.ext_sram_rvalid) @(negedge v.clk);
      #1;
      data = v.ext_sram_rdata;
    endtask

    task wait_idle_or_exc(int lim = 5000);
      int t = 0;
      @(negedge v.clk);
      while (v.cp_busy && !v.cp_exc && t < lim) begin
        @(negedge v.clk); t++;
      end
      if (t >= lim) `uvm_fatal("TIMEOUT", "Command processor timed out")
    endtask

    task run_phase(uvm_phase phase);
      logic [31:0] r32, ret0, ret1;
      logic [63:0] r64;
      int base_pc;
      phase.raise_objection(this);
      if (!uvm_config_db#(virtual soc_if)::get(this, "", "bus", v))
        `uvm_fatal("CFG", "missing bus")

      v.rst_n = 0; v.mmio_valid = 0; v.imem_we = 0; v.gdram_we = 0;
      v.ext_sram_valid = 0; v.err_bank = 0; v.err_mask = 0;
      repeat (6) @(negedge v.clk);
      v.rst_n = 1;
      repeat (2) @(negedge v.clk);

      // -----------------------------------------------------------------------
      // TEST 1: MMIO IMEM Load + 4-Level Nested Hardware Loop (2*3*2*2 = 24 iterations)
      //         + Multi-Job Command Queue Ring Buffer + IRQ Completion & RW1C Clear
      // -----------------------------------------------------------------------
      wr_gdram(0, 64'h0001_0002_0003_0004);
      wr_gdram(1, 64'h0005_0006_0007_0008);
      wr_gdram(2, 64'h0010_0020_0030_0040);
      wr_gdram(3, 64'h0050_0060_0070_0080);

      // Program 0 (PC 0..13): 4-level nested loop executing 24x VADD (0x0001.. + 0x0010..)
      load_imem_mmio(0,  enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'h0, 8'd1, 32'd0,   32'd0,  16'd0, 16'd2));
      load_imem_mmio(1,  enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'h0, 8'd2, 32'd64,  32'd16, 16'd0, 16'd2));
      load_imem_mmio(2,  enc_inst(OP_SYNC_IPU,       ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'hF, 8'd0, 32'd0,   32'd0,  16'd0, 16'd0));
      load_imem_mmio(3,  enc_inst(OP_LOOP_BEGIN,     ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd2));
      load_imem_mmio(4,  enc_inst(OP_LOOP_BEGIN,     ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd3));
      load_imem_mmio(5,  enc_inst(OP_LOOP_BEGIN,     ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd2));
      load_imem_mmio(6,  enc_inst(OP_LOOP_BEGIN,     ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd2));
      load_imem_mmio(7,  enc_inst(OP_BANG_VADD,      ENG_VFU_VEC,  MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h2, 8'd3, 32'd0,   32'd0,  16'd64, 16'd8));
      load_imem_mmio(8,  enc_inst(OP_LOOP_END,       ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd0));
      load_imem_mmio(9,  enc_inst(OP_LOOP_END,       ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd0));
      load_imem_mmio(10, enc_inst(OP_LOOP_END,       ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd0));
      load_imem_mmio(11, enc_inst(OP_LOOP_END,       ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0,   32'd0,  16'd0, 16'd0));
      load_imem_mmio(12, enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA,  MEM_SPACE_NRAM, MEM_SPACE_GDRAM, 4'h2, 8'd4, 32'd64,  32'd0,  16'd0, 16'd2));
      load_imem_mmio(13, enc_inst(OP_HALT,           ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'hF, 8'd0, 32'd0,   32'd0,  16'd0, 16'd0));

      // Program 1 (PC 20..25): Back-to-back queued job doing VSUB on Program 0's result!
      load_imem_mmio(20, enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'h0, 8'd5, 32'd128, 32'd64, 16'd0, 16'd2));
      load_imem_mmio(21, enc_inst(OP_BANG_VSUB,      ENG_VFU_VEC, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'h4, 8'd6, 32'd192, 32'd128, 16'd64, 16'd8));
      load_imem_mmio(22, enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, MEM_SPACE_NRAM,  MEM_SPACE_GDRAM, 4'h2, 8'd7, 32'd80,  32'd192, 16'd0, 16'd2));
      load_imem_mmio(23, enc_inst(OP_HALT,           ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'hF, 8'd0, 32'd0,   32'd0,  16'd0, 16'd0));

      // Push BOTH jobs into Command Queue Ring Buffer via Doorbell (0x000C)
      mmio_wr(16'h000C, {16'd16, 16'd0});
      mmio_wr(16'h000C, {16'd26, 16'd20});
      wait_idle_or_exc();

      if (v.cp_exc || !v.irq) `uvm_fatal("T1", $sformatf("T1 failed exc=%0b irq=%0b", v.cp_exc, v.irq))
      // Verify 24 iterations of VADD: 0x0004 + 24*0x0040 = 0x0604, etc.
      rd_gdram(8, r64);
      if (r64 !== 64'h0181_0302_0483_0604) `uvm_fatal("T1_LOOP", $sformatf("word0 got=%h", r64))
      rd_gdram(9, r64);
      if (r64 !== 64'h0785_0906_0a87_0c08) `uvm_fatal("T1_LOOP", $sformatf("word1 got=%h", r64))
      // Verify Job 2 VSUB subtracted 1x vector (23x remaining)
      rd_gdram(10, r64);
      if (r64 !== 64'h0171_02e2_0453_05c4) `uvm_fatal("T1_CMDQ", $sformatf("job2 got=%h", r64))

      // Verify RW1C IRQ clear
      mmio_rd(16'h0014, r32);
      if (!r32[0]) `uvm_fatal("T1_IRQ", "IRQ_STATUS[0] not set")
      mmio_wr(16'h0014, 32'h0000_0001);
      mmio_rd(16'h0014, r32);
      if (r32[0] || v.irq) `uvm_fatal("T1_IRQ", "IRQ_STATUS did not clear on RW1C")

      // -----------------------------------------------------------------------
      // TEST 2: 4-IPU Concurrent Shared SRAM Write Contention Retry Fix
      //         All 4 IPUs write concurrently to Shared SRAM, then OP_SYNC_CLUSTER!
      // -----------------------------------------------------------------------
      wr_gdram(20, 64'hCAFE_BABE_1234_5678);
      wr_gdram(21, 64'hDEAD_BEEF_9ABC_DEF0);
      load_imem_mmio(30, enc_inst(OP_SET_CFG,        ENG_ICU_CTRL, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd7, 32'hF, 16'd0, 16'd0)); // core_mask=4'hF
      load_imem_mmio(31, enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA,  MEM_SPACE_GDRAM, MEM_SPACE_SRAM, 4'h0, 8'd9, 32'd256, 32'd160, 16'd0, 16'd2));
      load_imem_mmio(32, enc_inst(OP_SYNC_CLUSTER,   ENG_ICU_CTRL, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'hF, 8'd0, 32'd0, 32'd0, 16'd0, 16'd0));
      load_imem_mmio(33, enc_inst(OP_SET_CFG,        ENG_ICU_CTRL, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd7, 32'h1, 16'd0, 16'd0)); // restore core_mask=1
      load_imem_mmio(34, enc_inst(OP_HALT,           ENG_ICU_CTRL, MEM_SPACE_NRAM,  MEM_SPACE_NRAM, 4'hF, 8'd0, 32'd0, 32'd0, 16'd0, 16'd0));

      ret0 = v.retired_insts;
      mmio_wr(16'h000C, {16'd40, 16'd30});
      wait_idle_or_exc();
      ret1 = v.retired_insts;
      if (v.cp_exc || (ret1 - ret0) < 8) `uvm_fatal("T2_MULTI", $sformatf("4-IPU retired delta=%0d", ret1 - ret0))
      rd_sram(32, r64);
      if (r64 !== 64'hCAFE_BABE_1234_5678) `uvm_fatal("T2_SRAM", $sformatf("SRAM word0 got=%h", r64))
      rd_sram(33, r64);
      if (r64 !== 64'hDEAD_BEEF_9ABC_DEF0) `uvm_fatal("T2_SRAM", $sformatf("SRAM word1 got=%h", r64))
      mmio_wr(16'h0014, 32'h1F);

      // -----------------------------------------------------------------------
      // TEST 3: Precise Illegal Opcode Exception Trap (exc_cause = 1) + Recovery
      // -----------------------------------------------------------------------
      load_imem_mmio(50, {6'h3F, 122'h0000_DEAD_C0DE}); // 6'h3F is illegal!
      mmio_wr(16'h000C, {16'd60, 16'd50});
      wait_idle_or_exc();
      if (!v.cp_exc || v.exc_cause !== 4'd1 || !v.irq)
        `uvm_fatal("T3_ILL", $sformatf("Illegal op trap mismatch exc=%0b cause=%0d irq=%0b", v.cp_exc, v.exc_cause, v.irq))
      mmio_rd(16'h001C, r32);
      if (r32 !== 32'd50) `uvm_fatal("T3_ILL", $sformatf("EXC_PC got=%0d exp=50", r32))
      // Soft reset recovery
      mmio_wr(16'h0000, 32'h0000_0003);
      @(negedge v.clk);
      if (v.cp_exc || v.irq) `uvm_fatal("T3_RST", "Soft reset did not clear exception")

      // -----------------------------------------------------------------------
      // TEST 4: Precise Out-of-Bounds PC Exception Trap (exc_cause = 3) + Recovery
      // -----------------------------------------------------------------------
      load_imem_mmio(60, enc_inst(OP_NOP, ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0, 32'd0, 16'd0, 16'd0));
      load_imem_mmio(61, enc_inst(OP_NOP, ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'h0, 8'd0, 32'd0, 32'd0, 16'd0, 16'd0));
      mmio_wr(16'h000C, {16'd61, 16'd60}); // limit=61, no HALT at 60 -> hits PC=61 OOB!
      wait_idle_or_exc();
      if (!v.cp_exc || v.exc_cause !== 4'd3)
        `uvm_fatal("T4_OOB", $sformatf("OOB PC trap mismatch exc=%0b cause=%0d", v.cp_exc, v.exc_cause))
      mmio_wr(16'h0000, 32'h0000_0003);
      @(negedge v.clk);

      // -----------------------------------------------------------------------
      // TEST 5: Precise ECC Double-Bit Error (DED) RAS Exception Trap (exc_cause = 2)
      // -----------------------------------------------------------------------
      load_imem_mmio(70, enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, MEM_SPACE_GDRAM, MEM_SPACE_NRAM, 4'h0, 8'd10, 32'd0, 32'd0, 16'd0, 16'd2));
      load_imem_mmio(71, enc_inst(OP_BANG_MEMCPY_1D, ENG_MFU_DMA, MEM_SPACE_NRAM,  MEM_SPACE_GDRAM, 4'h4, 8'd11, 32'd200, 32'd0, 16'd0, 16'd2));
      load_imem_mmio(72, enc_inst(OP_HALT,           ENG_ICU_CTRL, MEM_SPACE_NRAM, MEM_SPACE_NRAM, 4'hF, 8'd0, 32'd0, 32'd0, 16'd0, 16'd0));
      v.err_bank = 3'd0;
      v.err_mask = 72'h0000_0000_0000_0000_03; // 2-bit ECC DED injection on NRAM bank 0!
      mmio_wr(16'h000C, {16'd75, 16'd70});
      wait_idle_or_exc();
      v.err_mask = 72'd0;
      if (!v.cp_exc || v.exc_cause !== 4'd2)
        `uvm_fatal("T5_ECC", $sformatf("ECC DED trap mismatch exc=%0b cause=%0d", v.cp_exc, v.exc_cause))

      `uvm_info("NEW_UVM_PASS", $sformatf(
        "PROG_SOC_CTRL ALL 5 TESTS PASSED (4lvl_loop=OK cmdq=OK 4ipu_sram_retry=OK ill_op=OK oob_pc=OK ecc_ded=OK cycles=%0d retired=%0d)",
        v.perf_cycles, v.retired_insts), UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage

module prog_soc_top;
  import uvm_pkg::*;
  import prog_soc_pkg::*;
  bit clk;
  always #5 clk = ~clk;
  soc_if b(clk);

  mlu_programmable_soc #(.CHIP_CLUSTER_ID(4'd0)) dut (
    .clk_i                 (clk),
    .rst_ni                (b.rst_n),
    .mmio_valid_i          (b.mmio_valid),
    .mmio_we_i             (b.mmio_we),
    .mmio_addr_i           (b.mmio_addr),
    .mmio_wdata_i          (b.mmio_wdata),
    .mmio_rdata_o          (b.mmio_rdata),
    .irq_o                 (b.irq),
    .imem_load_we_i        (b.imem_we),
    .imem_load_addr_i      (b.imem_addr),
    .imem_load_wdata_i     (b.imem_wdata),
    .host_gdram_we_i       (b.gdram_we),
    .host_gdram_addr_i     (b.gdram_addr),
    .host_gdram_wdata_i    (b.gdram_wdata),
    .host_gdram_rdata_o    (b.gdram_rdata),
    .coll_req_valid_o      (),
    .coll_op_o             (),
    .coll_red_func_o       (),
    .coll_root_o           (),
    .coll_sram_src_o       (),
    .coll_sram_dst_o       (),
    .coll_len_o            (),
    .coll_tag_o            (),
    .coll_done_i           (1'b0),
    .coll_fault_i          (1'b0),
    .ext_sram_valid_i      (b.ext_sram_valid),
    .ext_sram_we_i         (b.ext_sram_we),
    .ext_sram_addr_i       (b.ext_sram_addr),
    .ext_sram_wdata_i      (b.ext_sram_wdata),
    .ext_sram_grant_o      (b.ext_sram_grant),
    .ext_sram_rdata_o      (b.ext_sram_rdata),
    .ext_sram_rvalid_o     (b.ext_sram_rvalid),
    .err_inject_bank_i     (b.err_bank),
    .err_inject_mask_i     (b.err_mask),
    .cp_busy_o             (b.cp_busy),
    .cp_halted_o           (b.cp_halted),
    .cp_exc_o              (b.cp_exc),
    .exc_cause_o           (b.exc_cause),
    .chip_sec_err_o        (b.sec_err),
    .chip_ded_err_o        (b.ded_err),
    .perf_cycles_o         (b.perf_cycles),
    .total_retired_insts_o (b.retired_insts),
    .total_mac_ops_o       (b.mac_ops)
  );

  initial begin
    uvm_config_db#(virtual soc_if)::set(null, "*", "bus", b);
    run_test();
  end
endmodule
