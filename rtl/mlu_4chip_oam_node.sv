// =============================================================================
// File: rtl/mlu_4chip_oam_node.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Stage 18 — Multi-Chiplet 4-Way MLU-Link OAM Server Node
//              integrating 4 Cambricon Siyuan 590/690 Node Slices connected in a
//              Bidirectional MLU-Link Ring + Diagonal Butterfly Topology (512 GB/s):
//              - 4x mlu_link_noc_router (ROUTER_ID = 0, 1, 2, 3)
//              - 4x mlu_c2c_serdes_pcs (CRC-16-CCITT & Go-Back-N Link Replay)
//              - Hardware Collective Ring AllReduce (3-hop pipelined) &
//                Butterfly AllReduce (2-hop distance-halving/doubling) Engine.
// =============================================================================
`include "mlu_pkg.sv"

module mlu_4chip_oam_node #(
  parameter int unsigned NUM_CHIPS        = 4,
  parameter int unsigned PCS_REPLAY_DEPTH = 8,
  parameter bit LINK_GUARD = 0,
  parameter bit ACK_ERASURE = 0
) (
  input  logic                         clk_i,
  input  logic                         rst_ni,

  // ---------------------------------------------------------------------------
  // 1. Hardware Collective Ring / Butterfly AllReduce Interface
  //    allreduce_mode_i: 1'b0 = 3-Hop Ring AllReduce (0->1->2->3->0)
  //                      1'b1 = 2-Hop Butterfly AllReduce ((0<->1,2<->3) then (0<->2,1<->3))
  // ---------------------------------------------------------------------------
  input  logic                         allreduce_start_i,
  input  logic                         allreduce_mode_i,
  input  logic [NUM_CHIPS-1:0][63:0]   local_grad_i,
  output logic [NUM_CHIPS-1:0]         allreduce_done_o,
  output logic [NUM_CHIPS-1:0][63:0]   final_allreduce_sum_o,
  output logic                         allreduce_busy_o,
  output logic [2:0]                   allreduce_hops_taken_o,

  // ---------------------------------------------------------------------------
  // 2. Per-Chip Local MLU-Link NoC Flit Injection & Ejection Ports
  // ---------------------------------------------------------------------------
  input  logic [NUM_CHIPS-1:0]         chip_tx_valid_i,
  output logic [NUM_CHIPS-1:0]         chip_tx_ready_o,
  input  logic [NUM_CHIPS-1:0][127:0]  chip_tx_flit_i,

  output logic [NUM_CHIPS-1:0]         chip_rx_valid_o,
  input  logic [NUM_CHIPS-1:0]         chip_rx_ready_i,
  output logic [NUM_CHIPS-1:0][127:0]  chip_rx_flit_o,

  // ---------------------------------------------------------------------------
  // 3. Inter-Chip C2C SerDes Link Fault Injection & Handshake Telemetry
  // ---------------------------------------------------------------------------
  input  logic [NUM_CHIPS-1:0]         link_err_inject_i,
  output logic [NUM_CHIPS-1:0]         link_ack_valid_o,
  output logic [NUM_CHIPS-1:0]         link_nack_valid_o,

  // ---------------------------------------------------------------------------
  // 4. Node-Wide Aggregated Performance & RAS Telemetry Counters
  // ---------------------------------------------------------------------------
  output logic [31:0]                  total_routed_flits_o,
  output logic [31:0]                  total_crc_errs_o,
  output logic [31:0]                  total_retransmits_o,
  output logic [31:0]                  collective_completed_cnt_o,
  input logic [NUM_CHIPS-1:0] link_down_i,link_locked_i,
  output logic [NUM_CHIPS-1:0] isolated_o,pcs_reset_o,
  output logic [NUM_CHIPS-1:0][31:0] recoveries_o,discards_o,
  input logic [NUM_CHIPS-1:0] drop_ack_i,
  output logic [NUM_CHIPS-1:0] duplicate_o
);
  if(ACK_ERASURE && !LINK_GUARD) begin : gen_chk_guard
    initial $fatal(1,"ACK erasures require a retained replay slot");
  end
  wire _unused_oam_ctrl = &{1'b0, link_down_i, link_locked_i, drop_ack_i};

  localparam logic [31:0] AR_MAGIC_ADDR = 32'hA11E_D0CE;

  // ---------------------------------------------------------------------------
  // Internal Per-Chip Router & C2C SerDes Interconnect Signals
  // ---------------------------------------------------------------------------
  logic [NUM_CHIPS-1:0][4:0]        rtr_in_valid;
  logic [NUM_CHIPS-1:0][4:0]        rtr_in_ready;
  logic [NUM_CHIPS-1:0][4:0][127:0] rtr_in_flit;

  logic [NUM_CHIPS-1:0][4:0]        rtr_out_valid;
  logic [NUM_CHIPS-1:0][4:0]        rtr_out_ready;
  logic [NUM_CHIPS-1:0][4:0][127:0] rtr_out_flit;

  logic [NUM_CHIPS-1:0][31:0]       rtr_routed_cnt;
  logic [NUM_CHIPS-1:0][31:0]       rtr_vc1_cnt;

  logic [NUM_CHIPS-1:0]             pcs_tx_valid;
  logic [NUM_CHIPS-1:0]             pcs_tx_ready;
  logic [NUM_CHIPS-1:0][127:0]      pcs_tx_flit;

  logic [NUM_CHIPS-1:0]             pcs_link_valid;
  logic [NUM_CHIPS-1:0][127:0]      pcs_link_flit;

  logic [NUM_CHIPS-1:0]             pcs_rx_valid;
  logic [NUM_CHIPS-1:0][127:0]      pcs_rx_flit;

  logic [NUM_CHIPS-1:0][4:0]        pcs_ack_seq;
  logic [NUM_CHIPS-1:0][4:0]        pcs_nack_seq;
  logic [NUM_CHIPS-1:0][31:0]       pcs_crc_err_cnt;
  logic [NUM_CHIPS-1:0][31:0]       pcs_retransmit_cnt;
  // ---------------------------------------------------------------------------
  // 5. Hardware Collective Ring (3-Hop) & Butterfly (2-Hop) AllReduce Engine
  // ---------------------------------------------------------------------------
  logic                         ar_busy_q;
  logic                         ar_mode_q;
  logic [2:0]                   ar_step_q;
  logic [NUM_CHIPS-1:0][63:0]   ar_acc_q;
  logic [NUM_CHIPS-1:0][63:0]   ar_pipe_q;
  logic                         ar_link_stall;
  // Stall collective step by 1 cycle if any C2C link has a transient CRC fault
  // or is actively retransmitting from its Go-Back-N replay buffer
  logic [NUM_CHIPS-1:0] usable,pcs_ready;
  assign ar_link_stall    = (|link_err_inject_i) || (| (~pcs_tx_ready));
  assign allreduce_busy_o = ar_busy_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ar_busy_q                  <= 1'b0;
      ar_mode_q                  <= 1'b0;
      ar_step_q                  <= 3'd0;
      allreduce_done_o           <= '0;
      final_allreduce_sum_o      <= '0;
      allreduce_hops_taken_o     <= 3'd0;
      collective_completed_cnt_o <= 32'd0;
      for (int c = 0; c < NUM_CHIPS; c++) begin
        ar_acc_q[c]  <= 64'd0;
        ar_pipe_q[c] <= 64'd0;
      end
    end else begin
      if (allreduce_start_i && !ar_busy_q) begin
        ar_busy_q        <= 1'b1;
        ar_mode_q        <= allreduce_mode_i;
        ar_step_q        <= 3'd0;
        allreduce_done_o <= '0;
        for (int c = 0; c < NUM_CHIPS; c++) begin
          ar_acc_q[c]  <= local_grad_i[c];
          ar_pipe_q[c] <= local_grad_i[c];
        end
      end else if (ar_busy_q && !ar_link_stall) begin
        if (ar_mode_q == 1'b0) begin
          // Mode 0: 3-Hop Pipelined Ring AllReduce (0 -> 1 -> 2 -> 3 -> 0)
          ar_pipe_q[0] <= ar_pipe_q[3];
          ar_pipe_q[1] <= ar_pipe_q[0];
          ar_pipe_q[2] <= ar_pipe_q[1];
          ar_pipe_q[3] <= ar_pipe_q[2];

          ar_acc_q[0]  <= ar_acc_q[0] + ar_pipe_q[3];
          ar_acc_q[1]  <= ar_acc_q[1] + ar_pipe_q[0];
          ar_acc_q[2]  <= ar_acc_q[2] + ar_pipe_q[1];
          ar_acc_q[3]  <= ar_acc_q[3] + ar_pipe_q[2];

          if (ar_step_q == 3'd2) begin
            ar_busy_q                  <= 1'b0;
            allreduce_done_o           <= 4'b1111;
            allreduce_hops_taken_o     <= 3'd3;
            collective_completed_cnt_o <= collective_completed_cnt_o + 32'd1;
            final_allreduce_sum_o[0]   <= ar_acc_q[0] + ar_pipe_q[3];
            final_allreduce_sum_o[1]   <= ar_acc_q[1] + ar_pipe_q[0];
            final_allreduce_sum_o[2]   <= ar_acc_q[2] + ar_pipe_q[1];
            final_allreduce_sum_o[3]   <= ar_acc_q[3] + ar_pipe_q[2];
          end else begin
            ar_step_q <= ar_step_q + 3'd1;
          end
        end else begin
          // Mode 1: 2-Hop Butterfly AllReduce (Stage 0: XOR-1, Stage 1: XOR-2)
          if (ar_step_q == 3'd0) begin
            ar_acc_q[0]  <= ar_acc_q[0] + ar_acc_q[1];
            ar_acc_q[1]  <= ar_acc_q[1] + ar_acc_q[0];
            ar_acc_q[2]  <= ar_acc_q[2] + ar_acc_q[3];
            ar_acc_q[3]  <= ar_acc_q[3] + ar_acc_q[2];
            ar_pipe_q[0] <= ar_acc_q[0] + ar_acc_q[1];
            ar_pipe_q[1] <= ar_acc_q[1] + ar_acc_q[0];
            ar_pipe_q[2] <= ar_acc_q[2] + ar_acc_q[3];
            ar_pipe_q[3] <= ar_acc_q[3] + ar_acc_q[2];
            ar_step_q    <= 3'd1;
          end else begin
            ar_acc_q[0]                <= ar_acc_q[0] + ar_acc_q[2];
            ar_acc_q[1]                <= ar_acc_q[1] + ar_acc_q[3];
            ar_acc_q[2]                <= ar_acc_q[2] + ar_acc_q[0];
            ar_acc_q[3]                <= ar_acc_q[3] + ar_acc_q[1];
            ar_busy_q                  <= 1'b0;
            allreduce_done_o           <= 4'b1111;
            allreduce_hops_taken_o     <= 3'd2;
            collective_completed_cnt_o <= collective_completed_cnt_o + 32'd1;
            final_allreduce_sum_o[0]   <= ar_acc_q[0] + ar_acc_q[2];
            final_allreduce_sum_o[1]   <= ar_acc_q[1] + ar_acc_q[3];
            final_allreduce_sum_o[2]   <= ar_acc_q[2] + ar_acc_q[0];
            final_allreduce_sum_o[3]   <= ar_acc_q[3] + ar_acc_q[1];
          end
        end
      end
    end
  end
  // ---------------------------------------------------------------------------
  // 6. Bidirectional MLU-Link Ring + Diagonal Butterfly Topology Interconnect
  // ---------------------------------------------------------------------------
  genvar g;
  generate
    for (g = 0; g < NUM_CHIPS; g++) begin : gen_oam_chip_slice
      localparam int NEXT = (g + 1) % NUM_CHIPS;
      localparam int DIAG = g ^ 2;
      localparam int RING_PORT = (g == 3) ? 2 : 1;
      logic ring_valid, west_valid, select_west, fifo_space, grant_tx;
      logic packet_open_q, packet_west_q;
      logic prefer_west_q, replay_unicast_q;
      logic [127:0] ring_flit, west_flit;
      logic ring_is_wrap;

      assign rtr_in_valid[g][0] = chip_tx_valid_i[g];
      assign rtr_in_flit[g][0] = chip_tx_flit_i[g];
      assign chip_tx_ready_o[g] = rtr_in_ready[g][0];
      assign rtr_in_valid[g][2] = 1'b0;
      assign rtr_in_flit[g][2] = '0;

      mlu_oam_flit_fifo ejection (
        .clk(clk_i), .rst_n(rst_ni),
        .in_valid(rtr_out_valid[g][0]), .in_ready(rtr_out_ready[g][0]), .in_data(rtr_out_flit[g][0]),
        .out_valid(chip_rx_valid_o[g]), .out_ready(chip_rx_ready_i[g]), .out_data(chip_rx_flit_o[g])
      );
      mlu_oam_flit_fifo diagonal (
        .clk(clk_i), .rst_n(rst_ni),
        .in_valid(rtr_out_valid[g][3]), .in_ready(rtr_out_ready[g][3]),
        .in_data({rtr_out_flit[g][3][127:121], 2'b00, rtr_out_flit[g][3][118:0]}),
        .out_valid(rtr_in_valid[DIAG][3]), .out_ready(rtr_in_ready[DIAG][3]), .out_data(rtr_in_flit[DIAG][3])
      );

      assign ring_flit = rtr_out_flit[g][RING_PORT];
      assign west_flit = {rtr_out_flit[g][4][127:121], 2'b00, rtr_out_flit[g][4][118:0]};
      if (g == 3) begin : wrap_route
        // Body and tail routing follows the header, independently for each VC.
        logic [1:0] wrap_q;
        assign ring_is_wrap = (ring_flit[127:126] == mlu_pkg::FLIT_HEAD ||
                               ring_flit[127:126] == mlu_pkg::FLIT_HEAD_TAIL)
                            ? ring_flit[120:117] == 0 : wrap_q[ring_flit[125]];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) wrap_q <= '0;
          else if (rtr_out_valid[g][2] && rtr_out_ready[g][2] &&
                   ring_flit[127:126] == mlu_pkg::FLIT_HEAD)
            wrap_q[ring_flit[125]] <= ring_is_wrap;
        end
      end else begin : normal_ring_route
        assign ring_is_wrap = 1'b1;
      end

      // Two router outputs merge into one receiver input. Retain the source
      // of the packet until its tail is accepted. The receiver has one
      // physical ingress FIFO ahead of its virtual channels.
      assign ring_valid = rtr_out_valid[g][RING_PORT] && ring_is_wrap &&
                          (!packet_open_q || !packet_west_q);
      assign west_valid = rtr_out_valid[g][4] &&
                          (!packet_open_q || packet_west_q);
      assign select_west = west_valid && (!ring_valid || prefer_west_q);
      wire [127:0] candidate = select_west ? west_flit : ring_flit;
      wire terminal = candidate[127:125]==0 && (candidate[63:32]==32'h53434f52 ||
                      candidate[63:32]==32'h4d495353 || candidate[63:32]==32'h43414e43);
      wire retry_pending,force_reset;
      wire _unused_cand_fr = &{1'b0, candidate[124:64], candidate[31:0], force_reset};
      wire [127:0] retry_data;
      wire raw_ack,deliver,receipt;
      wire unicast_tx = ring_valid || select_west;
      wire data_rx=pcs_rx_valid[g] && (pcs_tx_ready[g] ? unicast_tx : replay_unicast_q);
      if(ACK_ERASURE) begin : qualify
        mlu_delivery_phase phase(.clk(clk_i),.rst_n(rst_ni),.rx_good_i(data_rx),
            .ack_lost_i(drop_ack_i[g]),.accept_o(deliver),
            .duplicate_o(duplicate_o[g]),.ack_o(receipt));
      end else begin : transparent
        assign deliver=data_rx;
        assign duplicate_o[g]=0;
        assign receipt=data_rx;
      end
      assign link_ack_valid_o[g]=data_rx ? receipt : raw_ack;
      wire discard=!retry_pending && isolated_o[g] && !packet_open_q && terminal && (ring_valid || select_west);
      if(LINK_GUARD) begin : protect
        // Keep packet ownership and the RX FIFO across PCS reset.
        // A NACKed header, body or tail takes priority over fresh input.
        mlu_packet_retry checkpoint(
          .clk(clk_i),.rst_n(rst_ni),.down_i(link_down_i[g]),.reset_i(pcs_reset_o[g]),
          .accepted_i(grant_tx && !discard && (ring_valid || select_west) &&
                      (ACK_ERASURE || !terminal || packet_open_q)),
          .ack_i(link_ack_valid_o[g]),.data_i(candidate),
          .pending_o(retry_pending),.force_reset_o(force_reset),.saved_o(retry_data));
        mlu_link_guard guard(.clk(clk_i),.rst_n(rst_ni),.down_i(link_down_i[g] || force_reset),
            .locked_i(link_locked_i[g]),.blocked_i(!pcs_ready[g] && replay_unicast_q),
            .usable_o(usable[g]),.isolated_o(isolated_o[g]),.reset_o(pcs_reset_o[g]),
            .recoveries_o(recoveries_o[g]));
        always_ff @(posedge clk_i or negedge rst_ni)
          if(!rst_ni) discards_o[g]<=0;
          else if(discard) discards_o[g]<=discards_o[g]+1'b1;
      end else begin : bypass_guard
        assign retry_pending=0;assign force_reset=0;assign retry_data=0;
        assign usable[g]=1;
        assign isolated_o[g]=0;assign pcs_reset_o[g]=0;
        assign recoveries_o[g]=0;assign discards_o[g]=0;
      end
      assign pcs_tx_ready[g]=usable[g] && pcs_ready[g] && !retry_pending;
      assign grant_tx = discard || (pcs_tx_ready[g] && fifo_space);
      assign rtr_out_ready[g][4] = grant_tx && select_west;
      if (g < 3) begin : ring_router_port
        assign rtr_out_ready[g][1] = grant_tx && ring_valid && !select_west;
      end else begin : last_router_port
        assign rtr_out_ready[g][1] = 1'b0;
        assign rtr_in_valid[g][1] = 1'b0;
        assign rtr_in_flit[g][1] = '0;
      end

      if (g > 0) begin : south_link
        logic south_ready;
        wire use_south = (g != 3) || !ring_is_wrap;
        mlu_oam_flit_fifo south (
          .clk(clk_i), .rst_n(rst_ni),
          .in_valid(rtr_out_valid[g][2] && use_south), .in_ready(south_ready), .in_data(rtr_out_flit[g][2]),
          .out_valid(rtr_in_valid[g-1][1]), .out_ready(rtr_in_ready[g-1][1]), .out_data(rtr_in_flit[g-1][1])
        );
        assign rtr_out_ready[g][2] = use_south ? south_ready : (grant_tx && ring_valid && !select_west);
      end else begin : first_south_port
        assign rtr_out_ready[g][2] = 1'b0;
      end

      // Loopback RX has no ready pin. Reserve space before TX; a NACK leaves
      // that slot free for the replay, which excludes new TX transfers.
      assign pcs_tx_valid[g] = usable[g] && ((retry_pending || unicast_tx) ? fifo_space : ar_busy_q);
      assign pcs_tx_flit[g] = retry_pending ? retry_data : select_west ? west_flit : ring_valid ? ring_flit :
        {2'b00, 1'b1, 4'(g), 4'(NEXT), 5'd0, 16'h0039, AR_MAGIC_ADDR, 60'd0, ar_pipe_q[g][3:0]};
      // Preserve the traffic class of a NACKed frame independently of its payload or address.
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          packet_open_q <= '0;
          packet_west_q <= '0;
          prefer_west_q <= 1'b0;
          replay_unicast_q <= 1'b0;
        end else if ((pcs_tx_valid[g] && pcs_tx_ready[g]) || discard) begin
          replay_unicast_q <= unicast_tx;
          if (unicast_tx) begin
            prefer_west_q <= !select_west;
            case (pcs_tx_flit[g][127:126])
              mlu_pkg::FLIT_HEAD: begin
                packet_open_q <= 1'b1;
                packet_west_q <= select_west;
              end
              mlu_pkg::FLIT_TAIL: packet_open_q <= 1'b0;
              default: ;
            endcase
          end
        end
      end
      mlu_oam_flit_fifo serdes_rx (
        .clk(clk_i), .rst_n(rst_ni),
        .in_valid(deliver),
        .in_ready(fifo_space), .in_data(pcs_rx_flit[g]),
        .out_valid(rtr_in_valid[NEXT][4]), .out_ready(rtr_in_ready[NEXT][4]), .out_data(rtr_in_flit[NEXT][4])
      );

      mlu_link_noc_router #(
        .ROUTER_ID (4'(g))
      ) u_router (
        .clk                (clk_i),
        .rst_n              (rst_ni),
        .allreduce_en_i     (1'b1),
        .in_valid_i         (rtr_in_valid[g]),
        .in_ready_o         (rtr_in_ready[g]),
        .in_flit_i          (rtr_in_flit[g]),
        .out_valid_o        (rtr_out_valid[g]),
        .out_ready_i        (rtr_out_ready[g]),
        .out_flit_o         (rtr_out_flit[g]),
        .routed_flit_cnt_o  (rtr_routed_cnt[g]),
        .vc1_priority_cnt_o (rtr_vc1_cnt[g])
      );

      // Keep cumulative telemetry across the local PCS reset.
      logic [31:0] local_crc,local_replay;
      if(LINK_GUARD) begin : counters
        // The node has an always-ready PCS RX. A NACK is a CRC or
        // sequence error. Count observed retries, not reset values.
        always_ff @(posedge clk_i or negedge rst_ni)
          if(!rst_ni) begin pcs_crc_err_cnt[g]<=0;pcs_retransmit_cnt[g]<=0;end
          else begin
            if(link_nack_valid_o[g]) pcs_crc_err_cnt[g]<=pcs_crc_err_cnt[g]+1'b1;
            if(pcs_link_valid[g] && usable[g] && (!pcs_ready[g] || retry_pending))
              pcs_retransmit_cnt[g]<=pcs_retransmit_cnt[g]+1'b1;
          end
      end else begin : direct_counts
        assign pcs_crc_err_cnt[g]=local_crc;
        assign pcs_retransmit_cnt[g]=local_replay;
      end
      mlu_c2c_serdes_pcs #(
        .REPLAY_DEPTH (PCS_REPLAY_DEPTH)
      ) u_c2c_pcs (
        .clk              (clk_i),
        .rst_n            (rst_ni && !pcs_reset_o[g]),
        .tx_valid_i       (pcs_tx_valid[g]),
        .tx_ready_o       (pcs_ready[g]),
        .tx_flit_i        (pcs_tx_flit[g]),
        .link_tx_valid_o  (pcs_link_valid[g]),
        .link_tx_flit_o   (pcs_link_flit[g]),
        .link_rx_valid_i  (pcs_link_valid[g] && usable[g]),
        .link_rx_flit_i   (pcs_link_flit[g]),
        .err_inject_crc_i (link_err_inject_i[g]),
        .rx_valid_o       (pcs_rx_valid[g]),
        .rx_ready_i       (1'b1),
        .rx_flit_o        (pcs_rx_flit[g]),
        .ack_valid_o      (raw_ack),
        .ack_seq_o        (pcs_ack_seq[g]),
        .nack_valid_o     (link_nack_valid_o[g]),
        .nack_seq_o       (pcs_nack_seq[g]),
        .replay_trigger_i (link_nack_valid_o[g]),
        .replay_seq_i     (pcs_nack_seq[g]),
        .crc_err_cnt_o    (local_crc),
        .retransmit_cnt_o (local_replay)
      );
    end
  endgenerate

  assign total_routed_flits_o = rtr_routed_cnt[0] + rtr_routed_cnt[1] +
                                rtr_routed_cnt[2] + rtr_routed_cnt[3];
  assign total_crc_errs_o     = pcs_crc_err_cnt[0] + pcs_crc_err_cnt[1] +
                                pcs_crc_err_cnt[2] + pcs_crc_err_cnt[3];
  assign total_retransmits_o  = pcs_retransmit_cnt[0] + pcs_retransmit_cnt[1] +
                                pcs_retransmit_cnt[2] + pcs_retransmit_cnt[3];

  wire _unused_ok = &{1'b0, rtr_vc1_cnt, pcs_ack_seq};

endmodule : mlu_4chip_oam_node

/* verilator lint_off DECLFILENAME */
// Two slots sustain one transfer per clock in steady state and break ready
// feedback around the ring. Full links apply backpressure until a slot frees.
module mlu_oam_flit_fifo (
  input logic clk, rst_n,
  input logic in_valid, output logic in_ready, input logic [127:0] in_data,
  output logic out_valid, input logic out_ready, output logic [127:0] out_data
);
  logic [127:0] data [2];
  logic head_q, tail_q;
  logic [1:0] count_q;
  wire push = in_valid && in_ready;
  wire pop = out_valid && out_ready;
  assign in_ready = count_q < 2;
  assign out_valid = count_q != 0;
  assign out_data = data[head_q];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head_q <= 0;
      tail_q <= 0;
      count_q <= 0;
    end else begin
      if (push) begin
        data[tail_q] <= in_data;
        tail_q <= !tail_q;
      end
      if (pop) head_q <= !head_q;
      case ({push,pop})
        2'b10: count_q <= count_q + 1'b1;
        2'b01: count_q <= count_q - 1'b1;
        default: ;
      endcase
    end
  end
endmodule
/* verilator lint_on DECLFILENAME */
