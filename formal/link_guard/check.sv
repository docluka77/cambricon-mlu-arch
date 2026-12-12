// Unconstrained lock chatter, outages and backpressure. A separate
// shift history models three consecutive samples in each phase.
module check(input logic clk,rst_n,down,blocked,locked);
    logic first=1;
    logic [2:0] stall,lock;
    logic isolated,reset,usable;
    logic [31:0] count;
    logic train,quarantine,flap;
    logic [31:0] recoveries;
    mlu_link_guard #(.STALL_LIMIT(3),.LOCK_CYCLES(3)) dut(
        .clk(clk),.rst_n(rst_n),.down_i(down),.blocked_i(blocked),.locked_i(locked),
        .usable_o(usable),.isolated_o(isolated),.reset_o(reset),.recoveries_o(count));
    always @(posedge clk) begin
        first<=0;
        assume(rst_n==!first);
        if(!rst_n) begin
            stall<=0;lock<=0;quarantine<=0;train<=0;recoveries<=0;flap<=0;
        end else begin
            assert(isolated==quarantine);
            assert(reset==(quarantine && !train));
            assert(usable==(!quarantine && !down));
            assert(count==recoveries);
            stall<={stall[1:0],!quarantine && (down || blocked)};
            lock<={lock[1:0],train && !down && locked};
            if(!quarantine) begin
                if(&stall[1:0] && (down || blocked)) quarantine<=1;
            end else if(down) begin
                train<=0;
                if(train) flap<=1;
            end else if(!train) train<=1;
            else if(&lock[1:0] && locked) begin
                quarantine<=0;train<=0;recoveries<=recoveries+1;
            end
            cover(flap && usable && count==1);
            cover(count==2 && usable);
        end
    end
endmodule
