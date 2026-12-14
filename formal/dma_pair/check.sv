module dual(input logic clk,up,erase,flip,input logic [1:0] offer,room);
    logic init=1,lost=0,poison=0,prefer=0;
    logic [2:0] sent=0,acked=0,seen=0;
    logic [3:0] vc=0;
    wire [1:0] issue,ack,rx;
    wire [127:0] record;
    wire tx,retry,dup,crc;
    wire [1:0] valid=sent<4 ? offer : 0;
    wire [1:0][127:0] payload;
    for(genvar c=0;c<2;c++)assign payload[c]={32'h22000000,92'd0,1'(c),sent};
    mlu_dual_edge link(.clk(clk),.rst_n(!init),.up_i(up),.corrupt_i(flip),
        .drop_ack_i(erase),.offer_i(valid),.room_i(room),.words_i(payload),
        .issued_o(issue),.acked_o(ack),.received_o(rx),.delivered_o(record),
        .wire_o(tx),.retry_o(retry),.dup_o(dup),.crc_o(crc));
    wire expected=seen==sent ? issue[1] : vc[seen[1:0]];
    always @(posedge clk) begin
        init<=0;
        if(!init)begin
            assert(acked<=seen && seen<=sent && sent<=acked+2);
            assert(link.phy.used==sent-acked);
            if(|issue)begin
                assert(sent<4 && (issue&valid)==issue && issue!=3);
                if(&valid)assert(issue[1]==prefer);
                prefer<=issue[0];
                vc[sent[1:0]]<=issue[1];
                sent<=sent+1;
            end
            if(|ack)begin
                assert(acked<seen && ack==(2'b01<<vc[acked[1:0]]));
                acked<=acked+1;
            end
            if(|rx)begin
                assert(seen<sent+(|issue) && up && !flip && room[expected]);
                assert(rx==(2'b01<<expected) && record[95:0]=={92'd0,expected,seen});
                seen<=seen+1;
                if(erase)lost<=1;
            end
            if(crc)poison<=1;
            if(dup)assert(!rx);
            cover(sent==2 && acked==0 && vc[0]!=vc[1]);
            cover(lost && poison && acked==4);
            cover(dup && lost);
            cover(|rx && retry);
        end
    end
endmodule
