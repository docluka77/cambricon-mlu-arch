// =============================================================================
// File: rtl/mlu_c2c_serdes_pcs.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Cambricon MLU-Link 512 GB/s Chiplet-to-Chiplet (C2C) &
//              Card-to-Card High-Speed SerDes Physical Coding Sublayer (PCS)
//              with Hardware CRC-16-CCITT (0x1021, init 0xFFFF) Framing and
//              Go-Back-N Link-Layer Replay Buffer (REPLAY_DEPTH=8).
// =============================================================================
`include "mlu_pkg.sv"

module mlu_c2c_serdes_pcs #(
  parameter int unsigned REPLAY_DEPTH = 8,
  parameter bit RX_CAN_STALL = 1'b0
) (
  input  logic         clk,
  input  logic         rst_n,

  // Upstream NoC TX Interface
  input  logic         tx_valid_i,
  output logic         tx_ready_o,
  input  logic [127:0] tx_flit_i,

  // High-Speed C2C SerDes TX Link
  output logic         link_tx_valid_o,
  output logic [127:0] link_tx_flit_o,

  // High-Speed C2C SerDes RX Link & Fault Injection
  input  logic         link_rx_valid_i,
  input  logic [127:0] link_rx_flit_i,
  input  logic         err_inject_crc_i,

  // Downstream NoC RX Interface
  output logic         rx_valid_o,
  output logic [127:0] rx_flit_o,

  // Link-Layer ACK / NACK Handshake Outputs
  output logic         ack_valid_o,
  output logic [4:0]   ack_seq_o,
  output logic         nack_valid_o,
  output logic [4:0]   nack_seq_o,

  // Go-Back-N Replay Trigger Interface (from Remote/Local NACK)
  input  logic         replay_trigger_i,
  input  logic [4:0]   replay_seq_i,

  // Link Reliability & RAS Telemetry Counters
  output logic [31:0]  crc_err_cnt_o,
  output logic [31:0]  retransmit_cnt_o,
  input  logic         rx_ready_i // Used when RX_CAN_STALL is enabled
);

  localparam int unsigned BUF_IDX_W = $clog2(REPLAY_DEPTH);

  // ---------------------------------------------------------------------------
  // 1. Hardware Parallel CRC-16-CCITT (Poly = 0x1021, Init = 0xFFFF) over 112b
  // ---------------------------------------------------------------------------
  function automatic logic [15:0] calc_crc16_ccitt(input logic [111:0] data_in);
    logic [15:0] crc;
    logic        fb;
    crc = 16'hFFFF;
    for (int i = 111; i >= 0; i--) begin
      fb  = data_in[i] ^ crc[15];
      crc = {crc[14:0], 1'b0} ^ (fb ? 16'h1021 : 16'h0000);
    end
    calc_crc16_ccitt = crc;
  endfunction

  // ---------------------------------------------------------------------------
  // 2. TX Sequence State & 8-Entry Go-Back-N Replay Buffer
  // ---------------------------------------------------------------------------
  logic [4:0]             tx_seq_q;
  logic                   replay_active_q;
  logic [4:0]             replay_curr_seq_q;
  logic [127:0]           replay_buf_q [0:REPLAY_DEPTH-1];

  mlu_pkg::mlu_noc_flit_t tx_flit_formed;
  logic [15:0]            tx_crc16;
  logic [BUF_IDX_W-1:0]   tx_buf_wr_idx;
  logic [BUF_IDX_W-1:0]   replay_rd_idx;

  assign tx_ready_o    = !replay_active_q;
  assign tx_buf_wr_idx = tx_seq_q[BUF_IDX_W-1:0];
  assign replay_rd_idx = replay_curr_seq_q[BUF_IDX_W-1:0];

  always_comb begin
    tx_flit_formed              = tx_flit_i;
    tx_flit_formed.pkt_seq      = tx_seq_q;
    tx_crc16                    = calc_crc16_ccitt({tx_flit_formed[127:112], tx_flit_formed[95:0]});
    tx_flit_formed.crc16_or_cmd = tx_crc16;

    if (replay_active_q) begin
      link_tx_valid_o = 1'b1;
      link_tx_flit_o  = replay_buf_q[replay_rd_idx];
    end else if (tx_valid_i && tx_ready_o) begin
      link_tx_valid_o = 1'b1;
      link_tx_flit_o  = tx_flit_formed;
    end else begin
      link_tx_valid_o = 1'b0;
      link_tx_flit_o  = '0;
    end
  end

  // ---------------------------------------------------------------------------
  // 3. RX Framing, CRC-16-CCITT Verification & Sequence Continuity Check
  // ---------------------------------------------------------------------------
  logic [4:0]             rx_exp_seq_q;
  logic [127:0]           rx_flit_corrupted;
  mlu_pkg::mlu_noc_flit_t rx_flit_s;
  logic [15:0]            rx_calc_crc16;
  logic                   rx_crc_ok;
  logic                   rx_seq_ok;

  always_comb begin
    // Optional transient bit-flip error injection on bit 0 of received flit
    rx_flit_corrupted = link_rx_flit_i ^ {127'd0, err_inject_crc_i};
    rx_flit_s         = rx_flit_corrupted;
    rx_calc_crc16     = calc_crc16_ccitt({rx_flit_corrupted[127:112], rx_flit_corrupted[95:0]});
    rx_crc_ok         = (rx_calc_crc16 == rx_flit_s.crc16_or_cmd);
    rx_seq_ok         = (rx_flit_s.pkt_seq == rx_exp_seq_q);

  end

  // Present the validated flit independently of downstream ready. The peer
  // retries the current sequence if it cannot enter the router this cycle.
  assign rx_valid_o   = link_rx_valid_i && rx_crc_ok && rx_seq_ok;
  assign rx_flit_o    = rx_valid_o ? rx_flit_s : '0;
  assign ack_valid_o  = rx_valid_o && (!RX_CAN_STALL || rx_ready_i);
  assign nack_valid_o = link_rx_valid_i && !ack_valid_o;
  assign ack_seq_o    = rx_exp_seq_q;
  assign nack_seq_o   = rx_exp_seq_q;

  // ---------------------------------------------------------------------------
  // 4. Sequential State: Replay Buffer, Go-Back-N FSM & Telemetry Counters
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tx_seq_q          <= 5'd0;
      replay_active_q   <= 1'b0;
      replay_curr_seq_q <= 5'd0;
      rx_exp_seq_q      <= 5'd0;
      crc_err_cnt_o     <= 32'd0;
      retransmit_cnt_o  <= 32'd0;
      for (int i = 0; i < REPLAY_DEPTH; i++) begin
        replay_buf_q[i] <= '0;
      end
    end else begin
      // Normal TX Storage into Circular Replay Buffer
      if (!replay_active_q && tx_valid_i && tx_ready_o) begin
        replay_buf_q[tx_buf_wr_idx] <= tx_flit_formed;
        tx_seq_q                    <= tx_seq_q + 5'd1;
      end

      // Go-Back-N Replay State Machine
      if (replay_active_q) begin
        retransmit_cnt_o <= retransmit_cnt_o + 32'd1;
        if (replay_trigger_i) begin
          replay_curr_seq_q <= replay_seq_i;
        end else if ((replay_curr_seq_q + 5'd1) == tx_seq_q) begin
          replay_active_q <= 1'b0;
        end else begin
          replay_curr_seq_q <= replay_curr_seq_q + 5'd1;
        end
      end else if (replay_trigger_i) begin
        replay_active_q   <= 1'b1;
        replay_curr_seq_q <= replay_seq_i;
      end

      // RX Expected Sequence & Error Counter Updates
      if (link_rx_valid_i) begin
        if (ack_valid_o) begin
          rx_exp_seq_q <= rx_exp_seq_q + 5'd1;
        end else if (!rx_crc_ok || !rx_seq_ok) begin
          crc_err_cnt_o <= crc_err_cnt_o + 32'd1;
        end
      end
    end
  end

endmodule : mlu_c2c_serdes_pcs
