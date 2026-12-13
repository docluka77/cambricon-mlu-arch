// One complete ring transaction. Direct reliable transport here, with
// independent arbitrary arithmetic inputs on each rank. The PCS edge is
// verified separately below under erasures, ACK loss and backpressure.
module arithmetic(input logic clk,input logic [3:0][31:0] x);
    logic [4:0] t=0;
    wire [3:0] send,room,done,fault;
    wire [3:0][127:0] packet;
    wire [3:0][7:0][33:0] result;
    wire [33:0] sum={{2{x[0][31]}},x[0]}+{{2{x[1][31]}},x[1]}+
                    {{2{x[2][31]}},x[2]}+{{2{x[3][31]}},x[3]};
    logic [33:0] golden;
    for(genvar r=0;r<4;r++)begin
        localparam int P=(r+3)%4;
        logic [7:0][31:0] input_words;
        for(genvar j=0;j<8;j++)assign input_words[j]=x[r];
        mlu_ring_rank #(.R(r)) rank_dut(.clk(clk),.rst_n(t!=0),.launch_i(t==1),.tag_i(32'habc),
            .data_i(input_words),.sums_o(result[r]),.done_o(done[r]),.fault_o(fault[r]),.ready_i(t==15),
            .tx_o(send[r]),.flit_o(packet[r]),.issued_i(send[r]),.acked_i(send[r]),.rx_i(send[P]),
            .in_i(packet[P]),.receive_o(room[r]));
    end
    always @(posedge clk) begin
        t<=t+1;
        if(t==1)golden<=sum;
        if(t>=1)begin
            assert(!fault);
            assert(send=={4{t>=2 && t<=13}});
            assert(done=={4{t==14 || t==15}});
            if(t==14 || t==15)assert(result=={32{golden}});
        end
        cover(t==16 && done==0);
    end
endmodule

module delivery(input logic clk,up,stall,erase,flip);
    logic init=1;
    logic [2:0] sent=0,consumed=0;
    logic pending=0,missed=0;
    wire issue,ack,rx,wire_tx,duplicate,retry,crc;
    wire [127:0] out;
    wire [127:0] payload={32'h22000000,93'd0,sent};
    mlu_ring_edge dut(.clk(clk),.rst_n(!init),.up_i(up),.corrupt_i(flip),.drop_ack_i(erase),
        .tx_i(!init && !pending && sent<3),.ready_i(!stall),.word_i(payload),
        .issued_o(issue),.acked_o(ack),.received_o(rx),.word_o(out),.wire_o(wire_tx),
        .duplicate_o(duplicate),.retry_o(retry),.crc_o(crc));
    always @(posedge clk)begin
        init<=0;
        if(!init)begin
            assert(consumed<=sent && sent<=consumed+1);
            if(issue)sent<=sent+1;
            if(rx)begin
                assert(!stall && up && !flip && out[95:0]=={93'd0,consumed});
                consumed<=consumed+1;
                if(erase)missed<=1;
            end
            if(ack)assert((pending || issue) && (rx || consumed==sent));
            if(!pending)assert(sent==consumed);
            if(duplicate)assert(!rx && pending && consumed==sent);
            pending<=(pending || issue) && !ack;
            cover(missed && sent==3 && !pending && consumed==3);
            cover(retry && rx);
        end
    end
endmodule
