`timescale 1ns/1ps
`include "uvm_macros.svh"
interface ring_if(input logic clk);
    bit rst_n,start;
    logic available,bad;
    bit [31:0] tag;
    logic [31:0] returned;
    logic [3:0][7:0][31:0] shards;
    logic [3:0][7:0][33:0] sums;
    bit [3:0] up,flip,loss,take;
    logic [3:0] valid,transmit,accepted,retried,duplicate,crc;
    logic [3:0][127:0] wire_data;
endinterface
package ring_pkg;
    import uvm_pkg::*;
    import mlu_pkg::*;
    import cam_model_pkg::*;
    class ring_driver extends digits_test;
        function new(string name,uvm_component parent);super.new(name,parent);endfunction
        task run_phase(uvm_phase phase);endtask
    endclass
    class ring_test extends uvm_test;
        `uvm_component_utils(ring_test)
        virtual ring_if f;
        ring_driver a[4];
        logic [63:0] x[90],w;
        int gold[90],bias;
        int signed shard[4][96];
        int seed_mode,accepted,tx,retry,dup,crc,down,stalls,cycles,acks,wraps;
        int hop[4],seq[4];
        longint signed refval[4][8];
        function new(string name,uvm_component parent);super.new(name,parent);endfunction
        function void build_phase(uvm_phase p);
            super.build_phase(p);
            if(!uvm_config_db#(virtual ring_if)::get(this,"","ring",f)) `uvm_fatal("CFG","ring")
            for(int s=0;s<4;s++)begin
                a[s]=new($sformatf("rank%0d",s),this);
                if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"",$sformatf("chip%0d",s),a[s].v))
                    `uvm_fatal("CFG","chip")
            end
        endfunction
        task run_chip(int s);
            logic [63:0] wb,weights,features,unused,data;
            int signed expected;
            wb=0;wb[7:0]=bias/64;wb[15:8]=bias%64;
            weights=0;weights[15:0]=w[16*s+:16];
            for(int b=0;b<4;b++)begin
                a[s].host(1,8+b,b==0?weights:(b==1 && s==0)?wb:64'd0,unused);
                a[s].dma(MEM_SPACE_SRAM,MEM_SPACE_WRAM,(8+b)*8,b*1024,1);
            end
            a[s].v.wram_ping_pong_sel=1;
            for(int n=0;n<90;n++)begin
                features=0;features[15:0]=x[n][16*s+:16];
                for(int b=0;b<4;b++)
                    a[s].host(1,20+b,b==0?features:(b==1 && s==0)?64'h0140:64'd0,unused);
                a[s].dma(MEM_SPACE_SRAM,MEM_SPACE_NRAM,160,0,4);
                a[s].host(1,40,64'hbadbadbadbadbadb,unused);
                a[s].matmul();
                a[s].dma(MEM_SPACE_NRAM,MEM_SPACE_SRAM,64,320,1);
                a[s].host(0,40,0,data);
                expected=s==0?bias:0;
                for(int k=2*s;k<2*s+2;k++) expected+=$signed(x[n][8*k+:8])*$signed(w[8*k+:8]);
                if(data[31:0]!==expected) `uvm_fatal("SHARD",$sformatf("s=%0d n=%0d got=%h want=%h",s,n,data,expected))
                shard[s][n]=data[31:0];
            end
        endtask
        function longint signed sum(int r,int j,int terms);
            longint signed v;
            v=0;
            for(int k=0;k<terms;k++) v+=refval[(r+4-k)%4][j];
            return v;
        endfunction
        task collect(int b);
            int age,link;
            bit [3:0] retired,held;
            logic [3:0][7:0][33:0] saved;
            longint signed expected;
            int phase_id,j;
            retired=0;held=0;age=0;link=b%4;
            if(!f.available) `uvm_fatal("EARLY","not ready")
            for(int s=0;s<4;s++)begin
                hop[s]=0;
                for(int k=0;k<8;k++)begin
                    if(b<12) refval[s][k]=shard[s][8*b+k];
                    else if(k==0) refval[s][k]=-64'sd2147483648;
                    else if(k==1) refval[s][k]=64'sd2147483647;
                    else refval[s][k]=$signed($urandom);
                    f.shards[s][k]=refval[s][k][31:0];
                end
            end
            if(b==1 && $test$plusargs("BAD_SHARD")) f.shards[1][2]^=1;
            f.start=1;f.tag={16'(b),16'hfffe};f.up=15;f.flip=0;f.loss=0;f.take=0;
            @(negedge f.clk);f.start=0;f.shards='x;
            while(retired!=15) begin
                age++;cycles++;
                if(age>3000 || f.bad!==0 || f.available!==0) `uvm_fatal("PROGRESS","protocol fault or timeout")
                f.up=15;f.flip=0;f.loss=0;
                f.take=age<17?0:$urandom_range(15);
                if(seed_mode!=0)begin
                    if(age>=2 && age<27) f.up[link]=0;
                    if(age==1)begin f.flip[(link+1)%4]=1;f.loss[(link+2)%4]=1;end
                    if(seed_mode==2 && age>2 && age<170)begin
                        for(int s=0;s<4;s++)begin
                            if(!$urandom_range(8))f.up[s]=0;
                            f.flip[s]=!$urandom_range(6);
                            f.loss[s]=!$urandom_range(4);
                        end
                    end
                end
                #1;
                if($isunknown({f.accepted,f.valid,f.transmit,f.retried,f.duplicate,f.crc}))
                    `uvm_fatal("X","unknown handshake")
                tx+=$countones(f.transmit);retry+=$countones(f.retried);
                crc+=$countones(f.crc);down+=$countones(f.transmit & ~f.up);
                dup+=$countones(f.duplicate);acks+=$countones(f.loss & f.accepted);
                for(int s=0;s<4;s++)begin
                    if(f.accepted[s])begin
                        phase_id=hop[s]/2;j=2*((s+8-phase_id)%4)+hop[s]%2;
                        expected=sum(s,j,phase_id<3?phase_id+1:4);
                        if(hop[s]>=12 || !f.up[s] || f.flip[s] ||
                           f.wire_data[s][127:112]!=={hop[s][0]?2'b11:2'b01,1'b1,4'(s),4'((s+1)%4),5'(seq[s])} ||
                           f.wire_data[s][95:0]!=={f.tag,24'h52494e,3'(phase_id),3'(j),expected[33:0]})
                            `uvm_fatal("RING_HOP",$sformatf("batch=%0d link=%0d hop=%0d",b,s,hop[s]))
                        accepted++;hop[s]++;seq[s]++;if(seq[s]%32==0) wraps++;
                    end
                    if(held[s] && (!f.valid[s] || f.sums[s]!==saved[s])) `uvm_fatal("STALL","mutated")
                    held[s]=f.valid[s] && !f.take[s];saved[s]=f.sums[s];stalls+=held[s];
                    if(f.valid[s])begin
                        if(retired[s] || f.returned!==f.tag) `uvm_fatal("TAG","duplicate or wrong tag")
                        for(int k=0;k<8;k++)begin
                            expected=sum(s,k,4);
                            if(b<12 && 8*b+k<90 && expected!=gold[8*b+k]) `uvm_fatal("GOLD","wrong digits reference")
                            if(f.sums[s][k]!==expected[33:0]) `uvm_fatal("RESULT","wrong result")
                        end
                        if(f.take[s]) retired[s]=1;
                    end
                end
                @(negedge f.clk);
            end
            for(int s=0;s<4;s++)if(hop[s]!=12) `uvm_fatal("COUNT","missing flit")
        endtask
        task run_phase(uvm_phase phase);
            int fd,id,label;
            string path;
            phase.raise_objection(this);
            if(!$value$plusargs("CASES=%s",path) || !$value$plusargs("MODE=%d",seed_mode)) `uvm_fatal("CFG","cases")
            fd=$fopen(path,"r");
            if(!fd || $fscanf(fd,"%h %d",w,bias)!=2) `uvm_fatal("CFG","weights")
            for(int n=0;n<90;n++) if($fscanf(fd,"%d %h %d %d",id,x[n],gold[n],label)!=4)
                `uvm_fatal("CFG","vectors")
            $fclose(fd);
            f.up=15;repeat(6) @(negedge f.clk);f.rst_n=1;
            for(int s=0;s<4;s++)a[s].v.rst_n=1;
            @(negedge f.clk);
            fork run_chip(0);run_chip(1);run_chip(2);run_chip(3);join
            for(int b=0;b<64;b++)collect(b);
            repeat(20)begin
                if(f.bad!==0 || f.valid!==0 || f.transmit!==0 || !f.available)
                    `uvm_fatal("DRAIN","leftover traffic")
                @(negedge f.clk);
            end
            if(accepted!=3072 || wraps!=96 || !stalls || tx!=3072+retry ||
                (!seed_mode && retry) || (seed_mode && (!crc || !dup || !down || !acks)))
                `uvm_fatal("COUNT","insufficient coverage")
            `uvm_info("NEW_UVM_PASS",$sformatf("vectors=64 digits=90 shards=360 delivered=2048 flits=%0d wraps=%0d tx=%0d retry=%0d crc=%0d down=%0d lost_ack=%0d duplicate=%0d stalls=%0d cycles=%0d",accepted,wraps,tx,retry,crc,down,acks,dup,stalls,cycles),UVM_NONE)
            phase.drop_objection(this);
        endtask
    endclass
endpackage
module ring_top;
    import uvm_pkg::*;import ring_pkg::*;
    bit clk;always #5 clk=~clk;
    ring_if f(clk);
    mlu_chip_top_if bus[4](clk);
    for(genvar s=0;s<4;s++)begin: rank_top
        mlu_chip_top_dut_wrap dut(bus[s]);
        initial uvm_config_db#(virtual mlu_chip_top_if)::set(null,"*",$sformatf("chip%0d",s),bus[s]);
    end
    mlu_pcs_ring ring(.clk(clk),.rst_n(f.rst_n),.valid_i(f.start),.ready_o(f.available),
        .tag_i(f.tag),.shards_i(f.shards),.up_i(f.up),.corrupt_i(f.flip),.drop_ack_i(f.loss),.ready_i(f.take),
        .valid_o(f.valid),.tag_o(f.returned),.result_o(f.sums),.tx_o(f.transmit),.accept_o(f.accepted),
        .retry_o(f.retried),.duplicate_o(f.duplicate),.crc_o(f.crc),.fault_o(f.bad));
    assign f.wire_data=ring.delivered;
    initial begin
        uvm_config_db#(virtual ring_if)::set(null,"*","ring",f);
        run_test();
    end
endmodule
