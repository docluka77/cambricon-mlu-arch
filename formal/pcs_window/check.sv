// Independent observable scoreboard: within this bound fewer than 32 frames
// are sent. Absolute sequence numbers deliberately avoid ring pointer logic.
module check(input logic clk, rst_n, send, nack, input logic [4:0] req,
             output logic bad, hit);
    logic ready, wire_valid, replay, collision;
    logic [127:0] packet;
    logic [5:0] issued, cursor;
    mlu_c2c_serdes_pcs dut(
        .clk(clk), .rst_n(rst_n), .tx_valid_i(send), .tx_ready_o(ready),
        .tx_flit_i('0), .link_tx_valid_o(wire_valid), .link_tx_flit_o(packet),
        .link_rx_valid_i(1'b0), .link_rx_flit_i('0), .err_inject_crc_i(1'b0),
        .replay_trigger_i(nack), .replay_seq_i(req), .rx_ready_i(1'b1));
    wire accept_new = !replay && send;
    wire [5:0] after_tx = issued + accept_new;
    wire legal = nack && ({1'b0,req} < after_tx) && ({1'b0,req}+6'd8 >= issued);
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            issued <= 0;
            cursor <= 0;
            replay <= 0;
            collision <= 0;
        end else begin
            issued <= after_tx;
            collision <= legal && accept_new && ({1'b0,req}+6'd8 == issued);
            if (legal) begin
                replay <= 1;
                cursor <= {1'b0,req};
            end else if (replay) begin
                replay <= (cursor+6'd1 < issued);
                cursor <= cursor+6'd1;
            end
        end
    end
    assign hit = collision && replay && wire_valid && !ready;
    assign bad = rst_n && ((ready != !replay) || (wire_valid != (replay || send)) ||
                    (wire_valid && packet[116:112] != (replay ? cursor[4:0] : issued[4:0])));
endmodule
