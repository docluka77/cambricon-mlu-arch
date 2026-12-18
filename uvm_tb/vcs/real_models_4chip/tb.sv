`timescale 1ns/1ps
`include "uvm_macros.svh"

// =============================================================================
// File: uvm_tb/vcs/real_models_4chip/tb.sv
// Description: 4-Chip Distributed Tensor-Parallel Transformer Hardware Runner
//   Executes compiled 4-rank BANG ISA binaries on mlu_4chip_programmable_system
//   with real 4-node PCS Ring AllReduces (clean AND with live CRC/ACK-drop/
//   link-cut/PCS-reset fault injection during Transformer inference!).
// =============================================================================

interface m4_if (input bit clk);
  bit               rst_n;
  bit   [3:0]       mmio_valid, mmio_we;
  bit   [3:0][15:0] mmio_addr;
  bit   [3:0][31:0] mmio_wdata;
  logic [3:0][31:0] mmio_rdata;
  logic [3:0]       irq;
  bit   [3:0]       imem_we;
  bit   [3:0][10:0] imem_addr;
  bit   [3:0][127:0] imem_wdata;
  bit   [3:0]       gdram_we;
  bit   [3:0][12:0] gdram_addr;
  bit   [3:0][63:0] gdram_wdata;
  logic [3:0][63:0] gdram_rdata;
  bit   [3:0]       link_up, link_corrupt, link_drop_ack, link_reset;
  logic [3:0]       cp_busy, cp_halted, cp_exc;
  logic [3:0][3:0]  exc_cause;
  logic [3:0][31:0] perf_cycles, retired_insts, mac_ops;
  logic [31:0]      coll_ops, pcs_flits, pcs_retries, pcs_crcs, pcs_resets;
  logic             coll_fault;
  logic [10:0]      dbg_pc0;
  logic [2:0]       dbg_cp_st0, dbg_cb_st;
  logic [3:0]       dbg_coll_req;
endinterface

package m4_pkg;
  import uvm_pkg::*;

  class m4_test extends uvm_test;
    `uvm_component_utils(m4_test)
    virtual m4_if v;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    task run_phase(uvm_phase phase);
      string model_dir, dump_dir, fname;
      int fault_mode, fd, cyc, n_inst[4], n_words[4], dump_w;
      logic [127:0] iw;
      logic [63:0]  dw;
      phase.raise_objection(this);
      if (!uvm_config_db#(virtual m4_if)::get(this, "", "bus", v) ||
          !$value$plusargs("MODEL_DIR=%s", model_dir) ||
          !$value$plusargs("DUMP_DIR=%s", dump_dir))
        `uvm_fatal("CFG", "Require +MODEL_DIR= +DUMP_DIR=")
      if (!$value$plusargs("FAULT_MODE=%d", fault_mode)) fault_mode = 0;

      v.rst_n = 0; v.mmio_valid = 0; v.mmio_we = 0; v.imem_we = 0; v.gdram_we = 0;
      v.link_up = 4'hF; v.link_corrupt = 0; v.link_drop_ack = 0; v.link_reset = 0;
      repeat (6) @(negedge v.clk);
      v.rst_n = 1;
      repeat (2) @(negedge v.clk);

      // Load all 4 chips' IMEM & GDRAM images
      for (int r = 0; r < 4; r++) begin
        fname = $sformatf("%s/rank%0d_imem.hex", model_dir, r);
        fd = $fopen(fname, "r");
        if (!fd) `uvm_fatal("IO", $sformatf("Cannot open %s", fname))
        n_inst[r] = 0;
        while ($fscanf(fd, "%h", iw) == 1) begin
          @(negedge v.clk);
          v.imem_we[r] = 1'b1; v.imem_addr[r] = n_inst[r][10:0]; v.imem_wdata[r] = iw;
          @(negedge v.clk);
          v.imem_we[r] = 1'b0;
          n_inst[r]++;
        end
        $fclose(fd);

        fname = $sformatf("%s/rank%0d_gdram.hex", model_dir, r);
        fd = $fopen(fname, "r");
        if (!fd) `uvm_fatal("IO", $sformatf("Cannot open %s", fname))
        n_words[r] = 0;
        while ($fscanf(fd, "%h", dw) == 1) begin
          @(negedge v.clk);
          v.gdram_we[r] = 1'b1; v.gdram_addr[r] = n_words[r][12:0]; v.gdram_wdata[r] = dw;
          @(negedge v.clk);
          v.gdram_we[r] = 1'b0;
          n_words[r]++;
        end
        $fclose(fd);
      end

      // Ring all 4 Host MMIO Command Queue Doorbells simultaneously
      @(negedge v.clk);
      for (int r = 0; r < 4; r++) begin
        v.mmio_valid[r] = 1'b1;
        v.mmio_we[r]    = 1'b1;
        v.mmio_addr[r]  = 16'h000C;
        v.mmio_wdata[r] = {16'(n_inst[r] + 4), 16'd0};
      end
      @(negedge v.clk);
      v.mmio_valid = 4'd0; v.mmio_we = 4'd0;

      // Execute full 4-chip distributed Transformer with optional live PCS fault injection
      cyc = 0;
      @(negedge v.clk);
      while ((|v.cp_busy) && !(|v.cp_exc) && !v.coll_fault && cyc < 400000) begin
        v.link_up       = 4'hF;
        v.link_corrupt  = 4'd0;
        v.link_drop_ack = 4'd0;
        v.link_reset    = 4'd0;
        if (fault_mode >= 1) begin
          // Periodically inject real CRC flips, ACK drops, link cuts, and PCS hard resets
          // while Transformer AllReduce traffic traverses the 4-node PCS ring!
          int ph = cyc % 47;
          if (ph == 3)  v.link_corrupt  = 4'b0101;
          if (ph == 7 || ph == 8) v.link_drop_ack = 4'b1010;
          if (ph >= 12 && ph <= 16) v.link_up = 4'b1101;
          if (ph == 23) v.link_reset = 4'b0010;
          if (ph == 31) v.link_corrupt = 4'b1000;
          if (ph == 39) v.link_reset = 4'b1001;
        end
        @(negedge v.clk);
        cyc++;
      end
      v.link_up = 4'hF; v.link_corrupt = 0; v.link_drop_ack = 0; v.link_reset = 0;

      if (cyc >= 400000) `uvm_fatal("TIMEOUT", $sformatf(
        "4-chip Transformer timed out: busy=%b exc=%b pc0=%0d cp_st0=%0d cb_st=%0d coll_req=%b coll_ops=%0d flits=%0d",
        v.cp_busy, v.cp_exc, v.dbg_pc0, v.dbg_cp_st0, v.dbg_cb_st, v.dbg_coll_req, v.coll_ops, v.pcs_flits))
      if ((|v.cp_exc) || v.coll_fault)
        `uvm_fatal("EXC", $sformatf("4-chip Transformer fault exc=%b coll_fault=%0b", v.cp_exc, v.coll_fault))
      if (v.irq !== 4'hF || v.cp_halted !== 4'hF)
        `uvm_fatal("IRQ", $sformatf("Incomplete halt/irq irq=%b halted=%b", v.irq, v.cp_halted))
      if (v.coll_ops < 2 || v.pcs_flits == 0)
        `uvm_fatal("COLL", $sformatf("Expected >=2 real PCS AllReduces, got ops=%0d flits=%0d", v.coll_ops, v.pcs_flits))
      if (fault_mode >= 1 && (v.pcs_crcs == 0 || v.pcs_retries == 0 || v.pcs_resets == 0))
        `uvm_fatal("FAULT_COV", $sformatf("Fault injection did not hit AllReduce: crc=%0d ret=%0d rst=%0d",
                   v.pcs_crcs, v.pcs_retries, v.pcs_resets))

      // Dump all 4 chips' GDRAM for independent bit-exact verification
      for (int r = 0; r < 4; r++) begin
        dump_w = (n_words[r] < 2048) ? 2048 : n_words[r];
        fname = $sformatf("%s/dump_rank%0d.hex", dump_dir, r);
        fd = $fopen(fname, "w");
        if (!fd) `uvm_fatal("IO", $sformatf("Cannot open %s", fname))
        for (int a = 0; a < dump_w; a++) begin
          @(negedge v.clk);
          v.gdram_addr[r] = a[12:0];
          #1;
          $fwrite(fd, "%016h\n", v.gdram_rdata[r]);
        end
        $fclose(fd);
      end

      `uvm_info("NEW_UVM_PASS", $sformatf(
        "TRANSFORMER_4CHIP_PASS fault_mode=%0d insts=%0d cycles=%0d coll_ops=%0d pcs_flits=%0d crc=%0d retries=%0d resets=%0d total_macs=%0d",
        fault_mode, n_inst[0], v.perf_cycles[0], v.coll_ops, v.pcs_flits,
        v.pcs_crcs, v.pcs_retries, v.pcs_resets,
        v.mac_ops[0] + v.mac_ops[1] + v.mac_ops[2] + v.mac_ops[3]), UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage

module m4_top;
  import uvm_pkg::*;
  import m4_pkg::*;
  bit clk;
  always #5 clk = ~clk;
  m4_if b(clk);

  mlu_4chip_programmable_system dut (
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
    .link_up_i             (b.link_up),
    .link_corrupt_i        (b.link_corrupt),
    .link_drop_ack_i       (b.link_drop_ack),
    .link_reset_i          (b.link_reset),
    .cp_busy_o             (b.cp_busy),
    .cp_halted_o           (b.cp_halted),
    .cp_exc_o              (b.cp_exc),
    .exc_cause_o           (b.exc_cause),
    .perf_cycles_o         (b.perf_cycles),
    .total_retired_insts_o (b.retired_insts),
    .total_mac_ops_o       (b.mac_ops),
    .coll_ops_completed_o  (b.coll_ops),
    .coll_pcs_flits_o      (b.pcs_flits),
    .coll_pcs_retries_o    (b.pcs_retries),
    .coll_pcs_crc_errs_o   (b.pcs_crcs),
    .coll_pcs_resets_o     (b.pcs_resets),
    .coll_fabric_fault_o   (b.coll_fault)
  );

  assign b.dbg_pc0      = dut.gen_chip[0].u_soc.u_cmd_proc.pc_q;
  assign b.dbg_cp_st0   = dut.gen_chip[0].u_soc.u_cmd_proc.state_q;
  assign b.dbg_cb_st    = dut.cb_state_q;
  assign b.dbg_coll_req = dut.coll_req_valid;

  initial begin
    uvm_config_db#(virtual m4_if)::set(null, "*", "bus", b);
    run_test();
  end
endmodule
