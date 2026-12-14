"""Prove the real admission/retirement logic with arbitrary rank latencies."""
from pathlib import Path
s=Path("rtl/mlu_dma_pair.sv").read_text().split("module mlu_dma_pair(")[1]
body=s[s.index("    typedef enum"):s.index("        for(genvar r=0;r<4;r++)begin: rank")]
body=body.replace("wire [1:0][3:0] done,stored,bad,valid,fault;","wire [1:0][3:0] bad=0,fault=0;")
body=body.replace("    assign result_o=readback[head[0]];","")
assert "assign valid_o=" in body and "if(pop && head==slot[c])" in body
print("""module queue(input logic clk,valid_i,ready_i,input logic [31:0] tag_i,
                   input logic [1:0][3:0] done,stored,valid);
    logic rst_n=0;
    wire ready_o,valid_o,fault_o;
    wire [31:0] tag_o;
    wire [7:0][63:0] features_i=0;
    wire [63:0] weights_i=0;
    wire [15:0] bias_pair_i=0;
""" + body + """
        always @(posedge clk) if(rst_n)begin
            assert(slot[c][0]==1'(c));
            if(state[c]!=IDLE)assert(live[slot[c]]);
            if(submit[c] || take[c])assert(tag==fifo[slot[c]][623:592]);
        end
    end
    logic [2:0] depth=0;
    logic [3:0][31:0] model;
    logic stall=0,early=0,full=0;
    logic [31:0] prev_tag;
    always @(posedge clk)begin
        rst_n<=1;
        if(rst_n)begin
            assert(depth<=4 && ready_o==(depth<4));
            assert(depth==live[0]+live[1]+live[2]+live[3]);
            if(valid_o)assert(depth>0 && tag_o==model[0]);
            if(stall)assert(valid_o && tag_o==prev_tag);
            stall<=valid_o && !ready_i;
            prev_tag<=tag_o;
            if(pop)model<=model>>32;
            if(push)model[2'(depth-pop)]<=tag_i;
            depth<=depth+push-pop;
            if(state[~head[0]]==HOLD && !valid_o)early<=1;
            if(depth==4)full<=1;
            cover(full && early && depth==0);
            cover(stall && push && valid_o);
        end
    end
endmodule""")
