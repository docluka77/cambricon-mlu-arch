`timescale 1ns/1ps
`include "uvm_macros.svh"

`ifndef MLU_COLL_RANKS
`define MLU_COLL_RANKS 4
`endif

interface coll_if #(parameter int NR = `MLU_COLL_RANKS, localparam int RW = $clog2(NR)) (input bit clk);
  bit                       rst, start;
  logic                     ready, fault;
  bit   [2:0]               coll_op;
  bit   [1:0]               red_func;
  bit   [RW-1:0]            root;
  bit   [31:0]              tag;
  bit   [NR-1:0]            arrive;
  bit   [NR-1:0][7:0][31:0] data_in;
  bit   [NR-1:0]            up, flip, loss, lrst, take;
  logic [NR-1:0]            valid;
  logic [31:0]              ret_tag;
  logic [3:0]               ret_epoch;
  logic [NR-1:0][7:0][33:0] result;
  logic [NR-1:0]            tx, rx, retry, dup, crc, pcs_rst;
endinterface

package coll_pkg;
  import uvm_pkg::*;

  class coll_test extends uvm_test;
    `uvm_component_utils(coll_test)
    localparam int NR = `MLU_COLL_RANKS;
    localparam int RW = $clog2(NR);
    localparam int CE = 8 / NR;

    virtual coll_if #(NR) v;
    int mode;
    int total_ops, clocks, crc_cnt, down_cnt, lost_cnt, replay_cnt, dup_cnt, rst_cnt, flit_cnt;
    int op_counts[7];

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function automatic longint signed red2(int rf, longint signed a, longint signed b);
      case (rf)
        1: return (a >= b) ? a : b;
        2: return (a <= b) ? a : b;
        default: return a + b;
      endcase
    endfunction

    task automatic run_one_op(int idx, int op, int rf, int rt, bit bad_inject);
      int signed in_val[NR][8];
      longint signed exp_val[NR][8];
      int arr_delay[NR];
      bit [NR-1:0] arrived_mask, retired_mask;
      int cyc = 0;

      // Generate rich signed positive/negative test vectors
      for (int r = 0; r < NR; r++) begin
        arr_delay[r] = (op == 6) ? ((r * 7 + idx * 3) % 29) : 0;
        for (int e = 0; e < 8; e++) begin
          int signed val = $signed($urandom_range(200000, 0)) - 100000;
          in_val[r][e] = val;
          v.data_in[r][e] = val[31:0];
        end
      end

      // Compute exact independent golden expected results per rank & element
      for (int r = 0; r < NR; r++) begin
        for (int e = 0; e < 8; e++) begin
          case (op)
            0: exp_val[r][e] = in_val[rt][e]; // BROADCAST
            1: begin // REDUCE onto root
              if (r == rt) begin
                longint signed acc = in_val[0][e];
                for (int k = 1; k < NR; k++) acc = red2(rf, acc, in_val[k][e]);
                exp_val[r][e] = acc;
              end else begin
                exp_val[r][e] = 0; // non-root ranks ignored for REDUCE
              end
            end
            2: begin // REDUCE_SCATTER: canonical chunk r reduced on rank r
              if (e >= r * CE && e < (r + 1) * CE) begin
                longint signed acc = in_val[0][e];
                for (int k = 1; k < NR; k++) acc = red2(rf, acc, in_val[k][e]);
                exp_val[r][e] = acc;
              end else begin
                exp_val[r][e] = 0;
              end
            end
            3: begin // ALLGATHER: chunk k comes from rank k
              int src_r = e / CE;
              exp_val[r][e] = in_val[src_r][e];
            end
            4: begin // ALLREDUCE
              longint signed acc = in_val[0][e];
              for (int k = 1; k < NR; k++) acc = red2(rf, acc, in_val[k][e]);
              exp_val[r][e] = acc;
            end
            5: begin // ALLTOALL: rank r slot (src*CE + l) gets in_val[src][r*CE + l]
              int src_r = e / CE;
              int lane  = e % CE;
              exp_val[r][e] = in_val[src_r][r * CE + lane];
            end
            default: exp_val[r][e] = 0; // BARRIER
          endcase
        end
      end

      if (bad_inject) v.data_in[1][3] ^= 32'h0000_0004;

      // Launch operation
      while (!v.ready) @(negedge v.clk);
      v.coll_op  = op[2:0];
      v.red_func = rf[1:0];
      v.root     = rt[RW-1:0];
      v.tag      = 32'hC011_0000 + idx;
      v.arrive   = (op == 6) ? '0 : '1;
      v.start    = 1'b1;
      v.take     = '0;
      arrived_mask = v.arrive;
      retired_mask = '0;
      @(negedge v.clk);
      v.start = 1'b0;

      while (retired_mask != {NR{1'b1}}) begin
        cyc++; clocks++;
        if (cyc > 25000) `uvm_fatal("TIMEOUT", $sformatf("op=%0d idx=%0d stalled valid=%b", op, idx, v.valid))

        // Asynchronous staggered arrival for BARRIER
        if (op == 6) begin
          for (int r = 0; r < NR; r++) begin
            if (cyc >= arr_delay[r]) begin
              v.arrive[r] = 1'b1;
              arrived_mask[r] = 1'b1;
            end
          end
        end

        // Fault injection across intra-node AND inter-node (links 3 & 7 for NR=8) PCS links
        v.up = '1; v.flip = '0; v.loss = '0; v.lrst = '0;
        if (mode >= 1) begin
          if (cyc == 3) v.flip[(idx + 1) % NR] = 1'b1;
          if (cyc >= 2 && cyc <= 5) v.loss[(idx + 2) % NR] = 1'b1;
          if (cyc >= 4 && cyc < 18) v.up[(NR == 8) ? 3 : (idx % NR)] = 1'b0; // inter-node cut on 8-rank!
          if (mode >= 2 && cyc > 5 && cyc < 90) begin
            for (int r = 0; r < NR; r++) begin
              if (!$urandom_range(10)) v.up[r]   = 1'b0;
              if (!$urandom_range(7))  v.flip[r] = 1'b1;
              if (!$urandom_range(4))  v.loss[r] = 1'b1;
            end
          end
          if (mode >= 3) begin
            if (cyc == 9)  v.lrst[(NR == 8) ? 7 : ((idx + 3) % NR)] = 1'b1; // inter-node PCS hard reset!
            if (cyc == 24) v.lrst = '1;
          end
        end

        // Staggered backpressure on outputs
        v.take = '0;
        for (int r = 0; r < NR; r++) begin
          if (v.valid[r] && !retired_mask[r] && ($urandom_range(2) != 0))
            v.take[r] = 1'b1;
        end
        #1;

        if (v.fault !== 1'b0) `uvm_fatal("FAULT", $sformatf("fabric fault during op=%0d idx=%0d", op, idx))

        // BARRIER safety invariant: NO rank may assert valid before ALL ranks arrived!
        if (op == 6 && (|v.valid) && (arrived_mask != {NR{1'b1}}))
          `uvm_fatal("BARRIER", $sformatf("premature barrier release valid=%b arrived=%b", v.valid, arrived_mask))

        for (int r = 0; r < NR; r++) begin
          if (v.tx[r] && !v.up[r]) down_cnt++;
          if (v.crc[r]) crc_cnt++;
          if (v.rx[r] && v.loss[r]) lost_cnt++;
          if (v.retry[r]) replay_cnt++;
          if (v.dup[r]) dup_cnt++;
          if (v.pcs_rst[r]) rst_cnt++;
          if (v.rx[r]) flit_cnt++;

          if (v.valid[r] && v.take[r]) begin
            if (v.ret_tag !== (32'hC011_0000 + idx)) `uvm_fatal("TAG", "wrong tag")
            for (int e = 0; e < 8; e++) begin
              bit check_e = 1'b0;
              case (op)
                0, 3, 4, 5: check_e = 1'b1;
                1: check_e = (r == rt);
                2: check_e = (e >= r * CE && e < (r + 1) * CE);
                default: check_e = 1'b0;
              endcase
              if (check_e && (v.result[r][e] !== exp_val[r][e][33:0]))
                `uvm_fatal("DATA", $sformatf("op=%0d rf=%0d rt=%0d r=%0d e=%0d got=%0d exp=%0d",
                           op, rf, rt, r, e, $signed(v.result[r][e]), exp_val[r][e]))
            end
            retired_mask[r] = 1'b1;
          end
        end
        @(negedge v.clk);
      end
      v.take = '0;
      op_counts[op]++;
      total_ops++;
    endtask

    task run_phase(uvm_phase phase);
      bit bad_in;
      phase.raise_objection(this);
      if (!uvm_config_db#(virtual coll_if #(NR))::get(this, "", "bus", v) ||
          !$value$plusargs("MODE=%d", mode))
        `uvm_fatal("CFG", "missing bus or MODE")
      bad_in = $test$plusargs("BAD_INPUT");

      v.up = '1; v.flip = '0; v.loss = '0; v.lrst = '0; v.start = 0; v.take = '0; v.arrive = '0; v.rst = 0;
      repeat (6) @(negedge v.clk);
      v.rst = 1;
      @(negedge v.clk);

      // Run comprehensive matrix of all 7 collectives across roots & reduction ops
      // 0: BCAST (multiple roots)
      run_one_op(0, 0, 0, 0, 1'b0);
      run_one_op(1, 0, 0, NR - 1, 1'b0);
      run_one_op(2, 0, 0, NR / 2, 1'b0);
      // 1: REDUCE (SUM, MAX, MIN, multiple roots)
      run_one_op(3, 1, 0, 0, 1'b0);
      run_one_op(4, 1, 1, NR - 1, 1'b0);
      run_one_op(5, 1, 2, NR / 2, 1'b0);
      // 2: REDUCE_SCATTER (SUM, MAX, MIN)
      run_one_op(6, 2, 0, 0, 1'b0);
      run_one_op(7, 2, 1, 0, 1'b0);
      run_one_op(8, 2, 2, 0, 1'b0);
      // 3: ALLGATHER
      run_one_op(9,  3, 0, 0, 1'b0);
      run_one_op(10, 3, 0, 0, 1'b0);
      // 4: ALLREDUCE (SUM, MAX, MIN) + optional negative check
      run_one_op(11, 4, 0, 0, bad_in);
      run_one_op(12, 4, 1, 0, 1'b0);
      run_one_op(13, 4, 2, 0, 1'b0);
      // 5: ALLTOALL
      run_one_op(14, 5, 0, 0, 1'b0);
      run_one_op(15, 5, 0, 0, 1'b0);
      // 6: BARRIER (async staggered arrival)
      run_one_op(16, 6, 0, 0, 1'b0);
      run_one_op(17, 6, 0, 0, 1'b0);

      for (int op = 0; op < 7; op++)
        if (op_counts[op] == 0) `uvm_fatal("COVER", $sformatf("op %0d not covered", op))
      if (mode >= 1 && (!crc_cnt || !down_cnt || !lost_cnt || !replay_cnt))
        `uvm_fatal("COVER", "fault recovery paths not hit")
      if (mode >= 3 && !rst_cnt)
        `uvm_fatal("COVER", "PCS hard reset not hit")

      `uvm_info("NEW_UVM_PASS", $sformatf(
        "NR=%0d ops=%0d flits=%0d crc=%0d down=%0d lost=%0d replay=%0d dup=%0d rst=%0d cycles=%0d",
        NR, total_ops, flit_cnt, crc_cnt, down_cnt, lost_cnt, replay_cnt, dup_cnt, rst_cnt, clocks), UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage

module coll_top;
  import uvm_pkg::*;
  import coll_pkg::*;
  localparam int NR = `MLU_COLL_RANKS;

  bit clk;
  always #5 clk = ~clk;
  coll_if #(NR) b(clk);

  mlu_collective_fabric #(
    .NUM_RANKS      (NR),
    .NUM_ELEMS      (8),
    .WINDOW_DEPTH   (4),
    .TIMEOUT_CYCLES (8)
  ) dut (
    .clk           (clk),
    .rst_n         (b.rst),
    .valid_i       (b.start),
    .ready_o       (b.ready),
    .coll_op_i     (b.coll_op),
    .red_func_i    (b.red_func),
    .root_i        (b.root),
    .tag_i         (b.tag),
    .rank_arrive_i (b.arrive),
    .data_i        (b.data_in),
    .up_i          (b.up),
    .corrupt_i     (b.flip),
    .drop_ack_i    (b.loss),
    .link_reset_i  (b.lrst),
    .ready_i       (b.take),
    .valid_o       (b.valid),
    .tag_o         (b.ret_tag),
    .epoch_o       (b.ret_epoch),
    .result_o      (b.result),
    .tx_o          (b.tx),
    .rx_o          (b.rx),
    .retry_o       (b.retry),
    .dup_o         (b.dup),
    .crc_o         (b.crc),
    .pcs_reset_o   (b.pcs_rst),
    .fault_o       (b.fault)
  );

  initial begin
    uvm_config_db#(virtual coll_if #(NR))::set(null, "*", "bus", b);
    run_test();
  end
endmodule
