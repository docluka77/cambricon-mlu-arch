`timescale 1ns/1ps
`include "uvm_macros.svh"

`ifndef MLU_NUM_STREAMS
`define MLU_NUM_STREAMS 4
`endif
`ifndef MLU_WIN_DEPTH
`define MLU_WIN_DEPTH 4
`endif
`ifndef MLU_ALLOW_OOO
`define MLU_ALLOW_OOO 1
`endif

interface ms_if #(parameter int NS = `MLU_NUM_STREAMS, localparam int SW = $clog2(NS)) (input bit clk);
  bit                     rst, start, take, hold_exch;
  logic                   ready, valid, bad;
  bit   [31:0]            tag;
  logic [31:0]            ret_tag;
  logic [SW-1:0]          ret_slot, alloc_slot;
  logic [3:0]             ret_epoch;
  bit   [63:0]            weights;
  bit   [15:0]            bias;
  bit   [7:0][63:0]       x;
  bit   [3:0]             up, flip, loss, lrst;
  logic [3:0][7:0][33:0]  result;
  logic [NS-1:0]          active_exch, ready_exch;
  logic [3:0][3:0]        used;
  logic [3:0]             tx, retry, dup, stale, crc, pcs_rst;
  logic [3:0][NS-1:0]     grant, ack, offer, arrival;
  logic [3:0][127:0]      packet;
  logic [NS-1:0]          ring_launch;
  logic [NS-1:0][3:0][7:0][31:0] partials;
  logic [NS-1:0][3:0]     epochs;
  logic [3:0][31:0]       retired;
endinterface

package ms_pkg;
  import uvm_pkg::*;

  class ms_test extends uvm_test;
    `uvm_component_utils(ms_test)
    localparam int NS = `MLU_NUM_STREAMS;
    localparam int WD = `MLU_WIN_DEPTH;
    localparam int SW = $clog2(NS);

    virtual ms_if #(NS) v;
    int mode, n_jobs, burst_mode, bias;
    int gold[2048];
    bit [63:0] x[2048], w;
    int signed partial[4][2048];

    // Per-slot tracking for out-of-order completion, ID reuse, epoch wrap, and hop checking
    bit        slot_live[NS];
    int        slot_job[NS];
    bit [3:0]  slot_epoch_exp[NS];
    int        slot_reuses[NS];
    int        hops[NS][4];
    int        accepted_stream[NS];

    // Per-link FIFO owner tracking (independent golden window model)
    int        owner_fifo[4][16];
    int        pushes[4], acks[4], dseq_seen[4];
    int        issued, done, clocks, max_active_exch, full_win_cnt, mixed_win_cnt;
    int        crc_cnt, down_cnt, lost_cnt, replay_cnt, dup_cnt, rst_cnt, stall_cnt, flits;
    int        ooo_retire_cnt, epoch_wrap_cnt, seq_wrap_cnt;
    int        expected_next_inorder;

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function automatic bit [31:0] make_tag(int n);
      // Force 32-bit tag wrap and reuse patterns under mode >= 3
      return 32'hFFFF_FFF0 + ((mode >= 3) ? (n / 2) : n);
    endfunction

    function automatic int popcnt_ns(input logic [NS-1:0] m);
      int c = 0;
      for (int i = 0; i < NS; i++) c += m[i];
      return c;
    endfunction

    function automatic int oh_idx(input logic [NS-1:0] m);
      for (int i = 0; i < NS; i++) if (m[i]) return i;
      return -1;
    endfunction

    task run_phase(uvm_phase phase);
      int fd, tfd, id, label, age, wait_out, total_examples;
      bit prev_active;
      string path, trace_path;
      phase.raise_objection(this);
      if (!uvm_config_db#(virtual ms_if #(NS))::get(this, "", "bus", v) ||
          !$value$plusargs("CASES=%s", path) || !$value$plusargs("MODE=%d", mode))
        `uvm_fatal("CFG", "missing required plusargs")
      if (!$value$plusargs("JOBS=%d", n_jobs)) n_jobs = (NS >= 16) ? 64 : 48;
      if (!$value$plusargs("BURST=%d", burst_mode)) burst_mode = 1;
      tfd = 0;
      if ($value$plusargs("TRACE_OUT=%s", trace_path)) begin
        tfd = $fopen(trace_path, "w");
        if (!tfd) `uvm_fatal("CFG", "cannot open TRACE_OUT")
      end
      total_examples = n_jobs * 8;

      fd = $fopen(path, "r");
      if (!fd || $fscanf(fd, "%h %d", w, bias) != 2) `uvm_fatal("CFG", "weights")
      for (int n = 0; n < total_examples; n++) begin
        if (n < 90) begin
          if ($fscanf(fd, "%d %h %d %d", id, x[n], gold[n], label) != 4) `uvm_fatal("CFG", "case")
        end else begin
          x[n] = {$urandom, $urandom};
        end
        for (int r = 0; r < 4; r++) begin
          partial[r][n] = (r == 0) ? bias : 0;
          for (int k = 2 * r; k < 2 * r + 2; k++)
            partial[r][n] += $signed(x[n][8*k +: 8]) * $signed(w[8*k +: 8]);
        end
        if (n >= 90)
          gold[n] = partial[0][n] + partial[1][n] + partial[2][n] + partial[3][n];
      end
      $fclose(fd);

      for (int s = 0; s < NS; s++) begin
        slot_live[s] = 0; slot_epoch_exp[s] = 0; slot_reuses[s] = 0; accepted_stream[s] = 0;
        for (int r = 0; r < 4; r++) hops[s][r] = 0;
      end

      v.up = 4'hF; v.flip = 0; v.loss = 0; v.lrst = 0; v.hold_exch = 0;
      v.start = 0; v.take = 0; v.rst = 0; prev_active = 0; age = 0;
      repeat (6) @(negedge v.clk);
      v.rst = 1;

      while (done < n_jobs) begin
        int act_now, ready_cnt;
        clocks++;
        if (clocks > 500000) `uvm_fatal("TIMEOUT", $sformatf("stalled at done=%0d/%0d", done, n_jobs))

        v.start = (issued < n_jobs);
        if (v.start) begin
          v.tag = make_tag(issued);
          v.weights = w;
          v.bias[7:0] = bias / 64;
          v.bias[15:8] = bias % 64;
          for (int j = 0; j < 8; j++) v.x[j] = x[8 * issued + j];
          if (issued == 1 && $test$plusargs("BAD_INPUT")) v.x[2][16] ^= 1'b1;
        end

        // Burst contention control: hold exchange until a full wave of min(NS, rem)
        // streams have completed DMA+TFU compute and sit in S_READY_EXCH, so ALL NS
        // streams launch into the shared 4-link PCS ring on the exact same cycle!
        ready_cnt = popcnt_ns(v.ready_exch);
        if (burst_mode) begin
          int rem_jobs = n_jobs - done;
          int wave_tgt = (rem_jobs < NS) ? rem_jobs : NS;
          v.hold_exch = (popcnt_ns(v.active_exch) == 0) && (ready_cnt < wave_tgt);
        end else begin
          v.hold_exch = 1'b0;
        end

        // Link fault injection: CRC, ACK loss, link cuts, and mid-multi-flit PCS hard reset
        v.up = 4'hF; v.flip = 0; v.loss = 0; v.lrst = 0;
        if ((|v.active_exch) && !prev_active) age = 0;
        else if (|v.active_exch) age++;
        prev_active = |v.active_exch;
        if (mode >= 1 && (|v.active_exch)) begin
          if (age == 2) v.flip[(done + 1) % 4] = 1'b1;
          if (age >= 1 && age <= 10) v.loss[(done + 2) % 4] = 1'b1;
          if (age >= 3 && age < 22) v.up[done % 4] = 1'b0;
          if (mode >= 2 && age > 4 && age < 140) begin
            for (int r = 0; r < 4; r++) begin
              if (!$urandom_range(9))  v.up[r]   = 1'b0;
              if (!$urandom_range(7))  v.flip[r] = 1'b1;
              if (!$urandom_range(4))  v.loss[r] = 1'b1;
            end
          end
          // Mode 3: inject brutal mid-multi-flit hard PCS link resets & all-link blackout!
          if (mode >= 3) begin
            if (age == 8 || age == 35) v.lrst[(done + age) % 4] = 1'b1;
            if (age >= 15 && age < 45) v.up = 4'h0;
            if (age == 46) v.lrst = 4'hF;
          end
        end

        v.take = v.valid && (wait_out >= 2) && ($urandom_range(2) != 0);
        #1;

        if (v.bad !== 1'b0 || $isunknown({v.ready, v.valid, v.tx, v.retry, v.used}))
          `uvm_fatal("FAULT", "hardware invariant fault or X detected")

        // Track admission
        if (v.start && v.ready) begin
          int aslot = v.alloc_slot;
          if (slot_live[aslot]) `uvm_fatal("ALLOC", $sformatf("double alloc slot %0d", aslot))
          slot_live[aslot] = 1'b1;
          slot_job[aslot]  = issued;
          issued++;
        end

        // Verify DMA -> TFU MatMul partial sums at every ring launch
        for (int s = 0; s < NS; s++) begin
          if (v.ring_launch[s]) begin
            int jid = slot_job[s];
            for (int r = 0; r < 4; r++)
              for (int j = 0; j < 8; j++)
                if (v.partials[s][r][j] !== partial[r][8 * jid + j])
                  `uvm_fatal("SHARD", $sformatf("stream=%0d job=%0d rank=%0d lane=%0d got=%0d exp=%0d",
                             s, jid, r, j, $signed(v.partials[s][r][j]), partial[r][8 * jid + j]))
          end
        end

        act_now = popcnt_ns(v.active_exch);
        if (act_now > max_active_exch) max_active_exch = act_now;

        // Per-link independent window, owner FIFO, hop data, and sequence wrap checks
        for (int r = 0; r < 4; r++) begin
          if (v.used[r] > WD) `uvm_fatal("WINDOW", $sformatf("link %0d overflow used=%0d", r, v.used[r]))
          if (v.used[r] == WD) full_win_cnt++;
          if (v.tx[r] && !v.up[r]) down_cnt++;
          if (v.crc[r]) crc_cnt++;
          if ((|v.arrival[r]) && v.loss[r]) lost_cnt++;
          if (v.retry[r]) replay_cnt++;
          if (v.dup[r]) dup_cnt++;
          if (v.pcs_rst[r]) rst_cnt++;
          if (v.stale[r]) `uvm_fatal("STALE", $sformatf("unexpected stale flit on link %0d", r))

          if (!$onehot0(v.grant[r]) || !$onehot0(v.ack[r]) || !$onehot0(v.arrival[r]))
            `uvm_fatal("ARBITER", "non-onehot grant/ack/arrival")
          if ((pushes[r] - acks[r]) != v.used[r])
            `uvm_fatal("CREDIT", $sformatf("link %0d acct mismatch pushes=%0d acks=%0d used=%0d",
                       r, pushes[r], acks[r], v.used[r]))

          if (|v.ack[r]) begin
            int asid = oh_idx(v.ack[r]);
            int exp_sid = owner_fifo[r][acks[r] % 16];
            if (acks[r] == pushes[r] || asid != exp_sid)
              `uvm_fatal("OWNER", $sformatf("link %0d ack owner got=%0d exp=%0d", r, asid, exp_sid))
            acks[r]++;
          end

          if (|v.grant[r]) begin
            int gsid = oh_idx(v.grant[r]);
            owner_fifo[r][pushes[r] % 16] = gsid;
            pushes[r]++;
            if ((pushes[r] % 32) == 0) seq_wrap_cnt++;
          end

          begin
            int inflight_now = pushes[r] - acks[r];
            if (inflight_now == WD) full_win_cnt++;
            if (inflight_now >= 2) begin
              int o0 = owner_fifo[r][acks[r] % 16];
              bit is_mixed = 1'b0;
              for (int k = 1; k < inflight_now; k++) begin
                if (owner_fifo[r][(acks[r] + k) % 16] != o0) is_mixed = 1'b1;
              end
              if (is_mixed) mixed_win_cnt++;
            end
          end

          if (|v.arrival[r]) begin
            int rsid, jid, h, j, terms;
            longint signed answer;
            rsid = oh_idx(v.arrival[r]);
            jid  = slot_job[rsid];
            if (!slot_live[rsid] || !v.active_exch[rsid])
              `uvm_fatal("ROUTE", $sformatf("link %0d arrival for inactive stream %0d", r, rsid))
            h = hops[rsid][r] / 2;
            j = 2 * ((r + 8 - h) % 4) + (hops[rsid][r] % 2);
            answer = 0;
            terms = (h < 3) ? (h + 1) : 4;
            for (int k = 0; k < terms; k++)
              answer += partial[(r + 4 - k) % 4][8 * jid + j];
            if (h >= 6 || !v.up[r] || v.flip[r] || v.pcs_rst[r] ||
                v.packet[r][127:117] !== {hops[rsid][r][0] ? 2'b11 : 2'b01, 1'b1, 4'(r), 4'((r + 1) % 4)} ||
                v.packet[r][95:64]   !== make_tag(jid) ||
                v.packet[r][63:60]   !== 4'(rsid) ||
                v.packet[r][59:56]   !== 4'(dseq_seen[r] & 15) ||
                v.packet[r][51:48]   !== slot_epoch_exp[rsid] ||
                v.packet[r][47:34]   !== {2'b00, 3'(h), 6'd0, 3'(j)} ||
                v.packet[r][33:0]    !== answer[33:0])
              `uvm_fatal("HOP", $sformatf("link=%0d s=%0d job=%0d h=%0d j=%0d pkt=%h exp_ans=%0d",
                         r, rsid, jid, h, j, v.packet[r], answer))
            dseq_seen[r]++;
            hops[rsid][r]++;
            accepted_stream[rsid]++;
            flits++;
          end
        end

        // Check valid_o stability across backpressure and exact SRAM readback
        if (!v.valid && wait_out > 0) `uvm_fatal("STALL", "valid_o dropped during stall")
        if (v.valid) begin
          int rslot = v.ret_slot;
          int jid   = slot_job[rslot];
          if (!slot_live[rslot]) `uvm_fatal("RET", "retiring non-live slot")
          if (v.ret_tag !== make_tag(jid)) `uvm_fatal("TAG", "completion tag mismatch")
          if (v.ret_epoch !== slot_epoch_exp[rslot]) `uvm_fatal("EPOCH", "completion epoch mismatch")
          for (int r = 0; r < 4; r++) begin
            if (hops[rslot][r] != 12) `uvm_fatal("COUNT", "early retirement before 12 hops")
            for (int j = 0; j < 8; j++)
              if (v.result[r][j] !== 34'($signed(gold[8 * jid + j])))
                `uvm_fatal("RESULT", $sformatf("SRAM readback mismatch job=%0d rank=%0d lane=%0d got=%0d exp=%0d",
                           jid, r, j, $signed(v.result[r][j]), gold[8 * jid + j]))
          end
          if (v.take) begin
            if (tfd != 0) begin
              $fwrite(tfd, "JOB %0d %0d %0d %08h %016h %0d",
                      jid, rslot, v.ret_epoch, v.ret_tag, w, bias);
              for (int j = 0; j < 8; j++) $fwrite(tfd, " %016h", x[8 * jid + j]);
              for (int r = 0; r < 4; r++)
                for (int j = 0; j < 8; j++)
                  $fwrite(tfd, " %0d", $signed(v.partials[rslot][r][j]));
              for (int r = 0; r < 4; r++)
                for (int j = 0; j < 8; j++)
                  $fwrite(tfd, " %0d", $signed(v.result[r][j]));
              $fwrite(tfd, "\n");
            end
            if (jid != expected_next_inorder) ooo_retire_cnt++;
            else expected_next_inorder++;
            for (int r = 0; r < 4; r++) hops[rslot][r] = 0;
            slot_live[rslot] = 1'b0;
            slot_reuses[rslot]++;
            if (slot_epoch_exp[rslot] == 4'hF) epoch_wrap_cnt++;
            slot_epoch_exp[rslot] = slot_epoch_exp[rslot] + 4'd1;
            done++;
            wait_out = 0;
          end else begin
            wait_out++;
            stall_cnt++;
          end
        end

        @(negedge v.clk);
      end

      // Drain verification
      v.start = 0; v.up = 4'hF; v.flip = 0; v.loss = 0; v.lrst = 0; v.hold_exch = 0;
      repeat (20) begin
        if (v.bad !== 0 || v.valid !== 0 || v.tx !== 0 || v.used !== 0 || !v.ready)
          `uvm_fatal("DRAIN", "leftover activity after drain")
        @(negedge v.clk);
      end

      // Fairness & coverage assertions
      if (tfd != 0) $fclose(tfd);
      for (int s = 0; s < NS; s++) begin
        if (slot_reuses[s] == 0 || accepted_stream[s] == 0)
          `uvm_fatal("FAIR", $sformatf("stream %0d starved: reuses=%0d flits=%0d", s, slot_reuses[s], accepted_stream[s]))
      end
      if (flits != n_jobs * 48 || issued != done ||
          max_active_exch < (burst_mode ? ((NS < n_jobs) ? NS : n_jobs) : 2) ||
          !mixed_win_cnt || !seq_wrap_cnt || !stall_cnt)
        `uvm_fatal("COVER", $sformatf("low coverage: flits=%0d max_act=%0d full_win=%0d mixed=%0d wraps=%0d stall=%0d",
                   flits, max_active_exch, full_win_cnt, mixed_win_cnt, seq_wrap_cnt, stall_cnt))
      if (mode >= 1 && (!full_win_cnt || !crc_cnt || !down_cnt || !lost_cnt || !replay_cnt || !dup_cnt))
        `uvm_fatal("COVER", $sformatf("fault/window paths not exercised: full_win=%0d crc=%0d down=%0d lost=%0d replay=%0d dup=%0d",
                   full_win_cnt, crc_cnt, down_cnt, lost_cnt, replay_cnt, dup_cnt))
      if (mode >= 3 && !rst_cnt)
        `uvm_fatal("COVER", "mid-flit PCS reset not exercised")

      `uvm_info("NEW_UVM_PASS", $sformatf(
        "NS=%0d WD=%0d jobs=%0d flits=%0d max_act=%0d full_win=%0d mixed=%0d crc=%0d down=%0d lost=%0d replay=%0d dup=%0d rst=%0d ooo=%0d ep_wraps=%0d seq_wraps=%0d stall=%0d cycles=%0d",
        NS, WD, done, flits, max_active_exch, full_win_cnt, mixed_win_cnt,
        crc_cnt, down_cnt, lost_cnt, replay_cnt, dup_cnt, rst_cnt, ooo_retire_cnt,
        epoch_wrap_cnt, seq_wrap_cnt, stall_cnt, clocks), UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage

module ms_top;
  import uvm_pkg::*;
  import ms_pkg::*;
  localparam int NS = `MLU_NUM_STREAMS;
  localparam int WD = `MLU_WIN_DEPTH;
  localparam bit OOO = `MLU_ALLOW_OOO;

  bit clk;
  always #5 clk = ~clk;
  ms_if #(NS) b(clk);

  mlu_dma_multi_stream #(
    .NUM_STREAMS    (NS),
    .WINDOW_DEPTH   (WD),
    .ALLOW_OOO      (OOO),
    .TIMEOUT_CYCLES (8)
  ) dut (
    .clk              (clk),
    .rst_n            (b.rst),
    .valid_i          (b.start),
    .ready_o          (b.ready),
    .tag_i            (b.tag),
    .features_i       (b.x),
    .weights_i        (b.weights),
    .bias_pair_i      (b.bias),
    .hold_exchange_i  (b.hold_exch),
    .up_i             (b.up),
    .corrupt_i        (b.flip),
    .drop_ack_i       (b.loss),
    .link_reset_i     (b.lrst),
    .valid_o          (b.valid),
    .ready_i          (b.take),
    .slot_o           (b.ret_slot),
    .epoch_o          (b.ret_epoch),
    .tag_o            (b.ret_tag),
    .result_o         (b.result),
    .active_exchange_o(b.active_exch),
    .link_used_o      (b.used),
    .link_tx_o        (b.tx),
    .link_retry_o     (b.retry),
    .link_dup_o       (b.dup),
    .link_stale_o     (b.stale),
    .link_crc_o       (b.crc),
    .link_pcs_reset_o (b.pcs_rst),
    .fault_o          (b.bad)
  );

  assign b.alloc_slot  = dut.free_sid;
  assign b.ring_launch = dut.ring_launch;
  assign b.packet      = dut.delivered;
  for (genvar s = 0; s < NS; s++) begin : g_ep
    assign b.epochs[s]     = dut.epoch_q[s];
    assign b.partials[s]   = dut.partial_buf_q[s];
    assign b.ready_exch[s] = (dut.state_q[s] == dut.S_READY_EXCH);
  end
  for (genvar r = 0; r < 4; r++) begin : g_link
    assign b.grant[r]   = dut.issued[r];
    assign b.ack[r]     = dut.acked[r];
    assign b.offer[r]   = dut.offer[r];
    assign b.arrival[r] = dut.arrival[r];
    assign b.retired[r] = dut.chip_retired[r];
  end

  initial begin
    uvm_config_db#(virtual ms_if #(NS))::set(null, "*", "bus", b);
    run_test();
  end
endmodule
