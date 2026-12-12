// One rejected unicast with arbitrary payload, outage and lock chatter.
// The single-cycle local PCS model acknowledges the first retry after
// reset. An outage during the internal replay must force a reset first.
module check(input logic clk,rst_n,locked,down,input logic [127:0] payload);
    logic cut,first=1,issued,retired,reset_seen;
    logic [127:0] expected;
    wire pending,restart,reset,usable,isolated;
    wire [127:0] saved;
    wire [31:0] recovered;
    wire accept=rst_n && !issued;
    wire outage=cut || (issued && down);
    wire ack=pending && usable;
    mlu_link_guard #(.STALL_LIMIT(3),.LOCK_CYCLES(3)) guard(
        clk,rst_n,outage||restart,1'b0,locked,usable,isolated,reset,recovered);
    mlu_packet_retry dut(clk,rst_n,outage,reset,accept,ack,payload,pending,restart,saved);
    always @(posedge clk) begin
        first<=0;
        assume(rst_n==!first);
        if(!rst_n) begin cut<=0;issued<=0;retired<=0;reset_seen<=0;end
        else begin
            cut<=accept;
            if(issued && !reset_seen && !cut) assert(restart || reset);
            if(accept) begin issued<=1;expected<=payload;end
            if(reset) reset_seen<=1;
            if(ack) retired<=1;
            assert(pending==(issued && !retired));
            if(pending) assert(saved==expected);
            if(ack) assert(!retired && reset_seen && recovered!=0);
            cover(retired && recovered==1);
        end
    end
endmodule
