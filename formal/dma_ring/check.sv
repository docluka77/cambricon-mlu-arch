module window(input logic clk,up,stall,erase,flip);
    logic init=1;
    logic [2:0] acked=0,sent=0,received=0;
    wire issue,ack,rx,wire_tx,dup,retry,crc;
    wire [127:0] out;
    mlu_window_edge edge_dut(.clk(clk),.rst_n(!init),.up_i(up),.corrupt_i(flip),
        .drop_ack_i(erase),.tx_i(!init && sent<4),.ready_i(!stall),
        .word_i({32'h22000000,93'd0,sent}),.issued_o(issue),.acked_o(ack),
        .received_o(rx),.word_o(out),.wire_o(wire_tx),.duplicate_o(dup),
        .retry_o(retry),.crc_o(crc));
    logic lost=0;
    always @(posedge clk)begin
        init<=0;
        if(!init)begin
            assert(acked<=received && received<=sent && sent<=acked+2);
            assert(edge_dut.used==sent-acked);
            if(issue)begin assert(sent<4);sent<=sent+1;end
            if(ack)begin assert(acked<received);acked<=acked+1;end
            if(rx)begin
                assert(received<sent+issue && up && !stall && !flip);
                assert(out[95:0]=={93'd0,received});
                received<=received+1;
                if(erase)lost<=1;
            end
            if(dup)assert(!rx);
            cover(sent==acked+2);
            cover(lost && acked==4);
            cover(dup && lost);
            cover(rx && retry);
        end
    end
endmodule

// One complete ring transaction. Direct reliable transport here, with
// independent arbitrary arithmetic inputs on each rank. The PCS edge is
// verified separately below under erasures, ACK loss and backpressure.
module pipelined(input logic clk,input logic [3:0][31:0] x);
    logic [5:0] t=0;
    wire [3:0] send,room,done,fault;
    logic [3:0] sent1=0,sent2=0;
    always @(posedge clk)begin sent1<=send;sent2<=sent1;end
    wire [3:0][127:0] packet;
    wire [3:0][7:0][33:0] result;
    wire [33:0] sum={{2{x[0][31]}},x[0]}+{{2{x[1][31]}},x[1]}+
                    {{2{x[2][31]}},x[2]}+{{2{x[3][31]}},x[3]};
    logic [33:0] golden;
    for(genvar r=0;r<4;r++)begin
        localparam int P=(r+3)%4;
        logic [7:0][31:0] input_words;
        for(genvar j=0;j<8;j++)assign input_words[j]=x[r];
        mlu_ring_rank #(.R(r),.WINDOW(1)) rank_dut(.clk(clk),.rst_n(t!=0),.launch_i(t==1),.tag_i(32'habc),
            .data_i(input_words),.sums_o(result[r]),.done_o(done[r]),.fault_o(fault[r]),.ready_i(t==27),
            .tx_o(send[r]),.flit_o(packet[r]),.issued_i(send[r]),.acked_i(sent2[r]),.rx_i(send[P]),
            .in_i(packet[P]),.receive_o(room[r]));
    end
    always @(posedge clk) begin
        t<=t+1;
        if(t==1)golden<=sum;
        if(t>=1)begin
            assert(!fault);
            assert(send=={4{t>=2 && t<26 && t[1]}});
            assert(done=={4{t==26 || t==27}});
            if(t==26 || t==27)assert(result=={32{golden}});
        end
        cover(t==28 && done==0);
    end
endmodule
