// No premature ACK, duplicate or missing commit in an arbitrary
// stop-and-wait stream. ACK erasures and unavailable cycles are unbounded.
module check(input logic clk,rst_n,request,usable,crc_ok,erase,down,local_reset,
             input logic [127:0] data);
    logic first=1,wait_ack,consumed,saw_reset;
    logic [127:0] shadow;
    logic [4:0] commits,admissions;
    wire pending,force_reset,accept,duplicate,ack;
    wire [127:0] saved;
    wire up=usable && !down && !local_reset && !force_reset;
    wire start=up && request && !pending;
    wire good=up && (pending || start) && crc_ok;
    mlu_packet_retry retry(clk,rst_n,down,local_reset,start,ack,data,pending,force_reset,saved);
    mlu_delivery_phase phase(clk,rst_n,good,erase,accept,duplicate,ack);
    always @(posedge clk) begin
        assume(rst_n==!first);
        first<=0;
        if(!rst_n) begin
            wait_ack<=0;consumed<=0;saw_reset<=0;commits<=0;admissions<=0;
        end else begin
            assert(pending==wait_ack);
            assert(accept==(good && !consumed));
            assert(duplicate==(good && consumed));
            assert(ack==(good && !erase));
            assert(commits+(wait_ack && !consumed)==admissions);
            if(wait_ack) assert(saved==shadow);
            if(start) begin shadow<=data;admissions<=admissions+1;end
            if(accept) commits<=commits+1;
            if(local_reset && consumed) saw_reset<=1;
            if(ack) saw_reset<=0;
            wait_ack<=(wait_ack || start) && !ack;
            consumed<=(consumed || good) && !ack;
            cover(duplicate && ack && saw_reset && commits>1);
        end
    end
endmodule
