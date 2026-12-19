// Attach to the synchronous host read port and to OAM injection port SOURCE.
// The host gates the actual score read on reserve_ready_o, then asserts
// read_grant_i only for that accepted read. One registered response can
// wait indefinitely for the OAM router. Ordinary host writes may overlap.
module mlu_sram_score_tx #(parameter logic [3:0] SOURCE=4'd0) (
    input logic clk, rst_n,
    output logic reserve_ready_o,
    input logic read_grant_i,
    input logic [31:0] sample_i,
    input logic [1:0] dst_i,
    // Sampled only on the expected response edge. Once enqueued a
    // completion is immutable, even across a subsequent cancellation.
    input logic rvalid_i, cancel_i,
    input logic [63:0] rdata_i,
    output logic tx_valid_o,
    input logic tx_ready_i,
    output logic [127:0] tx_flit_o,
    output logic fault_o
);
    logic waiting;
    logic [31:0] tag_q;
    logic [1:0] dst_q;
    assign reserve_ready_o = rst_n && !waiting && (!tx_valid_o || tx_ready_i);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            waiting<=0; tag_q<=0; dst_q<=0; tx_valid_o<=0; tx_flit_o<=0; fault_o<=0;
        end else begin
            if (tx_valid_o && tx_ready_i) tx_valid_o<=0;
            if (read_grant_i) begin
                if (!reserve_ready_o) fault_o<=1;
                else begin waiting<=1; tag_q<=sample_i; dst_q<=dst_i; end
            end
            if (waiting) begin
                waiting<=0;
                tx_valid_o<=1;
                // A synchronous missing response must not wedge the queue
                // or allow a stale response to overwrite this transaction.
                tx_flit_o<={mlu_pkg::FLIT_HEAD_TAIL,1'b0,SOURCE,2'b0,dst_q,21'b0,
                            tag_q,cancel_i ? 32'h43414e43 : !rvalid_i ? 32'h4d495353 : 32'h53434f52,
                            (cancel_i || !rvalid_i) ? 32'b0 : rdata_i[31:0]};
            end
        end
    end
    wire _unused_ok = &{1'b0, rdata_i[63:32]};
endmodule
