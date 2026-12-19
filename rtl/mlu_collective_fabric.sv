// =============================================================================
// File: rtl/mlu_collective_fabric.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 CNCL Hardware)
// Description: Unified Multi-Node (4-Chip OAM & 8-Chip Dual-OAM) Hardware
//              Collective Communication Fabric over Real CRC-16 + Replay +
//              Link-Reset-Resilient PCS Links (mlu_reliable_pcs_link).
//              Supports all 7 CNCL primitives:
//                0: Broadcast     (root -> all ranks, pipelined ring)
//                1: Reduce        (all ranks -> root, SUM / MAX / MIN)
//                2: ReduceScatter (canonical chunk r reduced onto rank r)
//                3: AllGather     (rank r's chunk r gathered to all ranks)
//                4: AllReduce     (ReduceScatter + AllGather, SUM / MAX / MIN)
//                5: AllToAll      (personalized full transpose over ring)
//                6: Barrier       (2-phase gather/release async hardware barrier)
// =============================================================================

/* verilator lint_off DECLFILENAME */
module mlu_coll_rank #(
  parameter int unsigned R           = 0,
  parameter int unsigned NUM_RANKS   = 4,
  parameter int unsigned NUM_ELEMS   = 8,
  localparam int unsigned RANK_W     = $clog2(NUM_RANKS),
  localparam int unsigned CHUNK_ELEMS = NUM_ELEMS / NUM_RANKS
) (
  input  logic                          clk,
  input  logic                          rst_n,
  input  logic                          launch_i,
  input  logic [2:0]                    coll_op_i,
  input  logic [1:0]                    red_func_i, // 0=SUM, 1=MAX, 2=MIN
  input  logic [RANK_W-1:0]             root_i,
  input  logic [31:0]                   tag_i,
  input  logic [3:0]                    epoch_i,
  input  logic                          rank_arrive_i, // For COLL_BARRIER
  input  logic [NUM_ELEMS-1:0][31:0]    data_i,
  output logic [NUM_ELEMS-1:0][33:0]    result_o,
  output logic                          done_o,
  output logic                          fault_o,
  input  logic                          ready_i,
  // Reliable PCS link interface (stream 0 of 2-stream link)
  output logic                          tx_o,
  output logic [127:0]                  flit_o,
  input  logic                          issued_i,
  input  logic                          acked_i,
  input  logic                          rx_i,
  input  logic [127:0]                  in_i,
  output logic                          receive_o
);

  localparam logic [2:0] COLL_BCAST          = 3'd0;
  localparam logic [2:0] COLL_REDUCE         = 3'd1;
  localparam logic [2:0] COLL_REDUCE_SCATTER = 3'd2;
  localparam logic [2:0] COLL_ALLGATHER      = 3'd3;
  localparam logic [2:0] COLL_ALLREDUCE      = 3'd4;
  localparam logic [2:0] COLL_ALLTOALL       = 3'd5;
  localparam logic [2:0] COLL_BARRIER        = 3'd6;

  localparam logic [3:0] SELF = 4'(R);
  localparam logic [3:0] PREV = 4'((R + NUM_RANKS - 1) % NUM_RANKS);
  localparam logic [3:0] NEXT = 4'((R + 1) % NUM_RANKS);

  function automatic logic signed [33:0] apply_reduce(
    input logic [1:0]         rf,
    input logic signed [33:0] a,
    input logic signed [33:0] b
  );
    case (rf)
      2'd1:    apply_reduce = (a >= b) ? a : b; // Signed MAX
      2'd2:    apply_reduce = (a <= b) ? a : b; // Signed MIN
      default: apply_reduce = a + b;            // Signed SUM
    endcase
  endfunction

  logic                          busy_q;
  logic [2:0]                    op_q;
  logic [1:0]                    rf_q;
  logic [RANK_W-1:0]             root_q;
  logic [31:0]                   tag_q;
  logic [3:0]                    epoch_q;
  logic [4:0]                    step_q;
  logic [3:0]                    tx_launched_q, tx_acked_q, rx_cnt_q;
  logic [NUM_ELEMS-1:0][33:0]    src_buf_q;
  logic [CHUNK_ELEMS-1:0][33:0]  fwd_q, nxt_fwd_q;
  // AllToAll round/hop counters
  logic [RANK_W:0]               a2a_k_q, a2a_hop_q;
  // Barrier state
  logic                          bar_arrived_q, bar_phase_q;
  logic                          bar_got_gather_q, bar_got_rel_q;
  logic                          bar_sent_q, bar_acked_q;

  // Derived distance from root (mod NUM_RANKS)
  wire [RANK_W-1:0] dist_root = RANK_W'(R) - root_q;

  // Derived per-operation step metadata
  wire is_rs_phase = (op_q == COLL_REDUCE_SCATTER) ||
                     ((op_q == COLL_ALLREDUCE) && (step_q < 5'(NUM_RANKS - 1)));
  wire [4:0] ag_step_5b = (op_q == COLL_ALLGATHER) ? step_q : (step_q - 5'(NUM_RANKS - 1));
  wire [RANK_W-1:0] rs_tx_chunk = RANK_W'(R) - RANK_W'(1) - step_q[RANK_W-1:0];
  wire [RANK_W-1:0] rs_rx_chunk = RANK_W'(R) - RANK_W'(2) - step_q[RANK_W-1:0];
  wire [RANK_W-1:0] ag_tx_chunk = RANK_W'(R) - ag_step_5b[RANK_W-1:0];
  wire [RANK_W-1:0] ag_rx_chunk = RANK_W'(R) - RANK_W'(1) - ag_step_5b[RANK_W-1:0];

  wire [RANK_W-1:0] a2a_tx_dst  = RANK_W'(R) + a2a_k_q[RANK_W-1:0];
  wire [RANK_W-1:0] a2a_rx_src  = RANK_W'(R) - a2a_k_q[RANK_W-1:0];

  // Combinational TX offer, RX room, payload, and header check
  logic        tx_en_c, rx_en_c;
  logic [33:0] tx_payload_c;
  logic [4:0]  tx_step_c, rx_exp_step_c;
  logic [8:0]  tx_meta_c, rx_exp_meta_c;
  logic [2:0]  tx_elem_idx, rx_elem_idx;

  always_comb begin
    logic [RANK_W-1:0] tc, rc;
    tc            = '0;
    rc            = '0;
    tx_en_c       = 1'b0;
    rx_en_c       = 1'b0;
    tx_payload_c  = 34'd0;
    tx_step_c     = step_q;
    rx_exp_step_c = step_q;
    tx_meta_c     = 9'd0;
    rx_exp_meta_c = 9'd0;
    tx_elem_idx   = 3'd0;
    rx_elem_idx   = 3'd0;

    if (busy_q) begin
      case (op_q)
        COLL_BCAST: begin
          rx_en_c = (dist_root != '0) && (rx_cnt_q < 4'(NUM_ELEMS));
          if (dist_root == '0)
            tx_en_c = (tx_launched_q < 4'(NUM_ELEMS));
          else if (dist_root != RANK_W'(NUM_RANKS - 1))
            tx_en_c = (tx_launched_q < rx_cnt_q);
          tx_elem_idx   = tx_launched_q[2:0];
          rx_elem_idx   = rx_cnt_q[2:0];
          tx_payload_c  = result_o[tx_elem_idx];
          tx_step_c     = 5'd0;
          rx_exp_step_c = 5'd0;
          tx_meta_c     = {6'd0, tx_elem_idx};
          rx_exp_meta_c = {6'd0, rx_elem_idx};
        end

        COLL_REDUCE: begin
          rx_en_c = (dist_root != RANK_W'(1)) && (rx_cnt_q < 4'(NUM_ELEMS));
          if (dist_root == RANK_W'(1))
            tx_en_c = (tx_launched_q < 4'(NUM_ELEMS));
          else if (dist_root != '0)
            tx_en_c = (tx_launched_q < rx_cnt_q);
          tx_elem_idx   = tx_launched_q[2:0];
          rx_elem_idx   = rx_cnt_q[2:0];
          tx_payload_c  = result_o[tx_elem_idx];
          tx_step_c     = 5'd0;
          rx_exp_step_c = 5'd0;
          tx_meta_c     = {6'd0, tx_elem_idx};
          rx_exp_meta_c = {6'd0, rx_elem_idx};
        end

        COLL_REDUCE_SCATTER, COLL_ALLGATHER, COLL_ALLREDUCE: begin
          tc = is_rs_phase ? rs_tx_chunk : ag_tx_chunk;
          rc = is_rs_phase ? rs_rx_chunk : ag_rx_chunk;
          tx_en_c       = (tx_launched_q < 4'(CHUNK_ELEMS));
          rx_en_c       = (rx_cnt_q < 4'(CHUNK_ELEMS));
          tx_elem_idx   = 3'({3'b0, tc} * 5'(CHUNK_ELEMS) + {1'b0, tx_launched_q});
          rx_elem_idx   = 3'({3'b0, rc} * 5'(CHUNK_ELEMS) + {1'b0, rx_cnt_q});
          tx_payload_c  = result_o[tx_elem_idx];
          tx_step_c     = step_q;
          rx_exp_step_c = step_q;
          tx_meta_c     = {6'd0, tx_elem_idx};
          rx_exp_meta_c = {6'd0, rx_elem_idx};
        end

        COLL_ALLTOALL: begin
          tx_en_c       = (tx_launched_q < 4'(CHUNK_ELEMS));
          rx_en_c       = (rx_cnt_q < 4'(CHUNK_ELEMS));
          tx_elem_idx   = 3'({3'b0, a2a_tx_dst} * 5'(CHUNK_ELEMS) + {1'b0, tx_launched_q});
          rx_elem_idx   = 3'({3'b0, a2a_rx_src} * 5'(CHUNK_ELEMS) + {1'b0, rx_cnt_q});
          tx_payload_c  = (a2a_hop_q == '0) ? src_buf_q[tx_elem_idx]
                                            : fwd_q[tx_launched_q[$clog2(CHUNK_ELEMS > 1 ? CHUNK_ELEMS : 2)-1:0]];
          tx_step_c     = step_q;
          rx_exp_step_c = step_q;
          tx_meta_c     = {5'(a2a_k_q), tx_launched_q};
          rx_exp_meta_c = {5'(a2a_k_q), rx_cnt_q};
        end

        COLL_BARRIER: begin
          if (!bar_phase_q) begin
            // Phase 0: Gather token around ring
            rx_en_c = !bar_got_gather_q;
            if (R == 0)
              tx_en_c = bar_arrived_q && !bar_sent_q;
            else
              tx_en_c = bar_arrived_q && bar_got_gather_q && !bar_sent_q;
            tx_step_c     = 5'd0;
            rx_exp_step_c = 5'd0;
            tx_meta_c     = 9'h0B0;
            rx_exp_meta_c = 9'h0B0;
            tx_payload_c  = 34'h1_BA44_0000;
          end else begin
            // Phase 1: Release token from rank 0 to rank NUM_RANKS-1
            rx_en_c = (R != 0) && !bar_got_rel_q;
            if (R == 0)
              tx_en_c = !bar_sent_q;
            else if (R < NUM_RANKS - 1)
              tx_en_c = bar_got_rel_q && !bar_sent_q;
            else
              tx_en_c = 1'b0;
            tx_step_c     = 5'd1;
            rx_exp_step_c = 5'd1;
            tx_meta_c     = 9'h0B1;
            rx_exp_meta_c = 9'h0B1;
            tx_payload_c  = 34'h1_BA44_0001;
          end
        end

        default: ;
      endcase
    end
  end

  assign tx_o      = tx_en_c;
  assign receive_o = rx_en_c;

  // Pack 128-bit flit matching mlu_reliable_pcs_link CRC-protected format
  assign flit_o = {2'b00, 1'b1, SELF, NEXT, 21'd0,
                   tag_q, 4'd0, 4'd0, {1'b0, op_q}, epoch_q,
                   tx_step_c, tx_meta_c, tx_payload_c};

  wire header_ok = (in_i[127:117] == {2'b00, 1'b1, PREV, SELF}) &&
                   (in_i[95:64]   == tag_q) &&
                   (in_i[55:52]   == {1'b0, op_q}) &&
                   (in_i[51:48]   == epoch_q) &&
                   (in_i[47:43]   == rx_exp_step_c) &&
                   (in_i[42:34]   == rx_exp_meta_c);

  wire [3:0] next_tx_ack = tx_acked_q + 4'(acked_i);
  wire [3:0] next_rx_cnt = rx_cnt_q   + 4'(rx_i);
  wire b_rx_done = (op_q == COLL_BCAST) ? ((dist_root == '0) || (next_rx_cnt == 4'(NUM_ELEMS)))
                                        : ((dist_root == RANK_W'(1)) || (next_rx_cnt == 4'(NUM_ELEMS)));
  wire b_tx_done = (op_q == COLL_BCAST) ? ((dist_root == RANK_W'(NUM_RANKS - 1)) || (next_tx_ack == 4'(NUM_ELEMS)))
                                        : ((dist_root == '0) || (next_tx_ack == 4'(NUM_ELEMS)));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy_q           <= 1'b0;
      op_q             <= 3'd0;
      rf_q             <= 2'd0;
      root_q           <= '0;
      tag_q            <= 32'd0;
      epoch_q          <= 4'd0;
      step_q           <= 5'd0;
      tx_launched_q    <= 4'd0;
      tx_acked_q       <= 4'd0;
      rx_cnt_q         <= 4'd0;
      a2a_k_q          <= '0;
      a2a_hop_q        <= '0;
      bar_arrived_q    <= 1'b0;
      bar_phase_q      <= 1'b0;
      bar_got_gather_q <= 1'b0;
      bar_got_rel_q    <= 1'b0;
      bar_sent_q       <= 1'b0;
      bar_acked_q      <= 1'b0;
      done_o           <= 1'b0;
      fault_o          <= 1'b0;
      result_o         <= '0;
      src_buf_q        <= '0;
      fwd_q            <= '0;
      nxt_fwd_q        <= '0;
    end else if (launch_i) begin
      if (busy_q || done_o) fault_o <= 1'b1;
      busy_q           <= 1'b1;
      op_q             <= coll_op_i;
      rf_q             <= red_func_i;
      root_q           <= root_i;
      tag_q            <= tag_i;
      epoch_q          <= epoch_i;
      step_q           <= 5'd0;
      tx_launched_q    <= 4'd0;
      tx_acked_q       <= 4'd0;
      rx_cnt_q         <= 4'd0;
      a2a_k_q          <= (RANK_W+1)'(1);
      a2a_hop_q        <= '0;
      bar_arrived_q    <= rank_arrive_i;
      bar_phase_q      <= 1'b0;
      bar_got_gather_q <= 1'b0;
      bar_got_rel_q    <= 1'b0;
      bar_sent_q       <= 1'b0;
      bar_acked_q      <= 1'b0;
      done_o           <= 1'b0;
      for (int e = 0; e < NUM_ELEMS; e++) begin
        src_buf_q[e] <= {{2{data_i[e][31]}}, data_i[e]};
        result_o[e]  <= {{2{data_i[e][31]}}, data_i[e]};
      end
    end else begin
      if (done_o && ready_i) done_o <= 1'b0;
      if (rx_i && (!receive_o || !header_ok)) fault_o <= 1'b1;

      if (busy_q) begin
        case (op_q)
          COLL_BCAST, COLL_REDUCE: begin
            if (issued_i) tx_launched_q <= tx_launched_q + 4'd1;
            tx_acked_q <= next_tx_ack;
            rx_cnt_q   <= next_rx_cnt;
            if (rx_i && header_ok) begin
              if (op_q == COLL_BCAST)
                result_o[rx_elem_idx] <= in_i[33:0];
              else
                result_o[rx_elem_idx] <= apply_reduce(rf_q, result_o[rx_elem_idx], in_i[33:0]);
            end
            if (b_rx_done && b_tx_done) begin
              busy_q <= 1'b0;
              done_o <= 1'b1;
            end
          end

          COLL_REDUCE_SCATTER, COLL_ALLGATHER, COLL_ALLREDUCE: begin
            if (rx_i && header_ok) begin
              if (is_rs_phase)
                result_o[rx_elem_idx] <= apply_reduce(rf_q, result_o[rx_elem_idx], in_i[33:0]);
              else
                result_o[rx_elem_idx] <= in_i[33:0];
            end
            if ((next_tx_ack == 4'(CHUNK_ELEMS)) && (next_rx_cnt == 4'(CHUNK_ELEMS))) begin
              tx_launched_q <= 4'd0;
              tx_acked_q    <= 4'd0;
              rx_cnt_q      <= 4'd0;
              if (((op_q == COLL_ALLREDUCE) && (step_q == 5'(2 * NUM_RANKS - 3))) ||
                  ((op_q != COLL_ALLREDUCE) && (step_q == 5'(NUM_RANKS - 2)))) begin
                busy_q <= 1'b0;
                done_o <= 1'b1;
              end else begin
                step_q <= step_q + 5'd1;
              end
            end else begin
              if (issued_i) tx_launched_q <= tx_launched_q + 4'd1;
              tx_acked_q <= next_tx_ack;
              rx_cnt_q   <= next_rx_cnt;
            end
          end

          COLL_ALLTOALL: begin
            if (rx_i && header_ok) begin
              if (a2a_hop_q == (a2a_k_q - (RANK_W+1)'(1)))
                result_o[rx_elem_idx] <= in_i[33:0];
              else
                nxt_fwd_q[rx_cnt_q[$clog2(CHUNK_ELEMS > 1 ? CHUNK_ELEMS : 2)-1:0]] <= in_i[33:0];
            end
            if ((next_tx_ack == 4'(CHUNK_ELEMS)) && (next_rx_cnt == 4'(CHUNK_ELEMS))) begin
              tx_launched_q <= 4'd0;
              tx_acked_q    <= 4'd0;
              rx_cnt_q      <= 4'd0;
              step_q        <= step_q + 5'd1;
              for (int l = 0; l < CHUNK_ELEMS; l++) begin
                fwd_q[l] <= (rx_i && header_ok && (rx_cnt_q == 4'(l))) ? in_i[33:0] : nxt_fwd_q[l];
              end
              if (a2a_hop_q == (a2a_k_q - (RANK_W+1)'(1))) begin
                a2a_hop_q <= '0;
                if (a2a_k_q == (RANK_W+1)'(NUM_RANKS - 1)) begin
                  busy_q <= 1'b0;
                  done_o <= 1'b1;
                end else begin
                  a2a_k_q <= a2a_k_q + (RANK_W+1)'(1);
                end
              end else begin
                a2a_hop_q <= a2a_hop_q + (RANK_W+1)'(1);
              end
            end else begin
              if (issued_i) tx_launched_q <= tx_launched_q + 4'd1;
              tx_acked_q <= next_tx_ack;
              rx_cnt_q   <= next_rx_cnt;
            end
          end

          COLL_BARRIER: begin
            if (rank_arrive_i) bar_arrived_q <= 1'b1;
            if (!bar_phase_q) begin
              if (rx_i && header_ok) bar_got_gather_q <= 1'b1;
              if (issued_i)          bar_sent_q       <= 1'b1;
              if (acked_i)           bar_acked_q      <= 1'b1;
              if ((bar_got_gather_q || (rx_i && header_ok)) && (bar_acked_q || acked_i)) begin
                bar_phase_q <= 1'b1;
                bar_sent_q  <= 1'b0;
                bar_acked_q <= 1'b0;
              end
            end else begin
              if (rx_i && header_ok) bar_got_rel_q <= 1'b1;
              if (issued_i)          bar_sent_q    <= 1'b1;
              if (acked_i)           bar_acked_q   <= 1'b1;
              if ((R == 0 && (bar_acked_q || acked_i)) ||
                  (R > 0 && R < NUM_RANKS - 1 && (bar_got_rel_q || (rx_i && header_ok)) && (bar_acked_q || acked_i)) ||
                  (R == NUM_RANKS - 1 && (bar_got_rel_q || (rx_i && header_ok)))) begin
                busy_q <= 1'b0;
                done_o <= 1'b1;
              end
            end
          end

          default: fault_o <= 1'b1;
        endcase
      end
    end
  end
  wire _unused_rank_ok = &{1'b0, in_i[116:96], in_i[63:56], ag_step_5b[4:RANK_W]};
endmodule : mlu_coll_rank
/* verilator lint_on DECLFILENAME */

module mlu_collective_fabric #(
  parameter int unsigned NUM_RANKS      = 4,
  parameter int unsigned NUM_ELEMS      = 8,
  parameter int unsigned WINDOW_DEPTH   = 4,
  parameter int unsigned REPLAY_DEPTH   = 16,
  parameter int unsigned TIMEOUT_CYCLES = 8,
  localparam int unsigned RANK_W        = $clog2(NUM_RANKS)
) (
  input  logic                                    clk,
  input  logic                                    rst_n,
  input  logic                                    valid_i,
  output logic                                    ready_o,
  input  logic [2:0]                              coll_op_i,
  input  logic [1:0]                              red_func_i,
  input  logic [RANK_W-1:0]                       root_i,
  input  logic [31:0]                             tag_i,
  input  logic [NUM_RANKS-1:0]                    rank_arrive_i,
  input  logic [NUM_RANKS-1:0][NUM_ELEMS-1:0][31:0] data_i,
  // Per-link physical fault injection (for NUM_RANKS=8, links 3 and 7 are inter-OAM!)
  input  logic [NUM_RANKS-1:0]                    up_i,
  input  logic [NUM_RANKS-1:0]                    corrupt_i,
  input  logic [NUM_RANKS-1:0]                    drop_ack_i,
  input  logic [NUM_RANKS-1:0]                    link_reset_i,
  // Outputs
  input  logic [NUM_RANKS-1:0]                    ready_i,
  output logic [NUM_RANKS-1:0]                    valid_o,
  output logic [31:0]                             tag_o,
  output logic [3:0]                              epoch_o,
  output logic [NUM_RANKS-1:0][NUM_ELEMS-1:0][33:0] result_o,
  output logic [NUM_RANKS-1:0]                    tx_o,
  output logic [NUM_RANKS-1:0]                    rx_o,
  output logic [NUM_RANKS-1:0]                    retry_o,
  output logic [NUM_RANKS-1:0]                    dup_o,
  output logic [NUM_RANKS-1:0]                    crc_o,
  output logic [NUM_RANKS-1:0]                    pcs_reset_o,
  output logic                                    fault_o
);

  logic [NUM_RANKS-1:0]          active_q, rank_fault, link_fault;
  logic [NUM_RANKS-1:0]          offer, room, issued, acked;
  logic [NUM_RANKS-1:0][127:0]   packet, delivered;
  logic [3:0]                    epoch_q;

  assign fault_o = (|rank_fault) || (|link_fault);
  assign ready_o = rst_n && !(|active_q) && !fault_o;
  assign epoch_o = epoch_q;

  wire launch = valid_i && ready_o;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      active_q <= '0;
      tag_o    <= 32'd0;
      epoch_q  <= 4'd0;
    end else if (launch) begin
      active_q <= '1;
      tag_o    <= tag_i;
    end else begin
      active_q <= active_q & ~(valid_o & ready_i);
      if ((|active_q) && ((active_q & ~(valid_o & ready_i)) == '0)) begin
        epoch_q <= epoch_q + 4'd1;
      end
    end
  end

  for (genvar r = 0; r < NUM_RANKS; r++) begin : node
    localparam int NEXT = (r + 1) % NUM_RANKS;
    localparam int PREV = (r + NUM_RANKS - 1) % NUM_RANKS;

    mlu_coll_rank #(
      .R         (r),
      .NUM_RANKS (NUM_RANKS),
      .NUM_ELEMS (NUM_ELEMS)
    ) u_rank (
      .clk           (clk),
      .rst_n         (rst_n),
      .launch_i      (launch),
      .coll_op_i     (coll_op_i),
      .red_func_i    (red_func_i),
      .root_i        (root_i),
      .tag_i         (tag_i),
      .epoch_i       (epoch_q),
      .rank_arrive_i (rank_arrive_i[r]),
      .data_i        (data_i[r]),
      .result_o      (result_o[r]),
      .done_o        (valid_o[r]),
      .fault_o       (rank_fault[r]),
      .ready_i       (ready_i[r]),
      .tx_o          (offer[r]),
      .flit_o        (packet[r]),
      .issued_i      (issued[r]),
      .acked_i       (acked[r]),
      .rx_i          (rx_o[PREV]),
      .in_i          (delivered[PREV]),
      .receive_o     (room[r])
    );

    wire [1:0] link_issued, link_acked, link_rx;
    wire [3:0] link_used_unused;
    wire       link_stale_unused;
    assign issued[r] = link_issued[0];
    assign acked[r]  = link_acked[0];
    assign rx_o[r]   = link_rx[0];

    mlu_reliable_pcs_link #(
      .NUM_STREAMS    (2),
      .WINDOW_DEPTH   (WINDOW_DEPTH),
      .REPLAY_DEPTH   (REPLAY_DEPTH),
      .TIMEOUT_CYCLES (TIMEOUT_CYCLES)
    ) u_link (
      .clk          (clk),
      .rst_n        (rst_n),
      .up_i         (up_i[r]),
      .corrupt_i    (corrupt_i[r]),
      .drop_ack_i   (drop_ack_i[r]),
      .link_reset_i (link_reset_i[r]),
      .offer_i      ({1'b0, offer[r]}),
      .room_i       ({1'b0, room[NEXT]}),
      .words_i      ({128'd0, packet[r]}),
      .issued_o     (link_issued),
      .acked_o      (link_acked),
      .received_o   (link_rx),
      .delivered_o  (delivered[r]),
      .used_o       (link_used_unused),
      .wire_o       (tx_o[r]),
      .retry_o      (retry_o[r]),
      .dup_o        (dup_o[r]),
      .stale_o      (link_stale_unused),
      .crc_o        (crc_o[r]),
      .pcs_reset_o  (pcs_reset_o[r]),
      .fault_o      (link_fault[r])
    );

    wire _unused_link_r = &{1'b0, link_issued[1], link_acked[1], link_rx[1],
                            link_used_unused, link_stale_unused};
  end
endmodule : mlu_collective_fabric
