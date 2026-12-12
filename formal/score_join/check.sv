module check(input logic clk,rst_n,
             input logic [3:0][31:0] values,
             input logic [3:0] misses,cancels,input logic duplicate);
    bit first=1;
    logic [3:0] t;
    logic [3:0][31:0] v;
    logic [3:0] miss,cancel;
    logic dup;
    always_ff @(posedge clk) begin
        if(!rst_n) begin
            t<=0;v<=values;miss<=misses & ~cancels;cancel<=cancels;dup<=duplicate;
        end else t<=t+1'b1;
    end
    wire [31:0] older=32'h12340001;
    wire [31:0] newer=32'h12350001;
    wire valid,fault,space,rx_ready;
    wire [31:0] stamp;
    wire signed [33:0] result;
    wire [3:0] dropped,killed;
    wire signed [33:0] a={{2{v[0][31]}},v[0]};
    wire signed [33:0] b={{2{v[1][31]}},v[1]};
    wire signed [33:0] c={{2{v[2][31]}},v[2]};
    wire signed [33:0] d={{2{v[3][31]}},v[3]};
    wire signed [33:0] sum=(a+c)+(b+d);
    // The younger group completes first. Hold the older result after
    // arrival while sending an optional duplicate of a younger shard.
    wire young=t<6 || t==10;
    wire [1:0] s=young ? t[1:0] : ~t[1:0];
    wire [31:0] kind=young && cancel[s] ? 32'h43414e43 :
                     young && miss[s] ? 32'h4d495353 : 32'h53434f52;
    wire [31:0] word=kind==32'h53434f52 ? v[s] : 0;
    wire [127:0] packet={5'b0,s,4'd3,21'd0,(young?newer:older),kind,word};
    mlu_oam_score_join dut(.clk(clk),.rst_n(rst_n),.reserve_i(t<2),.tag_i(t==0?older:newer),
        .space_o(space),.rx_valid_i((t>=2 && t<10) || (t==10 && dup)),.rx_ready_o(rx_ready),
        .rx_i(packet),.valid_o(valid),.ready_i(t>=12),.tag_o(stamp),.score_o(result),
        .missing_o(dropped),.canceled_o(killed),.fault_o(fault));
    always @(posedge clk) begin
        first<=0;assume(rst_n==!first);
        if(rst_n) begin
            if(t<2) assert(space);
            assert(fault==(dup && t>=11));
            assert(valid==(t>=10 && t<=13));
            if(t>=10 && t<=12) assert(stamp==older && result==sum && {dropped,killed}==0);
            if(t==13) assert(stamp==newer && dropped==miss && killed==cancel &&
                         result==((|miss || |cancel)?34'sd0:sum));
            cover(t==13 && dup && |miss && |cancel && sum< -34'sd2147483648);
        end
    end
endmodule
