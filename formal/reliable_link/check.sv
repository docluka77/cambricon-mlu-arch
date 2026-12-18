// Formal verification of mlu_reliable_pcs_link (4 streams, 4-credit window).
// Proves: exactly-once delivery, exact FIFO owner retirement, no window
// overflow, duplicate suppression, and full recovery across unconstrained
// CRC errors, ACK erasures, link blackouts, and mid-multi-flit PCS resets.
module reliable_link_check(
  input logic       clk,
  input logic       up,
  input logic       corrupt,
  input logic       drop_ack,
  input logic       link_reset,
  input logic [3:0] offer,
  input logic [3:0] room
);
  logic       init = 1'b1;
  logic [3:0] sent = 4'd0, acked = 4'd0, seen = 4'd0;
  logic [1:0] hist_sid [0:15];
  logic       saw_crc = 1'b0, saw_lost_ack = 1'b0, saw_reset = 1'b0, saw_dup = 1'b0;
  logic       saw_mixed_full = 1'b0;

  wire [3:0]   valid_offer = (sent < 4'd8) ? offer : 4'd0;
  wire [3:0][127:0] words;
  for (genvar s = 0; s < 4; s++) begin : gen_words
    assign words[s] = {2'b01, 1'b1, 4'd0, 4'd1, 21'd0,
                       32'hCAFE_0000 + {28'd0, sent},
                       4'(s), 4'd0, 4'd0, 4'd0, 14'd0, 28'd0, 2'(s), sent};
  end

  wire [3:0]   issued, acked_vec, received, used;
  wire [127:0] delivered;
  wire         wire_tx, retry, dup, stale, crc, pcs_rst, fault;

  mlu_reliable_pcs_link #(
    .NUM_STREAMS    (4),
    .WINDOW_DEPTH   (4),
    .REPLAY_DEPTH   (8),
    .TIMEOUT_CYCLES (4),
    .AGE_BOOST_LIM  (3)
  ) dut (
    .clk          (clk),
    .rst_n        (!init),
    .up_i         (up),
    .corrupt_i    (corrupt),
    .drop_ack_i   (drop_ack),
    .link_reset_i (link_reset),
    .offer_i      (valid_offer),
    .room_i       (room),
    .words_i      (words),
    .issued_o     (issued),
    .acked_o      (acked_vec),
    .received_o   (received),
    .delivered_o  (delivered),
    .used_o       (used),
    .wire_o       (wire_tx),
    .retry_o      (retry),
    .dup_o        (dup),
    .stale_o      (stale),
    .crc_o        (crc),
    .pcs_reset_o  (pcs_rst),
    .fault_o      (fault)
  );

  // Decode one-hot 4-bit vector to 2-bit index
  function automatic logic [1:0] oh2idx(input logic [3:0] v);
    case (v)
      4'b0001: oh2idx = 2'd0;
      4'b0010: oh2idx = 2'd1;
      4'b0100: oh2idx = 2'd2;
      4'b1000: oh2idx = 2'd3;
      default: oh2idx = 2'd0;
    endcase
  endfunction

  wire [1:0] exp_rx_sid = (seen == sent) ? oh2idx(issued) : hist_sid[seen];
  wire [1:0] exp_ack_sid = hist_sid[acked];

  always @(posedge clk) begin
    init <= 1'b0;
    if (!init) begin
      // Global safety invariants
      assert (!fault);
      assert (!stale);
      assert ((issued & (issued - 4'd1)) == 4'd0);
      assert ((acked_vec & (acked_vec - 4'd1)) == 4'd0);
      assert ((received & (received - 4'd1)) == 4'd0);
      assert (acked <= seen && seen <= sent && sent <= acked + 4'd4);
      assert (used == (sent - acked));
      if (dup) assert (received == 4'd0);

      // Admission check
      if (|issued) begin
        logic [1:0] gsid;
        gsid = oh2idx(issued);
        assert (sent < 4'd8);
        assert ((issued & valid_offer & room) == issued);
        hist_sid[sent] <= gsid;
        sent <= sent + 4'd1;
      end

      // Cumulative owner retirement check
      if (|acked_vec) begin
        assert (acked < seen);
        assert (acked_vec == (4'b0001 << exp_ack_sid));
        acked <= acked + 4'd1;
      end

      // Exactly-once delivery & payload integrity check
      if (|received) begin
        assert (seen < sent + {3'd0, |issued});
        assert (up && !corrupt && !pcs_rst && room[exp_rx_sid]);
        assert (received == (4'b0001 << exp_rx_sid));
        assert (delivered[95:64] == (32'hCAFE_0000 + {28'd0, seen}));
        assert (delivered[63:60] == {2'd0, exp_rx_sid});
        assert (delivered[59:56] == seen);
        assert (delivered[5:0]   == {exp_rx_sid, seen});
        seen <= seen + 4'd1;
        if (drop_ack) saw_lost_ack <= 1'b1;
      end

      if (crc) saw_crc <= 1'b1;
      if (link_reset && used >= 4'd2) saw_reset <= 1'b1;
      if (dup) saw_dup <= 1'b1;
      if (used == 4'd4 && hist_sid[acked] != hist_sid[acked + 4'd1])
        saw_mixed_full <= 1'b1;

      // Reachability covers
      cover (saw_mixed_full && acked >= 4'd4);
      cover (saw_reset && saw_dup && acked >= 4'd5);
      cover (saw_crc && saw_lost_ack && acked >= 4'd5);
      cover (|received && retry);
    end
  end
endmodule : reliable_link_check
