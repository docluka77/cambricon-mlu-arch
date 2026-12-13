"""Extract the actual queue and barrier logic. Abstract the DMA completion latency."""
from pathlib import Path
import sys
s=Path('rtl/mlu_dma_allreduce.sv').read_text()
q=s[s.index('    typedef enum',s.index('module mlu_dma_allreduce')):s.index('    for(genvar r=0;r<4;r++)begin: rank')]
assert 'fifo[head]' in q and 'used<=used+' in q
p=Path(sys.argv[1])
p.write_text("""module queue(input logic clk,valid_i,ready_i,
    input logic [31:0] tag_i,input logic [7:0] payload,
    input logic made,reduced,written);
    logic rst_n=0;
    wire [511:0] features_i={504'd0,payload};
    wire [63:0] weights_i=0;
    wire [15:0] bias_pair_i=0;
    wire [31:0] tag_o;
    wire valid_o,ready_o,fault_o;
"""+q+"""
    assign broken=0;
    assign bad=0;
    assign available=1;
    assign done={4{made}};
    assign valid={4{reduced}};
    assign stored={4{written}};
    assign ring_tag=tag_o;
    logic [39:0] gold [4];
    logic [2:0] count=0;
    logic [3:0] n=0;
    always @(posedge clk)begin
        rst_n<=1;
        if(rst_n)begin
            assert(!fault_o && used==count && count<=4);
            assert(ready_o==(count<4));
            if(launch || valid_o || count!=0)begin
                assert(count!=0);
                assert({tag_o,x[0][7:0]}==gold[0]);
            end
            if(pop)begin
                for(int k=0;k<3;k++)gold[k]<=gold[k+1];
                n<=n+1;
            end
            if(push)gold[count-3'(pop)]<={tag_i,payload};
            count<=count+3'(push)-3'(pop);
            cover(push && pop);
            cover(n>=4 && count==4);
        end
    end
endmodule
""")
