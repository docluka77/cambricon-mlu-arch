// Local PCS recovery for independently replayable single-flit traffic.
// During quarantine only explicit score packets can be drained. Other
// traffic remains backpressured and requires a higher-level recovery.
module mlu_link_guard #(
    parameter int STALL_LIMIT=16, LOCK_CYCLES=8
)(
    input logic clk,rst_n,down_i,blocked_i,locked_i,
    output logic usable_o,isolated_o,reset_o,
    output logic [31:0] recoveries_o
);
    typedef enum logic [1:0] {UP,RESET,TRAIN} mode_t;
    mode_t mode;
    logic [15:0] age;
    assign isolated_o=mode!=UP;
    assign reset_o=mode==RESET;
    assign usable_o=rst_n && mode==UP && !down_i;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin mode<=UP;age<=0;recoveries_o<=0;end
        else case(mode)
            UP:if(down_i || blocked_i) begin
                if(age==16'(STALL_LIMIT-1)) begin mode<=RESET;age<=0;end
                else age<=age+1'b1;
            end else age<=0;
            RESET:if(!down_i) begin mode<=TRAIN;age<=0;end
            TRAIN:if(down_i) begin mode<=RESET;age<=0;end
                  else if(!locked_i) age<=0;
                  else if(age==16'(LOCK_CYCLES-1)) begin
                      mode<=UP;age<=0;recoveries_o<=recoveries_o+1;
                  end else age<=age+1'b1;
            default:begin mode<=RESET;age<=0;end
        endcase
    end
endmodule

/* verilator lint_off DECLFILENAME */
// The PCS loopback has same-cycle ACK/NACK and one active replay.
// Preserve a rejected non-discardable flit outside the local PCS reset.
// Even a one-cycle outage can consume the internal replay without ACK.
// In that case hold the guard down until reset realigns both sequences.
module mlu_packet_retry(
    input logic clk,rst_n,down_i,reset_i,accepted_i,ack_i,
    input logic [127:0] data_i,
    output logic pending_o,force_reset_o,
    output logic [127:0] saved_o
);
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            pending_o<=0;force_reset_o<=0;saved_o<=0;
        end else begin
            if(accepted_i && !ack_i) begin
                saved_o<=data_i;
                pending_o<=1;
            end else if(ack_i) pending_o<=0;
            if(reset_i || ack_i) force_reset_o<=0;
            else if(pending_o && down_i) force_reset_o<=1;
        end
    end
endmodule

// Stop-and-wait delivery phase is independent of the re-encoded PCS
// sequence. Local PCS reset must never clear either side of this pair.
// One outstanding unicast per link, no reordering on the ACK return path.
module mlu_delivery_phase(
    input logic clk,rst_n,rx_good_i,ack_lost_i,
    output logic accept_o,duplicate_o,ack_o
);
    logic send_phase,recv_phase;
    assign accept_o=rx_good_i && send_phase==recv_phase;
    assign duplicate_o=rx_good_i && send_phase!=recv_phase;
    assign ack_o=rx_good_i && !ack_lost_i;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin send_phase<=0;recv_phase<=0;end
        else begin
            if(ack_o) send_phase<=!send_phase;
            if(accept_o) recv_phase<=!recv_phase;
        end
    end
endmodule
/* verilator lint_on DECLFILENAME */
