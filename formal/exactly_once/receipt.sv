// Return a score before any receipt. Allow each receipt to disappear.
// All replays carry the same tag and signed score. Old generations may
// arrive after host pop with the same 16-bit low tag.
module check(input logic clk,rst_n,drop,input logic [31:0] score);
    logic first=1,confirmed,rx;
    logic [4:0] t;
    logic [31:0] value;
    logic [2:0] count;
    wire [127:0] msg={7'd3,4'd3,21'd0,32'h00010033,32'h53434f52,value};
    wire [3:0] lv,tr;
    wire [3:0][127:0] ld;
    wire ready,good,fault;
    wire [127:0] result;
    wire [31:0] retries,miss,late;
    wire peer=t==4 || t==5 || t==7;
    wire [1:0] src=peer?(t==7 ? 2 : 2'(t-4)):3;
    wire arrive=peer || rx || t==14;
    wire [127:0] data={5'd0,src,msg[120:0]};
    mlu_oam_recovery #(.RETRY(2),.DEADLINE(16),.ACK_ERASURE(1)) dut(
       .clk(clk),.rst_n(rst_n),.reserve_i(t==0 || t==13),.tag_i(t==0?32'h00010033:32'h00020033),
       .pop_i(t==12),.tx_valid_i(t==1?4'b1000:4'd0),.tx_ready_o(tr),
       .tx_data_i({msg,384'd0}),.link_valid_o(lv),.link_ready_i(4'hf),.link_data_o(ld),
       .rx_valid_i(arrive),.rx_ready_o(ready),.rx_data_i(data),
       .out_valid_o(good),.out_ready_i(1'b1),.out_data_o(result),
       .replay_o(retries),.timeout_o(miss),.stale_o(late),.fault_o(fault),
       .drop_receipt_i(drop && rx));
    always @(posedge clk) begin
        assume(rst_n==!first);
        first<=0;
        if(!rst_n) begin t<=0;value<=score;count<=0;confirmed<=0;rx<=0;end
        else begin
            t<=t+1;rx<=lv[3];
            if(rx && !drop) confirmed<=1;
            if(lv[3]) begin assert(ld[3]==msg);count<=count+1;end
            assert(!fault && ready && miss==0);
            assert(good==(t==3 || peer));
            if(good) assert(result==data);
            if(t==16) begin
                assert(count>=1 && count<=3 && retries==count-1 && late==count);
                cover(count==3 && !confirmed);
                cover(count==1 && confirmed);
            end
        end
    end
endmodule
