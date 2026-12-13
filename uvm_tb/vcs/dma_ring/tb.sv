`timescale 1ns/1ps
`include "uvm_macros.svh"
interface dma_if(input bit clk);
    bit rst,start,take;
    logic ready,valid,bad;
    bit [31:0] tag;
    logic [31:0] ret;
    bit [63:0] weights;
    bit [15:0] bias;
    bit [7:0][63:0] x;
    bit [3:0] up,flip,loss;
    logic [3:0][7:0][33:0] result;
    logic [3:0][7:0][31:0] partial;
    logic [3:0][127:0] packet;
    logic [3:0][4:0] used;
    logic [3:0] tx,rx,retry,dup,crc;
    logic submit;
    logic [3:0][31:0] retired;
endinterface
package dma_pkg;
    import uvm_pkg::*;
    class dma_test extends uvm_test;
        `uvm_component_utils(dma_test)
        virtual dma_if v;
        int mode,bias,gold[256];
        bit [63:0] x[256],w;
        int signed partial[4][256];
        int hops[4],seen[4];
        int issued,done,clocks,crc,down,lost,replay,dup,two,full,flits,submitted,stall;
        function new(string name,uvm_component parent);super.new(name,parent);endfunction
        function automatic int tag(int n);return 32'hffff_fff9+n;endfunction
        task run_phase(uvm_phase phase);
            int fd,id,label,age,wait_out;
            string path;
            phase.raise_objection(this);
            if(!uvm_config_db#(virtual dma_if)::get(this,"","bus",v) ||
               !$value$plusargs("CASES=%s",path) || !$value$plusargs("MODE=%d",mode))
                `uvm_fatal("CFG","missing inputs")
            fd=$fopen(path,"r");
            if(!fd || $fscanf(fd,"%h %d",w,bias)!=2) `uvm_fatal("CFG","weights")
            for(int n=0;n<256;n++)begin
                if(n<90)begin
                    if($fscanf(fd,"%d %h %d %d",id,x[n],gold[n],label)!=4) `uvm_fatal("CFG","case")
                end else x[n]={$urandom,$urandom};
                for(int r=0;r<4;r++) begin
                    partial[r][n]=r==0?bias:0;
                    for(int k=2*r;k<2*r+2;k++)
                        partial[r][n]+=$signed(x[n][8*k+:8])*$signed(w[8*k+:8]);
                end
                if(n>=90) gold[n]=partial[0][n]+partial[1][n]+partial[2][n]+partial[3][n];
            end
            $fclose(fd);
            v.up=15;repeat(6)@(negedge v.clk);v.rst=1;
            while(done<32)begin
                clocks++;
                if(clocks>150000) `uvm_fatal("TIMEOUT","no progress")
                v.start=issued<32;
                if(v.start) begin
                    v.tag=tag(issued);v.weights=w;v.bias[7:0]=bias/64;v.bias[15:8]=bias%64;
                    for(int j=0;j<8;j++)v.x[j]=x[8*issued+j];
                    if(issued==1 && $test$plusargs("BAD_INPUT"))v.x[2][16]^=1;
                end
                v.up=15;v.flip=0;v.loss=0;
                if(v.submit)begin
                    if(submitted!=done) `uvm_fatal("SUBMIT","duplicate")
                    for(int r=0;r<4;r++)for(int j=0;j<8;j++)
                        if(v.partial[r][j]!==partial[r][8*done+j])
                            `uvm_fatal("SHARD",$sformatf("job=%d rank=%d lane=%d got=%h ref=%h",done,r,j,v.partial[r][j],partial[r][8*done+j]))
                    submitted++;age=0;
                end else age++;
                if(mode && submitted>done) begin
                    if(age==1) v.flip[(done+1)%4]=1;
                    if(age<=2) v.loss[(done+2)%4]=1;
                    if(age>=2 && age<35)v.up[done%4]=0;
                    if(mode==2 && age>3 && age<170) for(int r=0;r<4;r++)begin
                        if(!$urandom_range(6))v.up[r]=0;
                        v.flip[r]=!$urandom_range(5);v.loss[r]=!$urandom_range(3);
                    end
                end
                v.take=v.valid && wait_out>=4 && $urandom_range(2)!=0;
                #1;
                if(v.bad!==0 || $isunknown({v.ready,v.valid,v.tx,v.rx,v.used,v.retry}))
                    `uvm_fatal("FAULT","bad transaction")
                if(v.start && v.ready)issued++;
                if(issued-done>4) `uvm_fatal("CREDIT","overflow")
                if(issued-done==4)full++;
                for(int r=0;r<4;r++)begin
                    if(v.used[r]>2) `uvm_fatal("WINDOW","overflow")
                    if(v.used[r]==2)two++;
                    if(v.tx[r] && !v.up[r])down++;
                    if(v.crc[r])crc++;
                    if(v.rx[r] && v.loss[r])lost++;
                    if(v.retry[r])replay++;
                    if(v.dup[r])dup++;
                    if(v.rx[r])begin
                        int h,j,terms;
                        longint signed answer;
                        h=hops[r]/2;j=2*((r+8-h)%4)+hops[r]%2;
                        answer=0;terms=h<3?h+1:4;
                        for(int k=0;k<terms;k++)answer+=partial[(r+4-k)%4][8*done+j];
                        if(h>=6 || !v.up[r] || v.flip[r] ||
                           v.packet[r][127:112]!=={hops[r][0]?2'b11:2'b01,1'b1,4'(r),4'((r+1)%4),5'(seen[r])} ||
                           v.packet[r][95:0]!=={tag(done),24'h52494e,3'(h),3'(j),answer[33:0]})
                            `uvm_fatal("HOP","bad route, data, sequence or frame")
                        seen[r]++;hops[r]++;flits++;
                    end
                end
                if(!v.valid && wait_out) `uvm_fatal("STALL","result withdrawn")
                if(v.valid) begin
                    if(done>=issued || v.ret!==tag(done)) `uvm_fatal("TAG","duplicate or wrong result")
                    for(int r=0;r<4;r++)begin
                        if(hops[r]!=12 || v.used[r] || v.retired[r]!==28*(done+1)) `uvm_fatal("COUNT","early retirement")
                        for(int j=0;j<8;j++)if(v.result[r][j]!==34'($signed(gold[8*done+j])))
                            `uvm_fatal("RESULT","SRAM readback mismatch")
                    end
                    if(v.take)begin
                        done++;wait_out=0;
                        for(int r=0;r<4;r++)hops[r]=0;
                    end else begin wait_out++;stall++;end
                end
                @(negedge v.clk);
            end
            v.start=0;
            repeat(16)begin
                if(v.bad!==0 || v.valid!==0 || v.tx!==0 || !v.ready) `uvm_fatal("DRAIN","leftover")
                @(negedge v.clk);
            end
            if(!full || !two || !stall || flits!=1536 || issued!=done || submitted!=done ||
               (mode && (!down || !crc || !lost || !replay || !dup)) || (!mode && replay))
                `uvm_fatal("COVER","coverage")
            `uvm_info("NEW_UVM_PASS",$sformatf("jobs=%0d flits=%0d two=%0d full=%0d crc=%0d down=%0d lost=%0d replay=%0d dup=%0d stall=%0d cycles=%0d",done,flits,two,full,crc,down,lost,replay,dup,stall,clocks),UVM_NONE)
            phase.drop_objection(this);
        endtask
    endclass
endpackage
module dma_top;
    import uvm_pkg::*;import dma_pkg::*;
    bit clk;always #5 clk=~clk;
    dma_if b(clk);
    mlu_dma_allreduce dut(.clk(clk),.rst_n(b.rst),.valid_i(b.start),.ready_i(b.take),
        .ready_o(b.ready),.valid_o(b.valid),.fault_o(b.bad),.tag_i(b.tag),
        .features_i(b.x),.weights_i(b.weights),.bias_pair_i(b.bias),
        .up_i(b.up),.corrupt_i(b.flip),.drop_ack_i(b.loss),.tag_o(b.ret),.result_o(b.result));
    assign b.partial=dut.partial;
    assign b.packet=dut.ring.delivered;
    assign b.tx=dut.tx;assign b.rx=dut.rx;assign b.retry=dut.retry;assign b.dup=dut.dup;
    assign b.crc=dut.crc;assign b.submit=dut.submit && dut.available;
    for(genvar i=0;i<4;i++) begin
        assign b.used[i]=dut.ring.node[i].pipelined.link.used;
        assign b.retired[i]=dut.rank[i].unit.retired;
    end
    initial begin uvm_config_db#(virtual dma_if)::set(null,"*","bus",b);run_test();end
endmodule
