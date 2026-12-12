`timescale 1ns/1ps
`include "uvm_macros.svh"
package node_tests;
  import uvm_pkg::*;
  class node_arch_test extends uvm_test;
    `uvm_component_utils(node_arch_test)
    virtual mlu_4chip_allreduce_if v;
    typedef bit [3:0][63:0] operands_t;
    int operations, packets;
    function new(string name,uvm_component parent); super.new(name,parent); endfunction
    task reset_node();
      @(negedge v.clk); v.rst_n=0; v.allreduce_start=0; v.allreduce_mode=0; v.local_grad=0;
      v.chip_tx_valid=0; v.chip_tx_flit=0; v.chip_rx_ready='1; v.link_err_inject=0;
      repeat(3) @(negedge v.clk);
      if({v.allreduce_done,v.allreduce_busy,v.collective_completed_cnt,v.total_crc_errs,v.total_retransmits} !== '0)
        `uvm_fatal("RESET","node state after reset")
      v.rst_n=1;
    endtask
    task reduce_one(bit mode, operands_t words, int fault_link=-1);
      bit [65:0] sum;
      logic [31:0] count_before;
      int elapsed;
      sum=0;
      for(int c=0;c<4;c++) sum+=words[c];
      @(negedge v.clk); count_before=v.collective_completed_cnt;
      v.allreduce_start=1; v.allreduce_mode=mode; v.local_grad=words;
      @(negedge v.clk);
      if({v.allreduce_busy,v.allreduce_done}!==5'b10000) `uvm_fatal("AR_ACCEPT","collective did not enter busy")
      v.allreduce_start=0; v.allreduce_mode=!mode; v.local_grad=~words;
      if(fault_link>=0) begin
        v.link_err_inject=4'b1<<fault_link;
        @(negedge v.clk);
        if(v.allreduce_busy!==1 || v.allreduce_done!==0 || v.collective_completed_cnt!==count_before)
          `uvm_fatal("AR_STALL","completion during injected stall")
        v.link_err_inject=0;
      end
      while(v.allreduce_busy===1 && elapsed<40) begin @(negedge v.clk); elapsed++; end
      if(v.allreduce_done!==4'hf || v.allreduce_busy!==0 ||
         v.allreduce_hops_taken!==(mode?3'd2:3'd3) || v.collective_completed_cnt!==count_before+32'd1 ||
         elapsed<(mode?2:3)) `uvm_fatal("AR_CONTROL",$sformatf("mode=%b elapsed=%0d done=%h count=%0d",mode,elapsed,v.allreduce_done,v.collective_completed_cnt))
      for(int c=0;c<4;c++) if(v.final_allreduce_sum[c]!==sum[63:0])
        `uvm_fatal("AR_DATA",$sformatf("mode=%d chip=%0d in=%h exp=%h got=%h",mode,c,words,sum[63:0],v.final_allreduce_sum[c]))
      operations++;
    endtask
    task walk_reduction(bit mode);
      operands_t w;
      for(int src=0;src<4;src++) for(int b=0;b<64;b++) begin
        w=0; w[src]=64'd1<<b; reduce_one(mode,w);
        w='1; w[src]=~(64'd1<<b); reduce_one(mode,w);
        w=0; w[src]=(64'd1<<b)-1; w[(src+1)%4]=1; reduce_one(mode,w);
      end
    endtask
    function automatic bit [127:0] flit(int src,int dst,int way,bit vc,bit [31:0] addr,bit [63:0] payload);
      return {2'b00,vc,4'(src),2'(way),2'(dst),5'b0,16'b0,addr,payload};
    endfunction
    task route_one(int src,int dst,int way,int bitpos,bit vc);
      bit [95:0] body;
      logic [127:0] sent,held;
      int wait_cycles;
      body=96'b1<<bitpos;
      if(vc) body=~body;
      sent=flit(src,dst,way,vc,body[95:64],body[63:0]);
      @(negedge v.clk); v.chip_rx_ready=~(4'b1<<dst);
      v.chip_tx_valid=4'b1<<src; v.chip_tx_flit[src]=sent; #1;
      if(v.chip_tx_ready[src]!==1'b1) `uvm_fatal("TX_GRANT","idle ingress blocked")
      @(negedge v.clk); v.chip_tx_valid=0;
      while(v.chip_rx_valid===0 && wait_cycles<24) begin @(negedge v.clk); wait_cycles++; end
      if(v.chip_rx_valid!==(4'b1<<dst)) `uvm_fatal("ROUTE",$sformatf("src=%0d dst=%0d aperture=%0d valids=%h",src,dst,way,v.chip_rx_valid))
      held=v.chip_rx_flit[dst];
      if(held[95:0]!==body || held[127:121]!==sent[127:121] || held[120:117]!==4'(dst))
        `uvm_fatal("ROUTE_DATA",$sformatf("src=%0d dst=%0d sent=%h got=%h",src,dst,sent,held))
      repeat(2) begin @(negedge v.clk);
        if(v.chip_rx_valid!==(4'b1<<dst) || v.chip_rx_flit[dst]!==held) `uvm_fatal("ROUTE_HOLD","stalled output changed")
      end
      v.chip_rx_ready='1;
      repeat(4) begin @(negedge v.clk); if(v.chip_rx_valid!==0) `uvm_fatal("DUPLICATE","extra unicast delivery") end
      packets++;
    endtask
    // Four individually accepted flits of one VC, first egress held until all four are offered.
    // Sample every active edge at both boundaries and count transfers only on valid && ready.
    task burst(int way,int dst,bit stall);
      int sent,received;
      bit [63:0] payload;
      for(int cycle=0;cycle<64;cycle++) begin
        @(negedge v.clk); v.chip_rx_ready='1; v.chip_rx_ready[dst]=!stall || cycle>=12;
        v.chip_tx_valid=sent<4 ? 4'b1 : 4'b0;
        v.chip_tx_flit[0]=flit(0,dst,way,0,32'h101,64'h1234_5600+sent);
        @(posedge v.clk);
        if(v.chip_tx_valid[0] && v.chip_tx_ready[0]) sent++;
        if((v.chip_rx_valid & ~(4'b1<<dst))!==0) `uvm_fatal("BURST_ROUTE","unexpected egress")
        if(v.chip_rx_valid[dst] && v.chip_rx_ready[dst]) begin
          payload=v.chip_rx_flit[dst][63:0];
          if(payload!==64'h1234_5600+received) `uvm_fatal("BURST_ORDER",$sformatf("accepted=%0d delivery=%0d got=%h",sent,received,payload))
          received++;
        end
      end
      if(sent!=4 || received!=sent) `uvm_fatal("BURST_LOSS",$sformatf("src=0 dst=%0d aperture=%0d stall=%b accepted=%0d received=%0d",dst,way,stall,sent,received))
      packets+=received;
    endtask
    // Keep a source's offer stable until the pin handshake. Each source
    // owns a tag space; the order between different sources is unconstrained.
    task pressure(int dst);
      int sent[4], done[4], born[4][512];
      int blocked, held, max_age, drained, pending[4], max_wait;
      bit wait_rx;
      logic [127:0] saved, got, want;
      for (int cycle=0;cycle<50000;cycle++) begin
        @(negedge v.clk);
        v.chip_rx_ready='1;
        v.chip_rx_ready[dst]=(cycle%211>=83) && ($urandom_range(4)!=0);
        for (int s=0;s<4;s++) begin
          v.chip_tx_valid[s]=(sent[s]<512);
          v.chip_tx_flit[s]=flit(s,dst,0,0,32'h5a000000+sent[s],
             {8'hc7,8'(s),16'(sent[s]),32'(sent[s]*7349+s)});
        end
        @(posedge v.clk);
        if ($isunknown({v.chip_tx_ready,v.chip_rx_valid})) `uvm_fatal("ENDPOINT_X","unknown handshake")
        for (int s=0;s<4;s++) begin
          if(v.chip_tx_valid[s] && v.chip_tx_ready[s]) begin
            born[s][sent[s]]=cycle; sent[s]++;
            if(pending[s]>max_wait) max_wait=pending[s];
            pending[s]=0;
          end else if(v.chip_tx_valid[s]) begin
            blocked++; pending[s]++;
            if(pending[s]>512) `uvm_fatal("ENDPOINT_STARVED","source admission stalled")
          end
          if(done[s]<sent[s] && cycle-born[s][done[s]]>512)
            `uvm_fatal("ENDPOINT_LATE","accepted request timed out")
        end
        if ((v.chip_rx_valid & ~(4'b1<<dst))!==0) `uvm_fatal("ENDPOINT_ROUTE","unexpected destination")
        got=v.chip_rx_flit[dst];
        if(wait_rx && (!v.chip_rx_valid[dst] || got!==saved))
          `uvm_fatal("ENDPOINT_STABLE","stalled response changed")
        wait_rx=v.chip_rx_valid[dst] && !v.chip_rx_ready[dst];
        saved=got;
        if (wait_rx) held++;
        if(v.chip_rx_valid[dst] && v.chip_rx_ready[dst]) begin
          int s,age;
          if ($isunknown(got[55:48])) `uvm_fatal("ENDPOINT_X","unknown source")
          s=got[55:48];
          if (s>=4 || sent[s]<=done[s]) `uvm_fatal("ENDPOINT_ID","unexpected transaction")
          want=flit(s,dst,0,0,32'h5a000000+done[s],
                  {8'hc7,8'(s),16'(done[s]),32'(done[s]*7349+s)});
          if($test$plusargs("FLIP_LEDGER") && packets==2) want[68]^=1;
          if({got[127:117],got[95:0]}!=={want[127:117],want[95:0]})
            `uvm_fatal("ENDPOINT_DATA",$sformatf("s=%0d idx=%0d got=%h want=%h",s,done[s],got,want))
          age=cycle-born[s][done[s]];
          if(age>max_age) max_age=age;
          done[s]++;packets++;
        end
        if(packets==2048) drained++;
        if(drained>64) break;
      end
      for(int s=0;s<4;s++)
        if(sent[s]!=512 || done[s]!=512) `uvm_fatal("ENDPOINT_LOSS",$sformatf("source=%0d sent=%0d done=%0d",s,sent[s],done[s]))
      if(!held || !blocked || drained<=64) `uvm_fatal("ENDPOINT_COVER","missing pressure or drain")
      `uvm_info("ENDPOINT_STATS",$sformatf("dst=%0d accepted=%0d retired=%0d blocked=%0d held=%0d max_age=%0d max_wait=%0d",
                 dst,2048,packets,blocked,held,max_age,max_wait),UVM_NONE)
    endtask
    task run_phase(uvm_phase phase);
      string mode;
      operands_t w;
      int dst,way,src,vc;
      phase.raise_objection(this);
      if(!uvm_config_db#(virtual mlu_4chip_allreduce_if)::get(this,"","vif",v)) `uvm_fatal("CONFIG","vif")
      if(!$value$plusargs("MODE=%s",mode)) `uvm_fatal("CONFIG","MODE")
      reset_node();
      if(mode=="ring" || mode=="butterfly") begin
        walk_reduction(mode=="butterfly");
        if(operations!=768 || v.collective_completed_cnt!==32'd768) `uvm_fatal("COUNT","reduction count")
      end else if(mode=="fault") begin
        for(int i=0;i<128;i++) begin
          for(int c=0;c<4;c++) w[c]={$urandom,$urandom};
          reduce_one(i[0],w,(i/2)%4);
        end
        if(v.total_crc_errs===0 || v.total_retransmits===0 || $isunknown({v.total_crc_errs,v.total_retransmits})) `uvm_fatal("AR_RAS","missing link error or replay")
      end else if(mode=="reset") begin
        for(int m=0;m<2;m++) begin
          @(negedge v.clk); v.allreduce_start=1; v.allreduce_mode=m; v.local_grad='1;
          @(negedge v.clk); if(v.allreduce_busy!==1) `uvm_fatal("RESET","operation never started")
          v.allreduce_start=0; reset_node(); w=0; w[m]=64'hfeedface; reduce_one(!m,w);
          repeat(6) @(negedge v.clk);
          if(v.collective_completed_cnt!==1) `uvm_fatal("RESET","aborted operation retired")
        end
      end else if(mode=="routes") begin
        for(int s=0;s<4;s++) for(int d=0;d<4;d++) for(int b=0;b<96;b++)
          for(int pol=0;pol<2;pol++) route_one(s,d,0,b,pol);
        for(int s=0;s<4;s++) for(int b=0;b<96;b++) for(int pol=0;pol<2;pol++) begin
          route_one(s,s^2,2,b,pol); route_one(s,(s+1)%4,3,b,pol);
        end
        if(packets!=4608) `uvm_fatal("COUNT","route sweep")
      end else if(mode=="pressure") begin
        if (!$value$plusargs("DST=%d",dst) || dst<0 || dst>3) `uvm_fatal("CONFIG","DST")
        pressure(dst);
      end else if(mode=="burst") begin
        int stall;
        if(!$value$plusargs("DST=%d",dst) || !$value$plusargs("WAY=%d",way) || !$value$plusargs("STALL=%d",stall)) `uvm_fatal("CONFIG","burst parameters")
        burst(way,dst,stall);
      end else `uvm_fatal("CONFIG",mode)
      `uvm_info("NEW_UVM_PASS",$sformatf("mode=%s completed=%0d packets=%0d crc_errors=%0d retransmits=%0d",mode,operations,packets,v.total_crc_errs,v.total_retransmits),UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage
module tb_node_arch;
  import uvm_pkg::*; import node_tests::*;
  bit clk; always #5 clk=~clk;
  mlu_4chip_allreduce_if vif(clk);
  `include "dut_connect.svh"
  initial begin uvm_config_db#(virtual mlu_4chip_allreduce_if)::set(null,"*","vif",vif); run_test(); end
endmodule
