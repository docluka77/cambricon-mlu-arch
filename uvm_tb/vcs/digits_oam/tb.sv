`timescale 1ns/1ps
`include "uvm_macros.svh"
interface score_if(input logic clk);
    logic [31:0] stamp;
    logic available,tx,ready,fault,drop_response,cancel;
    logic [127:0] packet;
    logic [3:0] rx,take,inject,ack,nack;
    logic [3:0][127:0] result;
    logic [31:0] crc,replays;
endinterface
package score_pkg;
    import uvm_pkg::*;
    import mlu_pkg::*;
    import cam_model_pkg::*;
    class score_test extends digits_test;
        `uvm_component_utils(score_test)
        virtual score_if io;
        bit stress,recover;
        int misses,cancels,post_error;
        int cycle,launched,reads,accepted,retired,blocked,held,peak,age_max,ack_count,nack_count;
        int born[90],requested[90],sent[90],label[90];
        bit [31:0] stamp[90],score[90];
        function new(string name,uvm_component parent);super.new(name,parent);endfunction
        function bit [127:0] want(int n);
            bit [63:0] body;
            body={32'h53434f52,score[n]};
            if(recover && (n==7 || n==32 || n==63)) body={32'h4d495353,32'd0};
            if(recover && (n==8 || n==35 || n==64)) body={32'h43414e43,32'd0};
            return {2'b00,1'b0,4'd0,4'd1,21'd0,stamp[n],body};
        endfunction
        task monitor_bus();
            bit waiting,stalled;
            logic [127:0] prev_tx,prev_rx,got,expected;
            forever begin
                @(posedge v.clk);
                if(!v.rst_n) continue;
                cycle++;
                if(cycle>30000 || io.fault!==0 || $isunknown({io.tx,io.rx,io.ready,io.ack,io.nack,io.available}))
                    `uvm_fatal("SCORE_TIMEOUT",$sformatf("cycle=%0d launched=%0d reads=%0d sent=%0d done=%0d",cycle,launched,reads,accepted,retired))
                if(v.ext_sram_valid && v.ext_sram_grant && v.ext_sram_we && v.ext_sram_addr==20) begin
                    if(launched==0 || cycle!=born[launched-1])
                        `uvm_fatal("SCORE_START","first feature not accepted on scheduled edge")
                end
                if(v.ext_sram_valid && v.ext_sram_grant && !v.ext_sram_we) begin
                    if(reads>=launched || !io.available || io.stamp!==stamp[reads] || v.ext_sram_addr!==40)
                        `uvm_fatal("SCORE_READ","unexpected read")
                    requested[reads++]=cycle;
                end
                if(waiting && (!io.tx || io.packet!==prev_tx)) `uvm_fatal("SCORE_HOLD","injection changed")
                if(io.tx) begin
                    if(accepted>=reads || io.packet!==want(accepted) || (!waiting && cycle!=requested[accepted]+2))
                        `uvm_fatal("SCORE_TX",$sformatf("n=%0d got=%h want=%h",accepted,io.packet,want(accepted)))
                    if(io.ready) begin sent[accepted++]=cycle; end
                    else blocked++;
                end else if(accepted<reads && cycle>=requested[accepted]+2) `uvm_fatal("SCORE_LATENCY","late launch")
                waiting=io.tx && !io.ready;prev_tx=io.packet;
                if(|io.rx[3:2] || io.rx[0] || |(io.ack & 4'he) || |(io.nack & 4'he))
                    `uvm_fatal("SCORE_ROUTE","wrong egress or PCS")
                ack_count+=io.ack[0];nack_count+=io.nack[0];
                got=io.result[1];
                if(stalled && (!io.rx[1] || got!==prev_rx)) `uvm_fatal("SCORE_STABLE","stalled response changed")
                if(io.rx[1]) begin
                    int age;
                    if(retired>=accepted) `uvm_fatal("SCORE_EXTRA","unsolicited or duplicate")
                    expected=want(retired);
                    if($test$plusargs("BAD_SCORE") && retired==54) expected[31]^=1;
                    if({got[127:117],got[95:0]}!=={expected[127:117],expected[95:0]} ||
                       got[116:112]!==5'(retired) || (got[63:32]==32'h53434f52 && (($signed(got[31:0])>=0)!=label[retired])))
                        `uvm_fatal("SCORE_REMOTE",$sformatf("n=%0d got=%h want=%h",retired,got,expected))
                    age=cycle-sent[retired];
                    if($test$plusargs("BAD_AGE") && retired==37) age++;
                    if(!stress && (age!=4 || cycle-born[retired]!=33))
                        `uvm_fatal("SCORE_DIRECT",$sformatf("n=%0d wire=%0d total=%0d",retired,age,cycle-born[retired]))
                    if(age<4 || age>6000 || cycle-born[retired]>6500) `uvm_fatal("SCORE_AGE","deadline miss")
                    if(io.take[1]) begin
                        if(cycle-born[retired]>age_max) age_max=cycle-born[retired];
                        case(got[63:32])
                            32'h4d495353: misses++;
                            32'h43414e43: cancels++;
                            32'h53434f52: if(retired>64) post_error++;
                            default: `uvm_fatal("SCORE_STATUS","unknown status")
                        endcase
                        retired++;
                    end else held++;
                end
                stalled=io.rx[1] && !io.take[1];prev_rx=got;
                if(accepted-retired>peak) peak=accepted-retired;
            end
        endtask
        task drive_sink();
            forever begin
                @(negedge v.clk);
                io.take=4'hf;io.inject=0;
                if(stress) begin
                    io.take[1]=(cycle%2100>=1350 && $urandom_range(3)!=0);
                    io.inject[0]=(cycle%23<7);
                end
            end
        endtask
        task run_phase(uvm_phase phase);
            integer fd,id,y,bias,ref_score;
            string path;
            logic [63:0] weights,wbias,x,unused;
            phase.raise_objection(this);
            if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"","bus",v) ||
               !uvm_config_db#(virtual score_if)::get(this,"","scores",io) ||
               !$value$plusargs("CASES=%s",path)) `uvm_fatal("SCORE_CFG","missing interface or file")
            stress=$test$plusargs("STRESS");recover=$test$plusargs("RECOVER");
            io.drop_response=0;io.cancel=0;
            fd=$fopen(path,"r");
            if(!fd || $fscanf(fd,"%h %d",weights,bias)!=2) `uvm_fatal("SCORE_CASES","no weights")
            io.take='1;io.inject=0;io.stamp=0;tag=0;
            v.rst_n=0;repeat(5) @(negedge v.clk);
            v.rst_n=1;
            fork monitor_bus(); drive_sink(); join_none
            @(negedge v.clk);
            wbias=0;wbias[7:0]=bias/64;wbias[15:8]=bias%64;
            for(int bank=0;bank<4;bank++) begin
                host(1,8+bank,bank==0?weights:bank==1?wbias:64'd0,unused);
                dma(MEM_SPACE_SRAM,MEM_SPACE_WRAM,(8+bank)*8,bank*1024,1);
            end
            v.wram_ping_pong_sel=1;
            while($fscanf(fd,"%d %h %d %d",id,x,ref_score,y)==4) begin
                int n,acc;
                n=launched;
                if(n>=90) `uvm_fatal("SCORE_COUNT","extra case")
                acc=bias;
                for(int k=0;k<8;k++) acc+=$signed(x[8*k+:8])*$signed(weights[8*k+:8]);
                if(acc!=ref_score) `uvm_fatal("SCORE_GOLD","independent integer dot disagrees with fixture")
                score[n]=acc;label[n]=y;stamp[n]={16'(n),16'(id)};born[n]=cycle+1;
                launched++;
                for(int bank=0;bank<4;bank++) host(1,20+bank,bank==0?x:bank==1?64'h0140:64'd0,unused);
                dma(MEM_SPACE_SRAM,MEM_SPACE_NRAM,20*8,0,4);
                host(1,40,64'hbadbadbadbadbadb,unused);
                matmul();
                dma(MEM_SPACE_NRAM,MEM_SPACE_SRAM,64,40*8,1);
                while(!io.available) @(negedge v.clk);
                io.stamp=stamp[n];
                host(0,40,0,unused);
                // The host port still completed the real model read. Drop
                // valid or cancel only at the response input to the bridge.
                io.drop_response=recover && n inside {7,32,63,64};
                io.cancel=recover && n inside {8,35,64};
                @(negedge v.clk);io.drop_response=0;io.cancel=0;
            end
            $fclose(fd);
            while(retired<launched) @(negedge v.clk);
            repeat(80) @(negedge v.clk);
            if(misses!=(recover?3:0) || cancels!=(recover?3:0) || post_error!=25 || launched!=90 || reads!=90 || accepted!=90 || retired!=90 || v.total_retired_insts!==274 ||
               ack_count!=90 || io.crc!==nack_count || io.replays!==nack_count ||
               (stress && (!held || !blocked || !nack_count || peak<2)) || (!stress && nack_count))
                `uvm_fatal("SCORE_COUNTS",$sformatf("instr=%0d tx=%0d rx=%0d ack=%0d nack=%0d crc=%0d replay=%0d held=%0d blocked=%0d",v.total_retired_insts,accepted,retired,ack_count,nack_count,io.crc,io.replays,held,blocked))
            `uvm_info("NEW_UVM_PASS",$sformatf("samples=%0d host_reads=%0d injected=%0d retired=%0d crc=%0d replays=%0d peak=%0d held=%0d blocked=%0d max_age=%0d cycles=%0d misses=%0d canceled=%0d after=%0d",launched,reads,accepted,retired,io.crc,io.replays,peak,held,blocked,age_max,cycle,misses,cancels,post_error),UVM_NONE)
            phase.drop_objection(this);
        endtask
    endclass
endpackage
module score_top;
    import uvm_pkg::*;
    import score_pkg::*;
    bit clk;
    always #5 clk=~clk;
    mlu_chip_top_if bus(clk);
    mlu_chip_top_dut_wrap dut(bus);
    score_if io(clk);
    wire [3:0] ready;
    assign io.ready=ready[0];
    mlu_sram_score_tx bridge(.clk(clk),.rst_n(bus.rst_n),.reserve_ready_o(io.available),
        .read_grant_i(bus.ext_sram_valid && bus.ext_sram_grant && !bus.ext_sram_we),.sample_i(io.stamp),
        .dst_i(2'd1),.rvalid_i(bus.ext_sram_rvalid && !io.drop_response),.cancel_i(io.cancel),.rdata_i(bus.ext_sram_rdata),
        .tx_valid_o(io.tx),.tx_ready_i(io.ready),.tx_flit_o(io.packet),.fault_o(io.fault));
    mlu_4chip_oam_node node(.clk_i(clk),.rst_ni(bus.rst_n),
        .allreduce_start_i(1'b0),.allreduce_mode_i(1'b0),.local_grad_i('0),
        .chip_tx_valid_i({3'b0,io.tx}),.chip_tx_ready_o(ready),.chip_tx_flit_i({384'b0,io.packet}),
        .chip_rx_valid_o(io.rx),.chip_rx_ready_i(io.take),.chip_rx_flit_o(io.result),
        .link_err_inject_i(io.inject),.link_ack_valid_o(io.ack),.link_nack_valid_o(io.nack),
        .total_crc_errs_o(io.crc),.total_retransmits_o(io.replays));
    initial begin
        uvm_config_db#(virtual mlu_chip_top_if)::set(null,"*","bus",bus);
        uvm_config_db#(virtual score_if)::set(null,"*","scores",io);
        run_test();
    end
endmodule
