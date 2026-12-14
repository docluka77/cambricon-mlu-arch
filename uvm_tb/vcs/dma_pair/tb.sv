`timescale 1ns/1ps
`include "uvm_macros.svh"
interface pair_if(input bit clk);
    bit rst,start,take;
    logic ready,valid,bad;
    bit [31:0] tag;
    logic [31:0] ret;
    bit [63:0] weights;
    bit [15:0] bias;
    bit [7:0][63:0] x;
    bit [3:0] up,flip,loss;
    logic [3:0][7:0][33:0] result;
    logic [1:0][3:0][7:0][31:0] partial;
    logic [3:0][127:0] packet;
    logic [3:0][4:0] used;
    logic [3:0] tx,rx,retry,dup,crc;
    logic [1:0] submit,active;
    logic [3:0][1:0] grant,ack,offer,arrival;
    logic [1:0][3:0][31:0] retired;
endinterface
package pair_pkg;
    import uvm_pkg::*;
    class pair_test extends uvm_test;
        `uvm_component_utils(pair_test)
        virtual pair_if v;
        int mode,bias,gold[256];
        bit [63:0] x[256],w;
        int signed partial[4][256];
        int hops[2][4],seen[4],job[2],accepted[2],started[2];
        int pushes[4],acks[4],owners[4][2],last[4],overlap,mixed,contended;
        int issued,done,clocks,crc,down,lost,replay,dup,two,full,flits,submitted,stall;
        function new(string name,uvm_component parent);super.new(name,parent);endfunction
        function automatic int tag(int n);return 32'hffff_fff9+(mode==3 ? n/2 : n);endfunction
        task run_phase(uvm_phase phase);
            int fd,id,label,age,wait_out;
            string path;
            phase.raise_objection(this);
            if(!uvm_config_db#(virtual pair_if)::get(this,"","bus",v) ||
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
                if(|v.submit)age=0;else age++;
                for(int c=0;c<2;c++)if(v.submit[c]) begin
                    int n;
                    n=2*started[c]+c;
                    if(n>=issued || n<done || n>done+1) `uvm_fatal("SUBMIT","duplicate or skipped command")
                    for(int r=0;r<4;r++)for(int j=0;j<8;j++)
                        if(v.partial[c][r][j]!==partial[r][8*n+j])
                            `uvm_fatal("SHARD",$sformatf("job=%d rank=%d lane=%d",n,r,j))
                    submitted++;job[c]=n;started[c]++;
                end
                if(&v.active)overlap++;
                if(mode && |v.active) begin
                    if(age==1) v.flip[(done+1)%4]=1;
                    if(age<=3) v.loss[(done+2)%4]=1;
                    if(age>=2 && age<35)v.up[done%4]=0;
                    if(mode>=2 && age>3 && age<170) for(int r=0;r<4;r++)begin
                        if(!$urandom_range(6))v.up[r]=0;
                        v.flip[r]=!$urandom_range(5);v.loss[r]=!$urandom_range(3);
                    end
                    if(mode==3 && age>=13 && age<74) v.up=0;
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
                    if($isunknown({v.grant[r],v.ack[r],v.arrival[r]}) ||
                        !$onehot0(v.grant[r]) || !$onehot0(v.ack[r]) || !$onehot0(v.arrival[r]))
                        `uvm_fatal("ARBITER","bad ownership")
                    if(pushes[r]-acks[r]!=v.used[r]) `uvm_fatal("CREDIT","window accounting")
                    if(|v.ack[r])begin
                        if(acks[r]==pushes[r] || v.ack[r]!=(2'b01<<owners[r][acks[r]%2]))
                            `uvm_fatal("OWNER","wrong cumulative receipt")
                        acks[r]++;
                    end
                    if(|v.grant[r])begin
                        int c;
                        c=v.grant[r][1];
                        if(v.offer[r]==3) begin
                            if(last[r]==c && pushes[r]>0) `uvm_fatal("FAIR","repeated contested grant")
                            contended++;
                        end
                        last[r]=c;owners[r][pushes[r]%2]=c;pushes[r]++;
                    end
                    if(v.used[r]==2 && owners[r][0]!=owners[r][1])mixed++;
                    if(v.rx[r])begin
                        int h,j,terms,c,n;
                        longint signed answer;
                        c=v.packet[r][125];n=job[c];
                        if(v.arrival[r]!=(2'b01<<c) || !v.active[c] || n>=issued || n<done)
                            `uvm_fatal("ROUTE","delivered outside context")
                        h=hops[c][r]/2;j=2*((r+8-h)%4)+hops[c][r]%2;
                        answer=0;terms=h<3?h+1:4;
                        for(int k=0;k<terms;k++)answer+=partial[(r+4-k)%4][8*n+j];
                        if(h>=6 || !v.up[r] || v.flip[r] ||
                           v.packet[r][127:112]!=={hops[c][r][0]?2'b11:2'b01,c[0],4'(r),4'((r+1)%4),5'(seen[r])} ||
                           v.packet[r][95:0]!=={tag(n),24'h52494e,3'(h),3'(j),answer[33:0]})
                            `uvm_fatal("HOP","bad route, data, sequence or frame")
                        seen[r]++;hops[c][r]++;flits++;accepted[c]++;
                    end
                end
                if(!v.valid && wait_out) `uvm_fatal("STALL","result withdrawn")
                if(v.valid) begin
                    if(done>=issued || v.ret!==tag(done)) `uvm_fatal("TAG","duplicate or wrong result")
                    for(int r=0;r<4;r++)begin
                        if(hops[done%2][r]!=12 || v.retired[done%2][r]!==28*(done/2+1)) `uvm_fatal("COUNT","early retirement")
                        for(int j=0;j<8;j++)if(v.result[r][j]!==34'($signed(gold[8*done+j])))
                            `uvm_fatal("RESULT","SRAM readback mismatch")
                    end
                    if(v.take)begin
                        for(int r=0;r<4;r++)hops[done%2][r]=0;
                        done++;wait_out=0;
                    end else begin wait_out++;stall++;end
                end
                @(negedge v.clk);
            end
            v.start=0;
            repeat(16)begin
                if(v.bad!==0 || v.valid!==0 || v.tx!==0 || v.used!==0 || !v.ready) `uvm_fatal("DRAIN","leftover")
                @(negedge v.clk);
            end
            if(!overlap || !mixed || !contended || accepted[0]!=768 || accepted[1]!=768 || !full || !two || !stall || flits!=1536 || issued!=done || submitted!=done ||
               (mode && (!down || !crc || !lost || !replay || !dup)) || (!mode && replay))
                `uvm_fatal("COVER","coverage")
            `uvm_info("NEW_UVM_PASS",$sformatf("jobs=%0d flits=%0d two=%0d full=%0d crc=%0d down=%0d lost=%0d replay=%0d dup=%0d stall=%0d cycles=%0d overlap=%0d mixed=%0d contended=%0d",done,flits,two,full,crc,down,lost,replay,dup,stall,clocks,overlap,mixed,contended),UVM_NONE)
            phase.drop_objection(this);
        endtask
    endclass
endpackage
module pair_top;
    import uvm_pkg::*;import pair_pkg::*;
    bit clk;always #5 clk=~clk;
    pair_if b(clk);
    mlu_dma_pair dut(.clk(clk),.rst_n(b.rst),.valid_i(b.start),.ready_i(b.take),
        .ready_o(b.ready),.valid_o(b.valid),.fault_o(b.bad),.tag_i(b.tag),
        .features_i(b.x),.weights_i(b.weights),.bias_pair_i(b.bias),
        .up_i(b.up),.corrupt_i(b.flip),.drop_ack_i(b.loss),.tag_o(b.ret),.result_o(b.result));
    assign b.partial=dut.partial;
    assign b.packet=dut.delivered;
    assign b.tx=dut.tx;assign b.retry=dut.retry;assign b.dup=dut.dup;
    assign b.crc=dut.crc;assign b.submit=dut.submit;assign b.active=dut.active;
    assign b.grant=dut.issued;assign b.ack=dut.acked;assign b.offer=dut.offer;
    assign b.arrival=dut.arrival;
    for(genvar i=0;i<4;i++) begin
        assign b.rx[i]=|dut.arrival[i];
        assign b.used[i]=dut.hop[i].link.phy.used;
        for(genvar c=0;c<2;c++)assign b.retired[c][i]=dut.stream[c].rank[i].unit.retired;
    end
    initial begin uvm_config_db#(virtual pair_if)::set(null,"*","bus",b);run_test();end
endmodule
