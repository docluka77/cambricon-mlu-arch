/* verilator lint_off DECLFILENAME */
// Four rank, eight element signed AllReduce. Each rank owns its private
// partials. Only the validated predecessor stream can modify them.
module mlu_ring_rank #(parameter int R=0, parameter bit WINDOW=0)(
    input logic clk,rst_n,launch_i,
    input logic [31:0] tag_i,
    input logic [7:0][31:0] data_i,
    output logic [7:0][33:0] sums_o,
    output logic done_o,fault_o,
    input logic ready_i,
    output logic tx_o,
    output logic [127:0] flit_o,
    input logic issued_i,acked_i,rx_i,
    input logic [127:0] in_i,
    output logic receive_o
);
    localparam logic [3:0] SELF=4'(R), PREV=4'((R+3)%4), NEXT=4'((R+1)%4);
    logic busy,waiting;
    logic [31:0] tag;
    logic [2:0] step;
    logic [1:0] sent,got,launched;
    wire [1:0] cursor=WINDOW ? launched : sent;
    always_ff @(posedge clk or negedge rst_n)
        if(!rst_n) launched<=0;
        else if(launch_i || (busy && sent+2'(acked_i)==2 && got+2'(rx_i)==2)) launched<=0;
        else if(issued_i) launched<=launched+1'b1;
    wire [1:0] chunk=2'(R)-step[1:0];
    wire [2:0] rd={chunk,cursor[0]};
    wire [2:0] wr={chunk-2'd1,got[0]};
    wire [1:0] ns=sent+2'(acked_i), ng=got+2'(rx_i);
    assign tx_o=busy && (WINDOW || !waiting) && cursor<2;
    assign receive_o=busy && got<2;
    // frame, VC, source, destination, PCS-owned sequence/CRC, tag, payload
    assign flit_o={cursor[0]?2'b11:2'b01,1'b1,SELF,NEXT,21'd0,tag,
                   24'h52494e,step,rd,sums_o[rd]};
    wire header_ok=in_i[127:117]=={got[0]?2'b11:2'b01,1'b1,PREV,SELF}
        && in_i[95:34]=={tag,24'h52494e,step,wr};
    wire _unused_pcs_seq_crc = &{1'b0, in_i[116:96]};
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            busy<=0;waiting<=0;done_o<=0;fault_o<=0;
            sent<=0;got<=0;step<=0;tag<=0;sums_o<='0;
        end else if(launch_i) begin
            if(busy || done_o) fault_o<=1;
            tag<=tag_i;busy<=1;step<=0;sent<=0;got<=0;waiting<=0;
            for(int j=0;j<8;j++) sums_o[j]<={{2{data_i[j][31]}},data_i[j]};
        end else begin
            if(done_o && ready_i) done_o<=0;
            if((acked_i && !(WINDOW ? launched>sent : (waiting || issued_i))) || (rx_i && (!receive_o || !header_ok))) fault_o<=1;
            if(busy) begin
                waiting<=(waiting || issued_i) && !acked_i;
                if(rx_i && header_ok)
                    sums_o[wr]<=step<3 ? sums_o[wr]+in_i[33:0] : in_i[33:0];
                sent<=ns;got<=ng;
                if(ns==2 && ng==2) begin
                    sent<=0;got<=0;
                    if(step==5) begin busy<=0;done_o<=1;end
                    else step<=step+1'b1;
                end
            end
        end
    end
endmodule

// One outstanding flit per directed edge, independent of all other edges.
// A return indication is synchronous with the attempted transfer or erased.
// With one outstanding flit, NACK(seq+1) proves the previous ACK was lost.
// Sequence continuity survives disconnection. Endpoints share reset.
module mlu_ring_edge(
    input logic clk,rst_n,up_i,corrupt_i,drop_ack_i,tx_i,ready_i,
    input logic [127:0] word_i,
    output logic issued_o,acked_o,received_o,
    output logic [127:0] word_o,
    output logic wire_o,duplicate_o,retry_o,crc_o
);
    logic valid,ack,nack,tx_ready;
    logic [4:0] ack_seq,nack_seq;
    logic [127:0] frame;
    logic pending;
    logic [4:0] saved;
    logic [2:0] age;
    wire [4:0] seq=frame[116:112];
    wire reply=wire_o && up_i && !drop_ack_i;
    assign duplicate_o=reply && pending && nack && nack_seq==saved+5'd1;
    assign acked_o=(reply && ack && ack_seq==seq) || duplicate_o;
    assign received_o=valid && ready_i;
    assign issued_o=tx_i && tx_ready;
    assign retry_o=pending && wire_o;
    assign crc_o=wire_o && up_i && corrupt_i;
    wire timeout_hit=pending && (&age) && !wire_o;
    wire replay=timeout_hit || (reply && nack && nack_seq==seq);
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin pending<=0;saved<=0;age<=0;end
        else begin
            pending<=(pending || issued_o) && !acked_o;
            if(issued_o) saved<=seq;
            if(!pending || wire_o || timeout_hit) age<=0;
            else age<=age+1'b1;
        end
    end
    logic [31:0] _unused_re_crc, _unused_re_ret;
    wire _unused_re_cnts = &{1'b0, _unused_re_crc, _unused_re_ret};
    mlu_c2c_serdes_pcs #(.RX_CAN_STALL(1)) pcs(
        .clk(clk),.rst_n(rst_n),.tx_valid_i(tx_i),.tx_ready_o(tx_ready),.tx_flit_i(word_i),
        .link_tx_valid_o(wire_o),.link_tx_flit_o(frame),
        .link_rx_valid_i(wire_o && up_i),.link_rx_flit_i(frame),.err_inject_crc_i(corrupt_i),
        .rx_valid_o(valid),.rx_ready_i(ready_i),.rx_flit_o(word_o),
        .ack_valid_o(ack),.ack_seq_o(ack_seq),.nack_valid_o(nack),.nack_seq_o(nack_seq),
        .replay_trigger_i(replay),.replay_seq_i(timeout_hit ? saved : seq),
        .crc_err_cnt_o(_unused_re_crc),.retransmit_cnt_o(_unused_re_ret));
endmodule
/* verilator lint_on DECLFILENAME */

module mlu_pcs_ring #(parameter bit WINDOW=0)(
    input logic clk,rst_n,valid_i,
    output logic ready_o,
    input logic [31:0] tag_i,
    input logic [3:0][7:0][31:0] shards_i,
    input logic [3:0] up_i,corrupt_i,drop_ack_i,ready_i,
    output logic [3:0] valid_o,
    output logic [31:0] tag_o,
    output logic [3:0][7:0][33:0] result_o,
    output logic [3:0] tx_o,accept_o,retry_o,duplicate_o,crc_o,
    output logic fault_o
);
    logic [3:0] active,fault;
    logic [3:0] offer,issued,acked,room;
    logic [3:0][127:0] packet,delivered;
    assign ready_o=!(|active) && !fault_o && rst_n;
    wire launch=valid_i && ready_o;
    assign fault_o=|fault;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin active<=0;tag_o<=0;end
        else if(launch) begin active<='1;tag_o<=tag_i;end
        else active<=active & ~(valid_o & ready_i);
    end
    for(genvar r=0;r<4;r++) begin: node
        localparam int NEXT=(r+1)%4, PREV=(r+3)%4;
        mlu_ring_rank #(.R(r),.WINDOW(WINDOW)) rank_unit(.clk(clk),.rst_n(rst_n),.launch_i(launch),
            .tag_i(tag_i),.data_i(shards_i[r]),.sums_o(result_o[r]),.done_o(valid_o[r]),
            .fault_o(fault[r]),.ready_i(ready_i[r]),.tx_o(offer[r]),.flit_o(packet[r]),
            .issued_i(issued[r]),.acked_i(acked[r]),.rx_i(accept_o[PREV]),
            .in_i(delivered[PREV]),.receive_o(room[r]));
        if(WINDOW) begin: pipelined
        mlu_window_edge link(.clk(clk),.rst_n(rst_n),.up_i(up_i[r]),
            .corrupt_i(corrupt_i[r]),.drop_ack_i(drop_ack_i[r]),
            .tx_i(offer[r]),.ready_i(room[NEXT]),.word_i(packet[r]),
            .issued_o(issued[r]),.acked_o(acked[r]),.received_o(accept_o[r]),
            .word_o(delivered[r]),.wire_o(tx_o[r]),.duplicate_o(duplicate_o[r]),
            .retry_o(retry_o[r]),.crc_o(crc_o[r]));
        end else begin: serial_link
        mlu_ring_edge link(.clk(clk),.rst_n(rst_n),.up_i(up_i[r]),
            .corrupt_i(corrupt_i[r]),.drop_ack_i(drop_ack_i[r]),
            .tx_i(offer[r]),.ready_i(room[NEXT]),.word_i(packet[r]),
            .issued_o(issued[r]),.acked_o(acked[r]),.received_o(accept_o[r]),
            .word_o(delivered[r]),.wire_o(tx_o[r]),.duplicate_o(duplicate_o[r]),
            .retry_o(retry_o[r]),.crc_o(crc_o[r]));
        end
    end
endmodule

/* verilator lint_off DECLFILENAME */
// Registered cumulative feedback, at most two unconfirmed flits per hop.
// Every ACK or NACK names the receiver's next expected sequence. Retire
// that contiguous prefix one credit at a time. Feedback may be erased,
// but cannot overtake a later reply. The PCS replay RAM retains all
// outstanding entries even across a 5-bit sequence wrap.
module mlu_window_edge(
    input logic clk,rst_n,up_i,corrupt_i,drop_ack_i,tx_i,ready_i,
    input logic [127:0] word_i,
    output logic issued_o,acked_o,received_o,
    output logic [127:0] word_o,
    output logic wire_o,duplicate_o,retry_o,crc_o
);
    logic [4:0] base,next_seq,confirmed,ack_id,nack_id;
    logic [4:0] reply_seq;
    logic reply_valid;
    logic [2:0] timer;
    wire [4:0] used=next_seq-base;
    logic tx_ready,accepted,ack,nack;
    logic [127:0] frame;
    wire send=tx_i && used<2;
    wire feedback=up_i && wire_o && !drop_ack_i;
    assign issued_o=send && tx_ready;
    assign received_o=accepted && ready_i;
    assign acked_o=confirmed!=base;
    assign retry_o=wire_o && !issued_o;
    assign crc_o=wire_o && up_i && corrupt_i;
    assign duplicate_o=feedback && nack && retry_o &&
                       (nack_id-frame[116:112])<=5'd2 && nack_id!=frame[116:112];
    wire rewind=used!=0 && !acked_o && !wire_o && timer==7;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin base<=0;next_seq<=0;confirmed<=0;timer<=0;reply_valid<=0;reply_seq<=0;end
        else begin
            if(issued_o) next_seq<=next_seq+5'd1;
            if(acked_o) base<=base+5'd1;
            // Two registered return hops. A later prefix can acknowledge
            // both frames even when the first receipt was lost.
            reply_valid<=feedback;
            if(feedback) reply_seq<=ack ? ack_id+5'd1 : nack_id;
            if(reply_valid) confirmed<=reply_seq;
            if(!(|used) || acked_o || rewind) timer<=0;
            else if(timer!=7) timer<=timer+1'b1;
        end
    end
    logic [31:0] _unused_we_crc, _unused_we_ret;
    wire _unused_we_cnts = &{1'b0, _unused_we_crc, _unused_we_ret};
    mlu_c2c_serdes_pcs #(.RX_CAN_STALL(1)) pcs(
        .clk(clk),.rst_n(rst_n),.tx_valid_i(send),.tx_ready_o(tx_ready),.tx_flit_i(word_i),
        .link_tx_valid_o(wire_o),.link_tx_flit_o(frame),
        .link_rx_valid_i(wire_o && up_i),.link_rx_flit_i(frame),.err_inject_crc_i(corrupt_i),
        .rx_valid_o(accepted),.rx_ready_i(ready_i),.rx_flit_o(word_o),
        .ack_valid_o(ack),.ack_seq_o(ack_id),.nack_valid_o(nack),.nack_seq_o(nack_id),
        .replay_trigger_i(rewind),.replay_seq_i(base),
        .crc_err_cnt_o(_unused_we_crc),.retransmit_cnt_o(_unused_we_ret));
endmodule
/* verilator lint_on DECLFILENAME */
