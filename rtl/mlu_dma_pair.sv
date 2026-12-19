/* verilator lint_off DECLFILENAME */
// Two independent rank streams share a physical PCS and sequence window.
// VC is CRC protected. A cumulative ACK retires the oldest issued owner,
// which can differ from both the current grant and the current replay.
module mlu_dual_edge(
    input logic clk,rst_n,up_i,corrupt_i,drop_ack_i,
    input logic [1:0] offer_i,room_i,
    input logic [1:0][127:0] words_i,
    output logic [1:0] issued_o,acked_o,received_o,
    output logic [127:0] delivered_o,
    output logic wire_o,retry_o,dup_o,crc_o
);
    logic rr,head,tail;
    logic [1:0] owner;
    wire grant=offer_i[rr] ? rr : ~rr;
    wire [127:0] source=words_i[grant];
    wire _unused_src_vc = source[125];
    wire [127:0] packet={source[127:126],grant,source[124:0]};
    wire issue,ack,receive_word;
    wire vc=delivered_o[125];
    assign issued_o=issue ? 2'b01<<grant : 0;
    assign acked_o=ack ? 2'b01<<owner[head] : 0;
    assign received_o=receive_word ? 2'b01<<vc : 0;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n)begin rr<=0;head<=0;tail<=0;owner<=0;end
        else begin
            if(issue)begin owner[tail]<=grant;tail<=~tail;rr<=~grant;end
            if(ack)head<=~head;
        end
    end
    mlu_window_edge phy(.clk(clk),.rst_n(rst_n),.up_i(up_i),.corrupt_i(corrupt_i),
        .drop_ack_i(drop_ack_i),.tx_i(|offer_i),.ready_i(room_i[vc]),.word_i(packet),
        .issued_o(issue),.acked_o(ack),.received_o(receive_word),.word_o(delivered_o),
        .wire_o(wire_o),.duplicate_o(dup_o),.retry_o(retry_o),.crc_o(crc_o));
endmodule
/* verilator lint_on DECLFILENAME */

// Two sets of compute ranks, four shared directed physical links.
// Slot parity identifies a VC even when the application reuses a tag.
// A slot remains allocated through in-order host retirement.
module mlu_dma_pair(
    input logic clk,rst_n,valid_i,ready_i,
    output logic ready_o,valid_o,fault_o,
    input logic [31:0] tag_i,
    input logic [7:0][63:0] features_i,
    input logic [63:0] weights_i,
    input logic [15:0] bias_pair_i,
    input logic [3:0] up_i,corrupt_i,drop_ack_i,
    output logic [31:0] tag_o,
    output logic [3:0][7:0][33:0] result_o
);
    typedef enum logic [2:0] {IDLE,COMPUTE,EXCHANGE,SAVE,HOLD} state_t;
    state_t state[2];
    logic [623:0] fifo[4];
    logic [3:0] live;
    logic [1:0] head,tail;
    logic [1:0][1:0] slot;
    wire [1:0][3:0] done,stored,bad,valid,fault;
    wire [1:0][3:0][7:0][31:0] partial;
    wire [1:0][3:0][7:0][33:0] sums,readback;
    wire [1:0] launch,submit,take,active;
    wire [3:0][1:0] offer,room,issued,acked,arrival;
    wire [3:0][1:0][127:0] packet;
    wire [3:0][127:0] delivered;
    wire [3:0] tx,retry,dup,crc;
    wire _unused_pair_mon = &{1'b0, tx, retry, dup, crc};
    assign fault_o=|fault || |bad;
    assign ready_o=rst_n && !live[tail] && !fault_o;
    assign valid_o=rst_n && live[head] && slot[head[0]]==head && state[head[0]]==HOLD && !fault_o;
    assign result_o=readback[head[0]];
    assign tag_o=fifo[head][623:592];
    wire push=ready_o && valid_i;
    wire pop=valid_o && ready_i;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin head<=0;tail<=0;live<=0;end
        else begin
            if(push)begin
                fifo[tail]<={tag_i,features_i,weights_i,bias_pair_i};
                live[tail]<=1;tail<=tail+1'b1;
            end
            if(pop)begin live[head]<=0;head<=head+1'b1;end
        end
    end
    for(genvar c=0;c<2;c++) begin: stream
        wire [31:0] tag;
        wire [7:0][63:0] x;
        wire [63:0] w;
        wire [15:0] bias;
        assign {tag,x,w,bias}=fifo[slot[c]];
        assign launch[c]=state[c]==IDLE && live[slot[c]];
        assign submit[c]=state[c]==COMPUTE && &done[c];
        assign active[c]=state[c]==EXCHANGE;
        assign take[c]=active[c] && &valid[c];
        always_ff @(posedge clk or negedge rst_n) begin
            if(!rst_n)begin state[c]<=IDLE;slot[c]<=2'(c);end
            else case(state[c])
                IDLE:if(launch[c])state[c]<=COMPUTE;
                COMPUTE:if(submit[c])state[c]<=EXCHANGE;
                EXCHANGE:if(take[c])state[c]<=SAVE;
                SAVE:if(&stored[c])state[c]<=HOLD;
                HOLD:if(pop && head==slot[c])begin slot[c]<=slot[c]^2;state[c]<=IDLE;end
                default:state[c]<=IDLE;
            endcase
        end
        for(genvar r=0;r<4;r++)begin: rank
            localparam int PREV=(r+3)%4;
            wire [7:0][15:0] features;
            for(genvar j=0;j<8;j++) begin : feat
                assign features[j]=x[j][16*r+:16];
            end
            mlu_dma_rank #(.R(r)) unit(.clk(clk),.rst_n(rst_n),.start_i(launch[c]),
                .weight_i(w[16*r+:16]),.bias_pair_i(bias),.x_i(features),
                .partial_o(partial[c][r]),.computed_o(done[c][r]),.save_i(take[c]),
                .finish_i(&stored[c]),.sums_i(sums[c][r]),.readback_o(readback[c][r]),
                .saved_o(stored[c][r]),.fault_o(bad[c][r]));
            // The rank protocol expects its logical data-channel bit set.
            wire _unused_prev_vc = delivered[PREV][125];
            wire [127:0] local_word={delivered[PREV][127:126],1'b1,delivered[PREV][124:0]};
            mlu_ring_rank #(.R(r),.WINDOW(1)) node(.clk(clk),.rst_n(rst_n),.launch_i(submit[c]),
                .tag_i(tag),.data_i(partial[c][r]),.sums_o(sums[c][r]),.done_o(valid[c][r]),
                .fault_o(fault[c][r]),.ready_i(take[c]),.tx_o(offer[r][c]),.flit_o(packet[r][c]),
                .issued_i(issued[r][c]),.acked_i(acked[r][c]),.rx_i(arrival[PREV][c]),
                .in_i(local_word),.receive_o(room[r][c]));
        end
    end
    for(genvar r=0;r<4;r++) begin: hop
        mlu_dual_edge link(.clk(clk),.rst_n(rst_n),.up_i(up_i[r]),.corrupt_i(corrupt_i[r]),
            .drop_ack_i(drop_ack_i[r]),.offer_i(offer[r]),.room_i(room[(r+1)%4]),
            .words_i(packet[r]),.issued_o(issued[r]),.acked_o(acked[r]),.received_o(arrival[r]),
            .delivered_o(delivered[r]),.wire_o(tx[r]),.retry_o(retry[r]),.dup_o(dup[r]),.crc_o(crc[r]));
    end
endmodule
