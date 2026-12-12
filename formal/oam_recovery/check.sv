// Arbitrary signed score and optional last retry delivery. The late
// packet uses the same low tag as the next job and a different epoch.
module check(input logic clk,rst_n,deliver,input logic [31:0] score);
    logic first=1;
    logic [4:0] t;
    logic rescued;
    logic [31:0] value;
    always_ff @(posedge clk) begin
        first<=0;
        if(!rst_n) begin t<=0;rescued<=deliver;value<=score;end
        else t<=t+1;
    end
    wire [31:0] old_id=32'h00010033,new_id=32'h00020033;
    wire [127:0] orig={7'd3,4'd3,21'd0,old_id,32'h53434f52,value};
    wire [1:0] src=t<=4 ? 2'(t-2) : 3;
    wire [127:0] incoming={5'd0,src,4'd3,21'd0,old_id,32'h53434f52,value};
    wire [3:0] lv,tr;
    wire [3:0][127:0] ld;
    wire rx_ok,good,fault;
    wire [127:0] result;
    wire [31:0] retries,miss,late;
    wire peers=t>=2 && t<=4;
    wire arrive=peers || (t==9 && rescued) || t==12 || t==15;
    mlu_oam_recovery #(.RETRY(2),.DEADLINE(10)) dut(
       .clk(clk),.rst_n(rst_n),.reserve_i(t==0 || t==14),.tag_i(t==0?old_id:new_id),
       .pop_i(t==13),.tx_valid_i(t==1?4'b1000:4'd0),.tx_ready_o(tr),
       .tx_data_i({orig,384'd0}),.link_valid_o(lv),.link_ready_i(4'hf),.link_data_o(ld),
       .rx_valid_i(arrive),.rx_ready_o(rx_ok),.rx_data_i(incoming),
       .out_valid_o(good),.out_ready_i(1'b1),.out_data_o(result),
       .replay_o(retries),.timeout_o(miss),.stale_o(late),.fault_o(fault));
    always @(posedge clk) begin
        assume(rst_n==!first);
        if(rst_n) begin
            assert(!fault);
            assert(lv==((t==2 || t==5 || t==8) ? 8 : 0));
            if(lv[3]) assert(ld[3]==orig);
            if(arrive) assert(rx_ok);
            assert(good==(peers || (rescued ? t==9 : t==11)));
            if(good) assert(result==((t==11) ? {orig[127:64],32'h4d495353,32'd0} : incoming));
            if(t==16) begin
                assert(retries==2 && miss==!rescued && late==2);
                cover(rescued && value[31]);cover(!rescued && value[31]);
            end
        end
    end
endmodule
