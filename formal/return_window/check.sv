// Bounded two-entry instance. No bound on stalls or forward erasures.
// Arbitrary (even stale) ACK inputs cannot confirm an unseen tag.
module check(input logic clk,rst_n,input logic [1:0] permit,loss,take,ack,
    input logic [1:0][31:0] ack_id,input logic [41:0] x,y);
    logic init=1;
    logic [1:0] held,arrived,dup,tx,stale,active,seen[2];
    logic [1:0][73:0] payload,saved;
    logic [73:0] reference[2];
    logic [1:0] n;
    logic ready;
    wire [1:0] v;
    wire [31:0] tag;
    mlu_collective_window #(.W(1),.D(2)) dut(
        clk,rst_n,n<2,ready,reference[n[0]],permit,loss,take,v,payload,
        tx,dup,arrived,tag,ack,ack_id,stale,active);
    always @(posedge clk) begin
        assume(rst_n==!init);
        init<=0;
        if (!rst_n) begin
            reference[0]<={32'h00010007,x};reference[1]<={32'h00020007,y};
            n<=0;held<=0;seen[0]<=0;seen[1]<=0;
        end else begin
            if(n<2 && ready) n<=n+1'b1;
            held<=v & ~take;saved<=payload;
            for(int d=0;d<2;d++) begin
                if(held[d]) assert(v[d] && payload[d]==saved[d]);
                if(v[d]) begin
                    logic idx;
                    idx=payload[d][59];
                    assert(idx<n && payload[d]==reference[idx] && !seen[idx][d]);
                    if(take[d]) seen[idx][d]<=1;
                end
                if(ack[d] && ack_id[d]!=32'h00010007 && ack_id[d]!=32'h00020007)
                    assert(stale[d]);
                for(int i=0;i<2;i++) if(n>i && !active[i])
                    assert(seen[i][d] || (v[d] && payload[d]==reference[i]));
            end
            cover(active==3 && |dup);
            cover(n==2 && active==0 && &seen[0] && &seen[1]);
        end
    end
endmodule
