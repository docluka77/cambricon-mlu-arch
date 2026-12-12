// One arbitrary transition across all sequence numbers, including wrap.
// Enumerate the actual resident sequence tags instead of subtracting age.
module step(input logic clk, rst_n, send, nack,
            input logic [127:0] data, input logic [4:0] req, output logic bad);
    logic ready, wire_valid;
    logic [127:0] packet, expected_first;
    logic check_first, next_active;
    logic [4:0] next_seq, next_cursor;
    logic [3:0] next_count;
    mlu_c2c_serdes_pcs dut(
        .clk(clk), .rst_n(rst_n), .tx_valid_i(send), .tx_ready_o(ready),
        .tx_flit_i(data), .link_tx_valid_o(wire_valid), .link_tx_flit_o(packet),
        .link_rx_valid_i(1'b0), .link_rx_flit_i('0), .err_inject_crc_i(1'b0),
        .replay_trigger_i(nack), .replay_seq_i(req), .rx_ready_i(1'b1));
    wire accept_new = !dut.replay_active_q && send;
    wire immediate = accept_new && req==dut.tx_seq_q;
    logic [7:0] matches_tag;
    for (genvar i=1;i<=8;i++) begin
        assign matches_tag[i-1] = (dut.resident_q >= i && req==5'(dut.tx_seq_q-i));
    end
    wire legal = nack && (immediate || |matches_tag);
    wire more = dut.replay_active_q && (dut.replay_curr_seq_q+5'd1 != dut.tx_seq_q);
    logic valid_state;
    always_ff @(posedge clk) begin
        // Saturation below proves preservation of this reset invariant.
        valid_state <= dut.resident_q <= 8;
        next_count <= dut.resident_q + 4'(accept_new && dut.resident_q<8);
        next_seq <= dut.tx_seq_q + 5'(accept_new);
        next_active <= legal || more;
        next_cursor <= legal ? req : dut.replay_curr_seq_q+5'd1;
        check_first <= legal;
        expected_first <= immediate ? packet : dut.replay_buf_q[req[2:0]];
    end
    assign bad = valid_state && (ready == next_active || next_seq != dut.tx_seq_q ||
                  next_count != dut.resident_q || dut.resident_q>8 ||
                  (next_active && (!wire_valid || next_cursor!=dut.replay_curr_seq_q)) ||
                  (check_first && packet!=expected_first));
endmodule
