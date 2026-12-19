// =============================================================================
// File: rtl/mlu_dma_multi_stream.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Scalable Multi-Stream (4 / 8 / 16) Concurrent DMA + TFU MatMul
//              + Shared-PCS Ring AllReduce + ECC-Protected SRAM Readback Engine.
//              Integrates:
//              - 4x real mlu_chip_top (1 per OAM rank, decoupled compute/save)
//              - NUM_STREAMS concurrent Ring AllReduce engines w/ epoch tagging
//              - 4x mlu_reliable_pcs_link (WINDOW_DEPTH = 4/8, age-fair RR,
//                per-stream flow control, mid-flit link reset recovery)
//              - Out-of-order or in-order completion retirement & slot ID reuse
// =============================================================================

/* verilator lint_off DECLFILENAME */
module mlu_chip_compute_sram_unit #(
  parameter int R = 0
) (
  input  logic                clk,
  input  logic                rst_n,
  // Mode 0: Compute 8-lane partial dot products via real DMA -> WRAM/NRAM -> TFU -> SRAM
  input  logic                start_compute_i,
  input  logic [15:0]         weight_i,
  input  logic [15:0]         bias_pair_i,
  input  logic [7:0][15:0]    x_i,
  output logic [7:0][31:0]    partial_o,
  output logic                compute_done_o,
  // Mode 1: Write reduced sums into isolated SRAM slot & verify ECC readback
  input  logic                start_save_i,
  input  logic [3:0]          save_slot_i,
  input  logic [7:0][33:0]    sums_i,
  output logic [7:0][33:0]    readback_o,
  output logic                save_done_o,
  output logic                busy_o,
  output logic                fault_o,
  output logic [31:0]         retired_o
);
  import mlu_pkg::*;
  typedef enum logic [4:0] {
    IDLE, WEIGHT, WDMA, WEND, FEATURE, XDMA, XEND,
    MAT, MEND, STORE, SEND_WAIT, READ, WAIT_READ, COMP_DONE,
    WRITE_RESULT, FETCH_RESULT, RESULT_WAIT, SAVE_DONE
  } state_t;

  state_t            state;
  logic [1:0]        bank;
  logic [2:0]        lane;
  logic [3:0]        slot_q;
  logic [31:0]       prior;
  logic [7:0]        inst_tag;
  logic [3:0]        ready;
  wire               _unused_ms_ready = &{1'b0, ready[3:1]};
  logic              grant, rvalid, ded;
  logic [63:0]       rd;
  logic [15:0]       w_q, bias_q;
  logic [7:0][15:0]  x_q;
  logic [7:0][33:0]  saved_q;
  mlu_inst_t         cmd;

  wire issue  = (state == WDMA) || (state == XDMA) || (state == MAT) || (state == STORE);
  wire wr     = (state == WEIGHT) || (state == FEATURE) || (state == WRITE_RESULT);
  wire access = wr || (state == READ) || (state == FETCH_RESULT);
  wire [10:0] slot_base = 11'd64 + {4'b0, slot_q, 3'b0};
  wire [10:0] addr = (state == WEIGHT)  ? (11'd8  + {9'b0, bank}) :
                     (state == FEATURE) ? (11'd20 + {9'b0, bank}) :
                     (state == READ)    ? 11'd40 :
                                          (slot_base + {8'b0, lane});
  wire [63:0] wd = (state == WRITE_RESULT) ? {30'b0, saved_q[lane]} :
                   (bank == 2'd0)          ? {48'b0, (state == WEIGHT) ? w_q : x_q[lane]} :
                   ((bank == 2'd1) && (R == 0)) ? {48'b0, (state == WEIGHT) ? bias_q : 16'h0140} :
                   64'd0;

  always_comb begin
    cmd             = '0;
    cmd.tag_id      = inst_tag;
    cmd.opcode      = OP_BANG_MEMCPY_1D;
    cmd.engine      = ENG_MFU_DMA;
    cmd.prec        = PREC_INT8;
    cmd.src_space   = MEM_SPACE_SRAM;
    cmd.dst_space   = MEM_SPACE_WRAM;
    cmd.src0_addr   = 32'd64 + {27'd0, bank, 3'd0};
    cmd.dst_addr    = {20'd0, bank, 10'd0};
    cmd.len_or_dims = 16'd1;
    case (state)
      XDMA: begin
        cmd.dst_space   = MEM_SPACE_NRAM;
        cmd.src0_addr   = 32'd160;
        cmd.dst_addr    = 32'd0;
        cmd.len_or_dims = 16'd4;
      end
      MAT: begin
        cmd.opcode    = OP_BANG_MATMUL;
        cmd.engine    = ENG_TFU_MAT;
        cmd.src_space = MEM_SPACE_NRAM;
        cmd.dst_space = MEM_SPACE_NRAM;
        cmd.src0_addr = 32'd0;
        cmd.dst_addr  = 32'd64;
      end
      STORE: begin
        cmd.src_space = MEM_SPACE_NRAM;
        cmd.dst_space = MEM_SPACE_SRAM;
        cmd.src0_addr = 32'd64;
        cmd.dst_addr  = 32'd320;
      end
      default: ;
    endcase
  end

  assign busy_o         = (state != IDLE);
  assign compute_done_o = (state == COMP_DONE);
  assign save_done_o    = (state == SAVE_DONE);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state      <= IDLE;
      bank       <= 2'd0;
      lane       <= 3'd0;
      slot_q     <= 4'd0;
      prior      <= 32'd0;
      inst_tag   <= 8'd0;
      fault_o    <= 1'b0;
      w_q        <= 16'd0;
      bias_q     <= 16'd0;
      x_q        <= '0;
      saved_q    <= '0;
      partial_o  <= '0;
      readback_o <= '0;
    end else begin
      if (ded || ((start_compute_i || start_save_i) && (state != IDLE)) ||
          (start_compute_i && start_save_i))
        fault_o <= 1'b1;
      if (issue && ready[0]) begin
        prior    <= retired_o;
        inst_tag <= inst_tag + 8'd1;
      end
      case (state)
        IDLE: begin
          if (start_save_i) begin
            slot_q  <= save_slot_i;
            saved_q <= sums_i;
            lane    <= 3'd0;
            state   <= WRITE_RESULT;
          end else if (start_compute_i) begin
            w_q    <= weight_i;
            bias_q <= bias_pair_i;
            x_q    <= x_i;
            bank   <= 2'd0;
            lane   <= 3'd0;
            state  <= WEIGHT;
          end
        end
        WEIGHT: if (grant) state <= WDMA;
        WDMA:   if (ready[0]) state <= WEND;
        WEND:   if (retired_o == prior + 32'd1) begin
          bank  <= bank + 2'd1;
          state <= (bank == 2'd3) ? FEATURE : WEIGHT;
        end
        FEATURE: if (grant) begin
          bank <= bank + 2'd1;
          if (bank == 2'd3) state <= XDMA;
        end
        XDMA:      if (ready[0]) state <= XEND;
        XEND:      if (retired_o == prior + 32'd1) state <= MAT;
        MAT:       if (ready[0]) state <= MEND;
        MEND:      if (retired_o == prior + 32'd1) state <= STORE;
        STORE:     if (ready[0]) state <= SEND_WAIT;
        SEND_WAIT: if (retired_o == prior + 32'd1) state <= READ;
        READ:      if (grant) state <= WAIT_READ;
        WAIT_READ: if (rvalid) begin
          partial_o[lane] <= rd[31:0];
          lane            <= lane + 3'd1;
          state           <= (lane == 3'd7) ? COMP_DONE : FEATURE;
        end
        COMP_DONE: state <= IDLE;
        WRITE_RESULT: if (grant) begin
          lane <= lane + 3'd1;
          if (lane == 3'd7) state <= FETCH_RESULT;
        end
        FETCH_RESULT: if (grant) state <= RESULT_WAIT;
        RESULT_WAIT:  if (rvalid) begin
          readback_o[lane] <= rd[33:0];
          if (rd != {30'b0, saved_q[lane]}) fault_o <= 1'b1;
          lane  <= lane + 3'd1;
          state <= (lane == 3'd7) ? SAVE_DONE : FETCH_RESULT;
        end
        SAVE_DONE: state <= IDLE;
        default:   fault_o <= 1'b1;
      endcase
    end
  end

  /* verilator lint_off PINMISSING */
  mlu_chip_top #(.CHIP_CLUSTER_ID(4'(R))) u_chip (
    .clk_i                    (clk),
    .rst_ni                   (rst_n),
    .ipu_inst_valid_i         ({3'b0, issue}),
    .ipu_inst_i               ({384'b0, cmd}),
    .ipu_inst_ready_o         (ready),
    .mpu_cmd_valid_i          (1'b0),
    .mpu_cmd_inst_i           ('0),
    .union_task_mask_i        (4'hf),
    .wram_ping_pong_sel_i     (!(state inside {IDLE, WEIGHT, WDMA, WEND})),
    .mfu_idx_offset_i         ({16'd24, 16'd16, 16'd8, 16'd0}),
    .mfu_decomp_bitmap_i      (8'ha5),
    .vfu_cos_sin_lut_i        ({4{16'h0080, 16'h00df}}),
    .noc_allreduce_en_i       (1'b1),
    .ext_sram_valid_i         (access),
    .ext_sram_we_i            (wr),
    .ext_sram_addr_i          (addr),
    .ext_sram_wdata_i         (wd),
    .ext_sram_grant_o         (grant),
    .ext_sram_rvalid_o        (rvalid),
    .ext_sram_rdata_o         (rd),
    .gdram_resp_valid_i       (1'b0),
    .gdram_resp_rdata_i       ('0),
    .c2c_rx_valid_i           (1'b0),
    .c2c_rx_flit_i            ('0),
    .c2c_err_inject_crc_i     (1'b0),
    .c2c_replay_trigger_i     (1'b0),
    .c2c_replay_seq_i         ('0),
    .err_inject_bank_i        ('0),
    .err_inject_mask_i        ('0),
    .chip_ded_err_o           (ded),
    .total_retired_insts_o    (retired_o)
  );
  /* verilator lint_on PINMISSING */
endmodule : mlu_chip_compute_sram_unit

// Epoch-guarded Ring AllReduce rank with exactly-once per-flit accumulation bitmap.
module mlu_stream_ring_rank #(
  parameter int R         = 0,
  parameter int STREAM_ID = 0
) (
  input  logic                clk,
  input  logic                rst_n,
  input  logic                launch_i,
  input  logic                abort_i,
  input  logic [31:0]         tag_i,
  input  logic [3:0]          epoch_i,
  input  logic [7:0][31:0]    data_i,
  output logic [7:0][33:0]    sums_o,
  output logic                done_o,
  output logic                fault_o,
  input  logic                ready_i,
  output logic                tx_o,
  output logic [127:0]        flit_o,
  input  logic                issued_i,
  input  logic                acked_i,
  input  logic                rx_i,
  input  logic [127:0]        in_i,
  output logic                receive_o,
  output logic                dup_acc_blocked_o
);
  localparam logic [3:0] SELF = 4'(R), PREV = 4'((R + 3) % 4), NEXT = 4'((R + 1) % 4);
  logic             busy;
  logic [31:0]      tag_q;
  logic [3:0]       epoch_q;
  logic [2:0]       step_q;
  logic [1:0]       sent_q, got_q, launched_q;
  logic [11:0]      rx_commit_bmap_q;

  wire [1:0] chunk  = 2'(R) - step_q[1:0];
  wire [2:0] rd     = {chunk, launched_q[0]};
  wire [2:0] wr     = {chunk - 2'd1, got_q[0]};
  wire [1:0] ns     = sent_q + 2'(acked_i);
  wire [1:0] ng     = got_q + 2'(rx_i);
  wire [3:0] rx_fidx = {step_q, got_q[0]};
  wire       _unused_ms_in = &{1'b0, in_i[116:96], in_i[59:56]};

  assign tx_o      = busy && (launched_q < 2'd2);
  assign receive_o = busy && (got_q < 2'd2);

  // Header layout matches mlu_reliable_pcs_link CRC-protected format:
  // [127:126]=flit_type, [125]=1, [124:121]=src, [120:117]=dst, [116:96]=PCS seq+CRC,
  // [95:64]=tag, [63:60]=stream_id, [59:56]=dseq(link-owned), [55:52]=op(0=AR),
  // [51:48]=epoch, [47:43]=step, [42:34]={6'd0, rd}, [33:0]=payload
  assign flit_o = {launched_q[0] ? 2'b11 : 2'b01, 1'b1, SELF, NEXT, 21'd0,
                   tag_q, 4'(STREAM_ID), 4'd0, 4'd0, epoch_q,
                   2'b00, step_q, 6'd0, rd, sums_o[rd]};

  wire header_ok = (in_i[127:117] == {got_q[0] ? 2'b11 : 2'b01, 1'b1, PREV, SELF}) &&
                   (in_i[95:64]   == tag_q) &&
                   (in_i[63:60]   == 4'(STREAM_ID)) &&
                   (in_i[55:52]   == 4'd0) &&
                   (in_i[51:48]   == epoch_q) &&
                   (in_i[47:34]   == {2'b00, step_q, 6'd0, wr});

  wire already_committed = rx_commit_bmap_q[rx_fidx];
  assign dup_acc_blocked_o = rx_i && busy && already_committed;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy             <= 1'b0;
      done_o           <= 1'b0;
      fault_o          <= 1'b0;
      step_q           <= 3'd0;
      sent_q           <= 2'd0;
      got_q            <= 2'd0;
      launched_q       <= 2'd0;
      tag_q            <= 32'd0;
      epoch_q          <= 4'd0;
      rx_commit_bmap_q <= 12'd0;
      sums_o           <= '0;
    end else if (abort_i) begin
      busy             <= 1'b0;
      done_o           <= 1'b0;
      step_q           <= 3'd0;
      sent_q           <= 2'd0;
      got_q            <= 2'd0;
      launched_q       <= 2'd0;
      rx_commit_bmap_q <= 12'd0;
    end else if (launch_i) begin
      if (busy || done_o) fault_o <= 1'b1;
      tag_q            <= tag_i;
      epoch_q          <= epoch_i;
      busy             <= 1'b1;
      step_q           <= 3'd0;
      sent_q           <= 2'd0;
      got_q            <= 2'd0;
      launched_q       <= 2'd0;
      rx_commit_bmap_q <= 12'd0;
      for (int j = 0; j < 8; j++) sums_o[j] <= {{2{data_i[j][31]}}, data_i[j]};
    end else begin
      if (done_o && ready_i) done_o <= 1'b0;
      if ((acked_i && !(launched_q > sent_q)) ||
          (rx_i && (!receive_o || !header_ok)))
        fault_o <= 1'b1;
      if (busy) begin
        if (ns == 2'd2 && ng == 2'd2) begin
          launched_q <= 2'd0;
        end else if (issued_i) begin
          launched_q <= launched_q + 2'd1;
        end
        if (rx_i && header_ok && !already_committed) begin
          sums_o[wr]                 <= (step_q < 3'd3) ? (sums_o[wr] + in_i[33:0]) : in_i[33:0];
          rx_commit_bmap_q[rx_fidx]  <= 1'b1;
        end
        sent_q <= ns;
        got_q  <= ng;
        if (ns == 2'd2 && ng == 2'd2) begin
          sent_q <= 2'd0;
          got_q  <= 2'd0;
          if (step_q == 3'd5) begin
            busy   <= 1'b0;
            done_o <= 1'b1;
          end else begin
            step_q <= step_q + 3'd1;
          end
        end
      end
    end
  end
endmodule : mlu_stream_ring_rank
/* verilator lint_on DECLFILENAME */

module mlu_dma_multi_stream #(
  parameter int unsigned NUM_STREAMS    = 4,
  parameter int unsigned WINDOW_DEPTH   = 4,
  parameter bit          ALLOW_OOO      = 1'b1,
  parameter int unsigned TIMEOUT_CYCLES = 8,
  localparam int unsigned SID_W         = (NUM_STREAMS <= 1) ? 1 : $clog2(NUM_STREAMS)
) (
  input  logic                          clk,
  input  logic                          rst_n,
  // Command admission
  input  logic                          valid_i,
  output logic                          ready_o,
  input  logic [31:0]                   tag_i,
  input  logic [7:0][63:0]              features_i,
  input  logic [63:0]                   weights_i,
  input  logic [15:0]                   bias_pair_i,
  // Optional burst-synchronization hold (0 = immediate streaming overlap)
  input  logic                          hold_exchange_i,
  // Physical link fault injection (per directed ring edge 0..3)
  input  logic [3:0]                    up_i,
  input  logic [3:0]                    corrupt_i,
  input  logic [3:0]                    drop_ack_i,
  input  logic [3:0]                    link_reset_i,
  // Result retirement (in-order or out-of-order)
  output logic                          valid_o,
  input  logic                          ready_i,
  output logic [SID_W-1:0]              slot_o,
  output logic [3:0]                    epoch_o,
  output logic [31:0]                   tag_o,
  output logic [3:0][7:0][33:0]         result_o,
  // Telemetry & fault status
  output logic [NUM_STREAMS-1:0]        active_exchange_o,
  output logic [3:0][3:0]               link_used_o,
  output logic [3:0]                    link_tx_o,
  output logic [3:0]                    link_retry_o,
  output logic [3:0]                    link_dup_o,
  output logic [3:0]                    link_stale_o,
  output logic [3:0]                    link_crc_o,
  output logic [3:0]                    link_pcs_reset_o,
  output logic                          fault_o
);

  typedef enum logic [2:0] {
    S_FREE       = 3'd0,
    S_WAIT_COMP  = 3'd1,
    S_COMPUTING  = 3'd2,
    S_READY_EXCH = 3'd3,
    S_EXCHANGE   = 3'd4,
    S_WAIT_SAVE  = 3'd5,
    S_SAVING     = 3'd6,
    S_HOLD       = 3'd7
  } stream_state_e;

  stream_state_e                 state_q       [0:NUM_STREAMS-1];
  logic [3:0]                    epoch_q       [0:NUM_STREAMS-1];
  logic [31:0]                   job_tag_q     [0:NUM_STREAMS-1];
  logic [7:0][63:0]              job_x_q       [0:NUM_STREAMS-1];
  logic [63:0]                   job_w_q       [0:NUM_STREAMS-1];
  logic [15:0]                   job_bias_q    [0:NUM_STREAMS-1];
  logic [3:0][7:0][31:0]         partial_buf_q [0:NUM_STREAMS-1];
  logic [3:0][7:0][33:0]         readback_buf_q[0:NUM_STREAMS-1];

  // Admission round-robin allocator & optional in-order retirement FIFO
  logic [SID_W-1:0]              alloc_ptr_q, comp_rr_q, save_rr_q, ret_rr_q;
  logic [SID_W-1:0]              order_fifo_q  [0:NUM_STREAMS-1];
  logic [SID_W-1:0]              ord_head_q, ord_tail_q;
  logic [SID_W:0]                ord_count_q;

  // Registered stable completion lock (prevents valid_o/tag_o change on stall)
  logic                          hold_lock_valid_q;
  logic [SID_W-1:0]              hold_lock_sid_q;

  // Shared 4-chip physical compute/SRAM arbiter state
  logic                          chip_busy_q;
  logic                          chip_is_save_q;
  logic [SID_W-1:0]              chip_owner_q;

  // Free slot lookup
  logic                          found_free;
  logic [SID_W-1:0]              free_sid;
  logic [SID_W-1:0]              free_idx_c;
  always_comb begin
    found_free = 1'b0;
    free_sid   = alloc_ptr_q;
    free_idx_c = '0;
    for (int off = NUM_STREAMS - 1; off >= 0; off--) begin
      free_idx_c = SID_W'((int'(alloc_ptr_q) + off) % NUM_STREAMS);
      if (state_q[free_idx_c] == S_FREE) begin
        found_free = 1'b1;
        free_sid   = free_idx_c;
      end
    end
  end

  // Next S_WAIT_SAVE and S_WAIT_COMP candidates (round-robin)
  logic                          found_save, found_comp, found_hold;
  logic [SID_W-1:0]              next_save_sid, next_comp_sid, next_hold_sid;
  logic [SID_W-1:0]              rr_si_c, rr_ci_c, rr_hi_c;
  always_comb begin
    found_save    = 1'b0;
    next_save_sid = save_rr_q;
    found_comp    = 1'b0;
    next_comp_sid = comp_rr_q;
    found_hold    = 1'b0;
    next_hold_sid = ret_rr_q;
    rr_si_c       = '0;
    rr_ci_c       = '0;
    rr_hi_c       = '0;
    for (int off = NUM_STREAMS - 1; off >= 0; off--) begin
      rr_si_c = SID_W'((int'(save_rr_q) + off) % NUM_STREAMS);
      rr_ci_c = SID_W'((int'(comp_rr_q) + off) % NUM_STREAMS);
      rr_hi_c = SID_W'((int'(ret_rr_q)  + off) % NUM_STREAMS);
      if (state_q[rr_si_c] == S_WAIT_SAVE) begin found_save = 1'b1; next_save_sid = rr_si_c; end
      if (state_q[rr_ci_c] == S_WAIT_COMP) begin found_comp = 1'b1; next_comp_sid = rr_ci_c; end
      if (state_q[rr_hi_c] == S_HOLD)      begin found_hold = 1'b1; next_hold_sid = rr_hi_c; end
    end
  end

  // Per-stream ring wires and shared physical link wires
  logic [NUM_STREAMS-1:0][3:0]             ring_done, ring_fault, ring_dup_blk;
  logic [NUM_STREAMS-1:0][3:0][7:0][33:0]  ring_sums;
  logic [NUM_STREAMS-1:0]                  ring_launch, ring_take;
  logic [3:0][NUM_STREAMS-1:0]             offer, room, issued, acked, arrival;
  logic [3:0][NUM_STREAMS-1:0][127:0]      packet;
  logic [3:0][127:0]                       delivered;
  logic [3:0]                              link_fault;

  // Physical 4-chip compute/SRAM wires
  logic [3:0][7:0][31:0]                   chip_partial;
  logic [3:0][7:0][33:0]                   chip_readback;
  logic [3:0]                              chip_comp_done, chip_save_done, chip_busy, chip_fault;
  logic [3:0][31:0]                        chip_retired;

  logic start_chip_save, start_chip_comp;
  assign start_chip_save = !chip_busy_q && found_save;
  assign start_chip_comp = !chip_busy_q && !found_save && found_comp;

  // Fault aggregation
  logic any_ring_fault;
  always_comb begin
    any_ring_fault = 1'b0;
    for (int s = 0; s < NUM_STREAMS; s++) begin
      any_ring_fault |= |ring_fault[s];
      active_exchange_o[s] = (state_q[s] == S_EXCHANGE);
      ring_launch[s]       = (state_q[s] == S_READY_EXCH) && !hold_exchange_i;
      ring_take[s]         = (state_q[s] == S_EXCHANGE) && (&ring_done[s]);
    end
  end

  assign fault_o = any_ring_fault || (|chip_fault) || (|link_fault);
  assign ready_o = rst_n && found_free && !fault_o;

  // Stable completion interface
  assign valid_o  = rst_n && hold_lock_valid_q && !fault_o;
  assign slot_o   = hold_lock_sid_q;
  assign epoch_o  = epoch_q[hold_lock_sid_q];
  assign tag_o    = job_tag_q[hold_lock_sid_q];
  assign result_o = readback_buf_q[hold_lock_sid_q];

  wire push = valid_i && ready_o;
  wire pop  = valid_o && ready_i;

  // ---------------------------------------------------------------------------
  // 1. Sequential Controller for All NUM_STREAMS + Shared 4-Chip Arbitrator
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      alloc_ptr_q       <= '0;
      comp_rr_q         <= '0;
      save_rr_q         <= '0;
      ret_rr_q          <= '0;
      ord_head_q        <= '0;
      ord_tail_q        <= '0;
      ord_count_q       <= '0;
      hold_lock_valid_q <= 1'b0;
      hold_lock_sid_q   <= '0;
      chip_busy_q       <= 1'b0;
      chip_is_save_q    <= 1'b0;
      chip_owner_q      <= '0;
      for (int s = 0; s < NUM_STREAMS; s++) begin
        state_q[s]        <= S_FREE;
        epoch_q[s]        <= 4'd0;
        job_tag_q[s]      <= 32'd0;
        job_x_q[s]        <= '0;
        job_w_q[s]        <= 64'd0;
        job_bias_q[s]     <= 16'd0;
        partial_buf_q[s]  <= '0;
        readback_buf_q[s] <= '0;
        order_fifo_q[s]   <= '0;
      end
    end else begin
      // New command admission
      if (push) begin
        state_q[free_sid]    <= S_WAIT_COMP;
        job_tag_q[free_sid]  <= tag_i;
        job_x_q[free_sid]    <= features_i;
        job_w_q[free_sid]    <= weights_i;
        job_bias_q[free_sid] <= bias_pair_i;
        alloc_ptr_q          <= (free_sid == SID_W'(NUM_STREAMS - 1)) ? '0 : (free_sid + 1'b1);
        order_fifo_q[ord_tail_q] <= free_sid;
        ord_tail_q <= (ord_tail_q == SID_W'(NUM_STREAMS - 1)) ? '0 : (ord_tail_q + 1'b1);
      end

      // Shared 4-chip physical engine arbitration (SAVE > COMPUTE)
      if (start_chip_save) begin
        chip_busy_q            <= 1'b1;
        chip_is_save_q         <= 1'b1;
        chip_owner_q           <= next_save_sid;
        state_q[next_save_sid] <= S_SAVING;
        save_rr_q              <= (next_save_sid == SID_W'(NUM_STREAMS - 1)) ? '0 : (next_save_sid + 1'b1);
      end else if (start_chip_comp) begin
        chip_busy_q            <= 1'b1;
        chip_is_save_q         <= 1'b0;
        chip_owner_q           <= next_comp_sid;
        state_q[next_comp_sid] <= S_COMPUTING;
        comp_rr_q              <= (next_comp_sid == SID_W'(NUM_STREAMS - 1)) ? '0 : (next_comp_sid + 1'b1);
      end else if (chip_busy_q) begin
        if (!chip_is_save_q && (&chip_comp_done)) begin
          partial_buf_q[chip_owner_q] <= chip_partial;
          state_q[chip_owner_q]       <= S_READY_EXCH;
          chip_busy_q                 <= 1'b0;
        end else if (chip_is_save_q && (&chip_save_done)) begin
          readback_buf_q[chip_owner_q] <= chip_readback;
          state_q[chip_owner_q]        <= S_HOLD;
          chip_busy_q                  <= 1'b0;
        end
      end

      // Stream exchange launch & completion transitions
      for (int s = 0; s < NUM_STREAMS; s++) begin
        if (ring_launch[s]) state_q[s] <= S_EXCHANGE;
        if (ring_take[s])   state_q[s] <= S_WAIT_SAVE;
      end

      // Completion retirement & stable valid_o lock management
      if (pop) begin
        state_q[hold_lock_sid_q] <= S_FREE;
        epoch_q[hold_lock_sid_q] <= epoch_q[hold_lock_sid_q] + 4'd1;
        hold_lock_valid_q        <= 1'b0;
        if (!ALLOW_OOO) begin
          ord_head_q <= (ord_head_q == SID_W'(NUM_STREAMS - 1)) ? '0 : (ord_head_q + 1'b1);
        end
      end else if (!hold_lock_valid_q) begin
        if (ALLOW_OOO) begin
          if (found_hold) begin
            hold_lock_valid_q <= 1'b1;
            hold_lock_sid_q   <= next_hold_sid;
            ret_rr_q          <= (next_hold_sid == SID_W'(NUM_STREAMS - 1)) ? '0 : (next_hold_sid + 1'b1);
          end
        end else begin
          if ((ord_count_q != '0) && (state_q[order_fifo_q[ord_head_q]] == S_HOLD)) begin
            hold_lock_valid_q <= 1'b1;
            hold_lock_sid_q   <= order_fifo_q[ord_head_q];
          end
        end
      end

      ord_count_q <= ord_count_q + (SID_W+1)'(push) - (SID_W+1)'(pop);
    end
  end

  // ---------------------------------------------------------------------------
  // 2. Instantiate 4 Real Physical MLU Chips (Ranks 0..3)
  // ---------------------------------------------------------------------------
  for (genvar r = 0; r < 4; r++) begin : chip_rank
    wire [7:0][15:0] comp_features;
    for (genvar j = 0; j < 8; j++) begin : feat_slice
      assign comp_features[j] = job_x_q[next_comp_sid][j][16*r +: 16];
    end
    mlu_chip_compute_sram_unit #(.R(r)) u_unit (
      .clk             (clk),
      .rst_n           (rst_n),
      .start_compute_i (start_chip_comp),
      .weight_i        (job_w_q[next_comp_sid][16*r +: 16]),
      .bias_pair_i     (job_bias_q[next_comp_sid]),
      .x_i             (comp_features),
      .partial_o       (chip_partial[r]),
      .compute_done_o  (chip_comp_done[r]),
      .start_save_i    (start_chip_save),
      .save_slot_i     (4'(next_save_sid)),
      .sums_i          (ring_sums[next_save_sid][r]),
      .readback_o      (chip_readback[r]),
      .save_done_o     (chip_save_done[r]),
      .busy_o          (chip_busy[r]),
      .fault_o         (chip_fault[r]),
      .retired_o       (chip_retired[r])
    );
  end

  // ---------------------------------------------------------------------------
  // 3. Instantiate NUM_STREAMS Concurrent Ring AllReduce Rank Engines
  // ---------------------------------------------------------------------------
  for (genvar s = 0; s < NUM_STREAMS; s++) begin : stream
    for (genvar r = 0; r < 4; r++) begin : rank
      localparam int PREV = (r + 3) % 4;
      mlu_stream_ring_rank #(.R(r), .STREAM_ID(s)) u_ring_rank (
        .clk               (clk),
        .rst_n             (rst_n),
        .launch_i          (ring_launch[s]),
        .abort_i           (1'b0),
        .tag_i             (job_tag_q[s]),
        .epoch_i           (epoch_q[s]),
        .data_i            (partial_buf_q[s][r]),
        .sums_o            (ring_sums[s][r]),
        .done_o            (ring_done[s][r]),
        .fault_o           (ring_fault[s][r]),
        .ready_i           (ring_take[s]),
        .tx_o              (offer[r][s]),
        .flit_o            (packet[r][s]),
        .issued_i          (issued[r][s]),
        .acked_i           (acked[r][s]),
        .rx_i              (arrival[PREV][s]),
        .in_i              (delivered[PREV]),
        .receive_o         (room[r][s]),
        .dup_acc_blocked_o (ring_dup_blk[s][r])
      );
    end
  end

  // ---------------------------------------------------------------------------
  // 4. Instantiate 4 Shared Physical Reliable PCS Ring Links (0->1->2->3->0)
  // ---------------------------------------------------------------------------
  for (genvar r = 0; r < 4; r++) begin : hop
    mlu_reliable_pcs_link #(
      .NUM_STREAMS    (NUM_STREAMS),
      .WINDOW_DEPTH   (WINDOW_DEPTH),
      .REPLAY_DEPTH   (16),
      .TIMEOUT_CYCLES (TIMEOUT_CYCLES)
    ) u_link (
      .clk          (clk),
      .rst_n        (rst_n),
      .up_i         (up_i[r]),
      .corrupt_i    (corrupt_i[r]),
      .drop_ack_i   (drop_ack_i[r]),
      .link_reset_i (link_reset_i[r]),
      .offer_i      (offer[r]),
      .room_i       (room[(r + 1) % 4]),
      .words_i      (packet[r]),
      .issued_o     (issued[r]),
      .acked_o      (acked[r]),
      .received_o   (arrival[r]),
      .delivered_o  (delivered[r]),
      .used_o       (link_used_o[r]),
      .wire_o       (link_tx_o[r]),
      .retry_o      (link_retry_o[r]),
      .dup_o        (link_dup_o[r]),
      .stale_o      (link_stale_o[r]),
      .crc_o        (link_crc_o[r]),
      .pcs_reset_o  (link_pcs_reset_o[r]),
      .fault_o      (link_fault[r])
    );
  end

  wire _unused_ok = &{1'b0, chip_busy, chip_retired, ring_dup_blk};

endmodule : mlu_dma_multi_stream
