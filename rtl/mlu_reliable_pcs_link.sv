// =============================================================================
// File: rtl/mlu_reliable_pcs_link.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Scalable Multi-Stream (4/8/16) Shared Physical PCS Link with:
//              - Multi-credit sliding window (WINDOW_DEPTH = 2/4/8)
//              - Age-aware starvation-free dynamic Round-Robin arbitration
//              - Per-stream receiver flow control (eliminates HoL blocking)
//              - Replay owner FIFO tracking across 5-bit PCS sequence wraps
//              - Link-reset-immune 4-bit logical delivery sequence (dseq)
//                decoupled from physical PCS sequence, guaranteeing exactly-once
//                delivery across mid-multi-flit link cuts, PCS hard resets,
//                CRC errors, ACK/NACK drops, timeouts, and stale replays.
// =============================================================================

module mlu_reliable_pcs_link #(
  parameter int unsigned NUM_STREAMS    = 4,
  parameter int unsigned WINDOW_DEPTH   = 4,
  parameter int unsigned REPLAY_DEPTH   = 16,
  parameter int unsigned TIMEOUT_CYCLES = 8,
  parameter int unsigned AGE_BOOST_LIM  = 6,
  localparam int unsigned SID_W         = (NUM_STREAMS <= 1) ? 1 : $clog2(NUM_STREAMS),
  localparam int unsigned WIN_W         = (WINDOW_DEPTH <= 1) ? 1 : $clog2(WINDOW_DEPTH)
) (
  input  logic                                clk,
  input  logic                                rst_n,

  // Physical Channel & Fault Injection Controls
  input  logic                                up_i,
  input  logic                                corrupt_i,
  input  logic                                drop_ack_i,
  input  logic                                link_reset_i,

  // Multi-Stream TX Offers & Per-Stream RX Room (Credit / Flow Control)
  input  logic [NUM_STREAMS-1:0]              offer_i,
  input  logic [NUM_STREAMS-1:0]              room_i,
  input  logic [NUM_STREAMS-1:0][127:0]       words_i,

  // Per-Stream Grant, Cumulative Retirement ACK, & Exactly-Once RX Delivery
  output logic [NUM_STREAMS-1:0]              issued_o,
  output logic [NUM_STREAMS-1:0]              acked_o,
  output logic [NUM_STREAMS-1:0]              received_o,
  output logic [127:0]                        delivered_o,

  // Status, Window Occupancy & Fault-Recovery Telemetry
  output logic [3:0]                          used_o,
  output logic                                wire_o,
  output logic                                retry_o,
  output logic                                dup_o,
  output logic                                stale_o,
  output logic                                crc_o,
  output logic                                pcs_reset_o,
  output logic                                fault_o
);

  // Compile-time safety assertions on parameter bounds
  if (NUM_STREAMS < 2 || NUM_STREAMS > 16) begin : g_bad_streams
    initial $fatal(1, "NUM_STREAMS must be in [2..16]");
  end
  if (WINDOW_DEPTH < 2 || WINDOW_DEPTH > 8 || (WINDOW_DEPTH & (WINDOW_DEPTH - 1)) != 0) begin : g_bad_win
    initial $fatal(1, "WINDOW_DEPTH must be 2, 4, or 8");
  end
  if (REPLAY_DEPTH < WINDOW_DEPTH || REPLAY_DEPTH > 16) begin : g_bad_rep
    initial $fatal(1, "REPLAY_DEPTH must be in [WINDOW_DEPTH..16]");
  end

  // ---------------------------------------------------------------------------
  // 1. Link-Reset-Immune Logical Sliding Window State (4-bit dseq mod 16)
  // ---------------------------------------------------------------------------
  logic [3:0]              base_dseq_q;      // Oldest unacknowledged dseq
  logic [3:0]              next_dseq_q;      // Next fresh dseq to allocate
  logic [3:0]              send_dseq_q;      // Next dseq to push onto PCS wire
  logic [3:0]              confirmed_dseq_q; // Monotonic confirmed prefix from RX
  logic [3:0]              rx_exp_dseq_q;    // Receiver's next expected logical dseq

  logic [127:0]            win_flit_q  [0:WINDOW_DEPTH-1];
  logic [SID_W-1:0]        win_owner_q [0:WINDOW_DEPTH-1];

  // Registered return path (2-stage pipeline modeling physical ACK latency)
  logic                    ret_valid_q;
  logic [3:0]              ret_dseq_q;

  // Retry / resync watchdog timer and PCS local reset pulse
  logic [7:0]              timer_q;
  logic                    resync_req_q;

  // Age-aware starvation-free Round-Robin arbiter state
  logic [SID_W-1:0]        rr_ptr_q;
  logic [NUM_STREAMS-1:0][3:0] wait_age_q;

  // Derived sliding window occupancy and status
  wire [3:0] in_flight = next_dseq_q - base_dseq_q;
  wire [3:0] unconfirmed_sent = send_dseq_q - base_dseq_q;
  wire       replaying_window = (send_dseq_q != next_dseq_q);
  assign used_o = in_flight;

  // ---------------------------------------------------------------------------
  // 2. Age-Aware Fair Dynamic Arbiter Across NUM_STREAMS
  //    Streams that wait >= AGE_BOOST_LIM cycles receive priority boost to
  //    guarantee bounded latency and zero starvation under heavy contention.
  // ---------------------------------------------------------------------------
  logic [NUM_STREAMS-1:0] eligible_mask;
  logic [NUM_STREAMS-1:0] aged_mask;
  logic                   any_eligible;
  logic                   any_aged;
  logic [SID_W-1:0]       grant_sid;

  // Per-stream credit gate: prevent HoL blocking by allowing admission only
  // if the stream is offering AND receiver currently advertises buffer room.
  // (Streams whose peer has room bypass congested streams cleanly.)
  always_comb begin
    logic [SID_W-1:0] idx;
    idx = '0;
    for (int s = 0; s < NUM_STREAMS; s++) begin
      eligible_mask[s] = offer_i[s] && room_i[s];
      aged_mask[s]     = eligible_mask[s] && (wait_age_q[s] >= 4'(AGE_BOOST_LIM));
    end
    any_eligible = |eligible_mask;
    any_aged     = |aged_mask;

    grant_sid = rr_ptr_q;
    if (any_aged) begin
      for (int off = NUM_STREAMS - 1; off >= 0; off--) begin
        idx = rr_ptr_q + SID_W'(off);
        if (aged_mask[idx]) grant_sid = idx;
      end
    end else if (any_eligible) begin
      for (int off = NUM_STREAMS - 1; off >= 0; off--) begin
        idx = rr_ptr_q + SID_W'(off);
        if (eligible_mask[idx]) grant_sid = idx;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 3. Physical PCS Interface, Logical Header Stamping & Resync Control
  // ---------------------------------------------------------------------------
  logic         pcs_tx_ready;
  logic         pcs_wire_valid;
  logic [127:0] pcs_wire_flit;
  logic         pcs_rx_valid;
  logic [127:0] pcs_rx_flit;
  logic         pcs_ack;
  logic         pcs_nack;
  logic [4:0]   pcs_ack_seq;
  logic [4:0]   pcs_nack_seq;

  wire timeout_hit = (in_flight != 4'd0) && !(|acked_o) && !pcs_wire_valid &&
                     (timer_q == 8'(TIMEOUT_CYCLES - 1));
  // Trigger clean physical PCS resync on explicit link reset OR timeout
  assign pcs_reset_o = link_reset_i || resync_req_q;
  wire link_usable   = rst_n && up_i && !pcs_reset_o;

  // Stamp {stream_id[3:0], dseq[3:0]} into CRC-protected header bits [63:56]
  wire [3:0]   grant_sid_4b = 4'(grant_sid);
  wire [127:0] fresh_src    = words_i[grant_sid];
  wire [127:0] fresh_packet = {fresh_src[127:64], grant_sid_4b, next_dseq_q, fresh_src[55:0]};

  wire can_admit_new = !replaying_window && (in_flight < 4'(WINDOW_DEPTH)) && any_eligible;
  wire pcs_tx_valid  = !pcs_reset_o && (replaying_window || can_admit_new);
  wire [127:0] pcs_tx_flit = replaying_window ? win_flit_q[send_dseq_q[WIN_W-1:0]] : fresh_packet;

  wire issue_new    = pcs_tx_valid && !replaying_window && pcs_tx_ready;
  wire issue_replay = pcs_tx_valid && replaying_window && pcs_tx_ready;

  // ---------------------------------------------------------------------------
  // 4. Receiver Logical Deduplication & Stale Rejection (Reset-Immune)
  // ---------------------------------------------------------------------------
  wire [3:0] rx_sid_4b = pcs_rx_flit[63:60];
  wire [3:0] rx_dseq   = pcs_rx_flit[59:56];
  wire [3:0] rx_diff   = rx_exp_dseq_q - rx_dseq;

  wire rx_sid_valid    = ({1'b0, rx_sid_4b} < 5'(NUM_STREAMS));
  wire rx_is_fresh     = pcs_rx_valid && rx_sid_valid && (rx_diff == 4'd0);
  wire rx_is_dup       = pcs_rx_valid && rx_sid_valid &&
                         (rx_diff >= 4'd1) && (rx_diff <= 4'(WINDOW_DEPTH));
  wire rx_is_stale     = pcs_rx_valid && (!rx_sid_valid || (rx_diff > 4'(WINDOW_DEPTH)));

  // Fresh flits require destination stream room; duplicates/stale are absorbed
  // so physical PCS sequence progresses cleanly and regenerates cumulative ACK.
  wire rx_has_room     = rx_sid_valid ? room_i[rx_sid_4b[SID_W-1:0]] : 1'b0;
  wire pcs_rx_ready    = rx_is_fresh ? rx_has_room : 1'b1;

  wire deliver_fresh   = rx_is_fresh && rx_has_room;
  wire [3:0] next_rx_exp_dseq = deliver_fresh ? (rx_exp_dseq_q + 4'd1) : rx_exp_dseq_q;

  // Feedback arrives synchronously from receiver unless link down or ACK erased
  wire feedback_ok     = pcs_wire_valid && link_usable && !drop_ack_i;
  wire feedback_ack    = feedback_ok && pcs_ack;
  wire feedback_nack   = feedback_ok && pcs_nack;

  // Outputs
  assign issued_o    = issue_new ? ({{(NUM_STREAMS-1){1'b0}}, 1'b1} << grant_sid) : '0;
  assign received_o  = deliver_fresh ? ({{(NUM_STREAMS-1){1'b0}}, 1'b1} << rx_sid_4b[SID_W-1:0]) : '0;
  assign delivered_o = deliver_fresh ? pcs_rx_flit : 128'd0;

  wire can_retire_ack = (confirmed_dseq_q != base_dseq_q);
  assign acked_o      = can_retire_ack ?
                        ({{(NUM_STREAMS-1){1'b0}}, 1'b1} << win_owner_q[base_dseq_q[WIN_W-1:0]]) : '0;

  assign wire_o  = pcs_wire_valid;
  assign retry_o = pcs_wire_valid && !issue_new;
  assign dup_o   = rx_is_dup;
  assign stale_o = rx_is_stale;
  assign crc_o   = pcs_wire_valid && link_usable && corrupt_i;

  // Physical PCS Go-Back-N fast replay on intact NACK (when not resetting)
  wire pcs_fast_replay = !pcs_reset_o && feedback_nack && !rx_is_stale;

  // Monotonic prefix advancement check for registered return receipt
  wire [3:0] ret_adv     = ret_dseq_q - confirmed_dseq_q;
  wire [3:0] ret_max_adv = next_dseq_q - confirmed_dseq_q;
  wire       ret_usable  = ret_valid_q && (ret_adv != 4'd0) && (ret_adv <= ret_max_adv);
  wire [3:0] next_confirmed = ret_usable ? ret_dseq_q : confirmed_dseq_q;
  wire [3:0] cand_send      = send_dseq_q + 4'd1;

  // ---------------------------------------------------------------------------
  // 5. Sequential State Updates (Reset-Immune Logical Window + Arbiter)
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      base_dseq_q      <= 4'd0;
      next_dseq_q      <= 4'd0;
      send_dseq_q      <= 4'd0;
      confirmed_dseq_q <= 4'd0;
      rx_exp_dseq_q    <= 4'd0;
      ret_valid_q      <= 1'b0;
      ret_dseq_q       <= 4'd0;
      timer_q          <= 8'd0;
      resync_req_q     <= 1'b0;
      rr_ptr_q         <= '0;
      fault_o          <= 1'b0;
      for (int s = 0; s < NUM_STREAMS; s++) wait_age_q[s] <= 4'd0;
      for (int w = 0; w < WINDOW_DEPTH; w++) begin
        win_flit_q[w]  <= 128'd0;
        win_owner_q[w] <= '0;
      end
    end else begin
      // Invariant fault monitor: window must never overflow
      if (in_flight > 4'(WINDOW_DEPTH)) fault_o <= 1'b1;

      // Receiver logical sequence advances ONLY on fresh in-order delivery
      if (deliver_fresh) begin
        rx_exp_dseq_q <= rx_exp_dseq_q + 4'd1;
      end

      // Cumulative owner retirement (FIFO order, exact replay-owner tracking)
      if (can_retire_ack) begin
        base_dseq_q <= base_dseq_q + 4'd1;
      end

      // Registered return channel (cleared on local PCS reset to drop partial wire replies)
      if (pcs_reset_o) begin
        ret_valid_q <= 1'b0;
      end else begin
        ret_valid_q <= feedback_ack;
        if (feedback_ack) ret_dseq_q <= next_rx_exp_dseq;
      end

      // Monotonic confirmation advancement
      if (ret_usable) begin
        confirmed_dseq_q <= ret_dseq_q;
      end

      // Resync request pulse on timeout (clears after 1 cycle)
      resync_req_q <= timeout_hit && !pcs_reset_o;

      // Logical TX window admission & replay cursor
      if (pcs_reset_o) begin
        // Local PCS reset: rewind TX cursor to earliest unconfirmed logical flit
        send_dseq_q <= next_confirmed;
        timer_q     <= 8'd0;
      end else begin
        if (issue_new) begin
          win_flit_q[next_dseq_q[WIN_W-1:0]]  <= fresh_packet;
          win_owner_q[next_dseq_q[WIN_W-1:0]] <= grant_sid;
          next_dseq_q <= next_dseq_q + 4'd1;
          send_dseq_q <= send_dseq_q + 4'd1;
          rr_ptr_q    <= (grant_sid == SID_W'(NUM_STREAMS - 1)) ? '0 : (grant_sid + 1'b1);
        end else if (issue_replay) begin
          // Advance replay cursor; if confirmed jumped ahead, skip already-acked slots
          if ((next_confirmed - cand_send) <= (next_dseq_q - cand_send) &&
              (next_confirmed != cand_send)) begin
            send_dseq_q <= next_confirmed;
          end else begin
            send_dseq_q <= cand_send;
          end
        end else if (ret_usable) begin
          // Fast-forward replay cursor past newly confirmed prefix when idle
          if ((next_confirmed - send_dseq_q) <= (next_dseq_q - send_dseq_q) &&
              (next_confirmed != send_dseq_q)) begin
            send_dseq_q <= next_confirmed;
          end
        end

        // Watchdog timer for lost ACK / link blackout / desync recovery
        if ((in_flight == 4'd0) || can_retire_ack || ret_usable || timeout_hit) begin
          timer_q <= 8'd0;
        end else if (timer_q < 8'(TIMEOUT_CYCLES - 1)) begin
          timer_q <= timer_q + 8'd1;
        end
      end

      // Per-stream waiting age update for starvation-free arbitration
      for (int s = 0; s < NUM_STREAMS; s++) begin
        if (issue_new && (grant_sid == SID_W'(s))) begin
          wait_age_q[s] <= 4'd0;
        end else if (eligible_mask[s]) begin
          if (wait_age_q[s] != 4'hF) wait_age_q[s] <= wait_age_q[s] + 4'd1;
        end else begin
          wait_age_q[s] <= 4'd0;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 6. Real Hardware Cambricon C2C SerDes PCS (CRC-16-CCITT + Go-Back-N)
  // ---------------------------------------------------------------------------
  logic [31:0] pcs_crc_err_cnt_unused;
  logic [31:0] pcs_retransmit_cnt_unused;

  mlu_c2c_serdes_pcs #(
    .REPLAY_DEPTH (REPLAY_DEPTH),
    .RX_CAN_STALL (1'b1)
  ) u_pcs (
    .clk              (clk),
    .rst_n            (rst_n && !pcs_reset_o),
    .tx_valid_i       (pcs_tx_valid),
    .tx_ready_o       (pcs_tx_ready),
    .tx_flit_i        (pcs_tx_flit),
    .link_tx_valid_o  (pcs_wire_valid),
    .link_tx_flit_o   (pcs_wire_flit),
    .link_rx_valid_i  (pcs_wire_valid && link_usable),
    .link_rx_flit_i   (pcs_wire_flit),
    .err_inject_crc_i (corrupt_i),
    .rx_valid_o       (pcs_rx_valid),
    .rx_ready_i       (pcs_rx_ready),
    .rx_flit_o        (pcs_rx_flit),
    .ack_valid_o      (pcs_ack),
    .ack_seq_o        (pcs_ack_seq),
    .nack_valid_o     (pcs_nack),
    .nack_seq_o       (pcs_nack_seq),
    .replay_trigger_i (pcs_fast_replay),
    .replay_seq_i     (pcs_nack_seq),
    .crc_err_cnt_o    (pcs_crc_err_cnt_unused),
    .retransmit_cnt_o (pcs_retransmit_cnt_unused)
  );

  wire _unused_ok = &{1'b0, unconfirmed_sent, pcs_ack_seq, fresh_src[63:56],
                      pcs_crc_err_cnt_unused, pcs_retransmit_cnt_unused};

endmodule : mlu_reliable_pcs_link
