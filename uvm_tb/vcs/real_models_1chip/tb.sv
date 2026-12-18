`timescale 1ns/1ps
`include "uvm_macros.svh"

// =============================================================================
// File: uvm_tb/vcs/real_models_1chip/tb.sv
// Description: End-to-End Programmable Cambricon SoC Model Runner (MLP, CNN, INT4)
//   Model Graph -> Compiler -> imem.hex + gdram.hex -> Host MMIO Doorbell ->
//   DMA -> NRAM/WRAM -> TFU/VFU -> GDRAM Writeback -> IRQ -> Bit-Exact Dump
// =============================================================================

interface m1_if (input bit clk);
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
  logic       cp_busy, cp_halted, cp_exc, sec_err, ded_err;
  logic [3:0] exc_cause;
  logic [31:0] perf_cycles, retired_insts, mac_ops;
endinterface

package m1_pkg;
  import uvm_pkg::*;

  class m1_test extends uvm_test;
    `uvm_component_utils(m1_test)
    virtual m1_if v;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    task mmio_wr(bit [15:0] addr, bit [31:0] data);
      @(negedge v.clk);
      v.mmio_valid = 1; v.mmio_we = 1; v.mmio_addr = addr; v.mmio_wdata = data;
      @(negedge v.clk);
      v.mmio_valid = 0; v.mmio_we = 0;
    endtask

    task run_phase(uvm_phase phase);
      string imem_path, gdram_path, dump_path, model_name;
      int fd, n_inst, n_words, dump_words, cyc;
      logic [127:0] iw;
      logic [63:0]  dw;
      phase.raise_objection(this);
      if (!uvm_config_db#(virtual m1_if)::get(this, "", "bus", v) ||
          !$value$plusargs("IMEM=%s", imem_path) ||
          !$value$plusargs("GDRAM=%s", gdram_path) ||
          !$value$plusargs("DUMP=%s", dump_path))
        `uvm_fatal("CFG", "Require +IMEM= +GDRAM= +DUMP=")
      if (!$value$plusargs("MODEL=%s", model_name)) model_name = "model";

      v.rst_n = 0; v.mmio_valid = 0; v.imem_we = 0; v.gdram_we = 0;
      repeat (6) @(negedge v.clk);
      v.rst_n = 1;
      repeat (2) @(negedge v.clk);

      // Load compiled 128-bit BANG ISA instructions into IMEM
      fd = $fopen(imem_path, "r");
      if (!fd) `uvm_fatal("IO", $sformatf("Cannot open %s", imem_path))
      n_inst = 0;
      while ($fscanf(fd, "%h", iw) == 1) begin
        @(negedge v.clk);
        v.imem_we = 1; v.imem_addr = n_inst[10:0]; v.imem_wdata = iw;
        @(negedge v.clk);
        v.imem_we = 0;
        n_inst++;
      end
      $fclose(fd);

      // Load compiled 64-bit GDRAM / HBM image (weights, biases, inputs)
      fd = $fopen(gdram_path, "r");
      if (!fd) `uvm_fatal("IO", $sformatf("Cannot open %s", gdram_path))
      n_words = 0;
      while ($fscanf(fd, "%h", dw) == 1) begin
        @(negedge v.clk);
        v.gdram_we = 1; v.gdram_addr = n_words[12:0]; v.gdram_wdata = dw;
        @(negedge v.clk);
        v.gdram_we = 0;
        n_words++;
      end
      $fclose(fd);

      // Launch execution via Host MMIO Command Queue Doorbell (0x000C)
      mmio_wr(16'h000C, {16'(n_inst + 4), 16'd0});

      cyc = 0;
      @(negedge v.clk);
      while (v.cp_busy && !v.cp_exc && cyc < 200000) begin
        @(negedge v.clk);
        cyc++;
      end
      if (cyc >= 200000) `uvm_fatal("TIMEOUT", $sformatf("%s timed out", model_name))
      if (v.cp_exc || v.ded_err)
        `uvm_fatal("EXC", $sformatf("%s trapped exc_cause=%0d ded=%0b", model_name, v.exc_cause, v.ded_err))
      if (!v.irq || !v.cp_halted)
        `uvm_fatal("IRQ", $sformatf("%s missing completion irq=%0b halted=%0b", model_name, v.irq, v.cp_halted))

      // Dump post-execution GDRAM to hex file for independent PyTorch/NumPy verification
      dump_words = (n_words < 2048) ? 2048 : n_words;
      fd = $fopen(dump_path, "w");
      if (!fd) `uvm_fatal("IO", $sformatf("Cannot open dump %s", dump_path))
      for (int a = 0; a < dump_words; a++) begin
        @(negedge v.clk);
        v.gdram_addr = a[12:0];
        #1;
        $fwrite(fd, "%016h\n", v.gdram_rdata);
      end
      $fclose(fd);

      `uvm_info("NEW_UVM_PASS", $sformatf(
        "MODEL_1CHIP_PASS model=%s insts=%0d gdram_words=%0d cycles=%0d retired=%0d mac_ops=%0d",
        model_name, n_inst, n_words, v.perf_cycles, v.retired_insts, v.mac_ops), UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage

module m1_top;
  import uvm_pkg::*;
  import m1_pkg::*;
  bit clk;
  always #5 clk = ~clk;
  m1_if b(clk);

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
    .ext_sram_valid_i      (1'b0),
    .ext_sram_we_i         (1'b0),
    .ext_sram_addr_i       (11'd0),
    .ext_sram_wdata_i      (64'd0),
    .ext_sram_grant_o      (),
    .ext_sram_rdata_o      (),
    .ext_sram_rvalid_o     (),
    .err_inject_bank_i     (3'd0),
    .err_inject_mask_i     (72'd0),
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
    uvm_config_db#(virtual m1_if)::set(null, "*", "bus", b);
    run_test();
  end
endmodule
