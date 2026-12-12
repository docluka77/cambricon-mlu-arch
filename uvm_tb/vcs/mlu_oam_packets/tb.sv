`timescale 1ns/1ps
`include "uvm_macros.svh"

package packet_tests;
  import uvm_pkg::*;
  class packet_test extends node_tests::node_arch_test;
    `uvm_component_utils(packet_test)
    function new(string name,uvm_component parent); super.new(name,parent);endfunction
    task run_phase(uvm_phase phase);
      int sent[4],received[4],active_src[4][2],beats,total,gap,total_in,src,seq_id,dst,start_src,second_src;
      bit locked[4][2],vc;
      logic [127:0] word;
      logic [1:0] kind;
      phase.raise_objection(this);
      if(!uvm_config_db#(virtual mlu_4chip_allreduce_if)::get(this,"","vif",v) ||
         !$value$plusargs("START=%d",start_src)) `uvm_fatal("CONFIG","vif/start")
      second_src=(start_src+1)%4;dst=(start_src+2)%4;
      reset_node();
      for(int cycle=0;cycle<4000;cycle++) begin
        @(negedge v.clk); v.chip_tx_valid=0;v.chip_rx_ready=(cycle<18)?0:((cycle%13==0)?4'hf:$urandom);
        for(int s=0;s<4;s++) if((s==start_src || s==second_src) && sent[s]<192) begin
          seq_id=sent[s];beats=seq_id%4;vc=(seq_id/16)%2;
          kind=beats==0?2'b01:beats==3?2'b11:2'b10;
          // Normal traffic crosses start -> second via the +1 aperture, then
          // continues normally. The second source independently uses its +1 aperture.
          word=flit(s,dst,3,vc,32'h123,{8'(s),24'ha50103,32'(seq_id)});
          word[127:126]=kind;
          v.chip_tx_valid[s]=1; v.chip_tx_flit[s]=word;
        end
        @(posedge v.clk);
        for(int s=0;s<4;s++) if(v.chip_tx_valid[s] && v.chip_tx_ready[s]) begin sent[s]++;total_in++;end
        for(int d=0;d<4;d++) if(v.chip_rx_valid[d] && v.chip_rx_ready[d]) begin
          word=v.chip_rx_flit[d];src=word[63:56];seq_id=word[31:0];vc=word[125];kind=word[127:126];
          if($isunknown(word) || d!=dst || (src!=start_src && src!=second_src) || seq_id>=192 || word[55:32]!==24'ha50103 || word[95:64]!==32'h123)
            `uvm_fatal("FRAME",$sformatf("dst=%0d seen_on=%0d flit=%h",dst,d,word))
          // Different VCs can overtake. Order and packet framing are per source and VC.
          if(seq_id%4==0) begin
            if(kind!=2'b01 || locked[d][vc]) `uvm_fatal("HEADER_INTERLEAVE",$sformatf("new_src=%0d seq=%0d previous_src=%0d vc=%0d",src,seq_id,active_src[d][vc],vc))
            locked[d][vc]=1;active_src[d][vc]=src;
          end else begin
            if(!locked[d][vc] || active_src[d][vc]!=src || kind!==((seq_id%4==3)?2'b11:2'b10))
              `uvm_fatal("FRAMING",$sformatf("src=%0d seq=%0d vc=%0d",src,seq_id,vc))
            if(kind==2'b11) locked[d][vc]=0;
          end
          if(seen[src][seq_id] || seq_id!=next_id[src][vc]) `uvm_fatal("ORDER",$sformatf("src=%0d seq=%0d next=%0d",src,seq_id,next_id[src][vc]))
          seen[src][seq_id]=1; next_id[src][vc]=((seq_id%16)==15)?seq_id+17:seq_id+1;
          received[src]++;total++;
        end
        if(total==384) gap++;
        if(gap==24) break;
      end
      if(total_in!=384 || total!=384 || received[start_src]!=192 || received[second_src]!=192 || gap!=24)
        `uvm_fatal("DRAIN",$sformatf("in=%0d out=%0d",total_in,total))
`ifdef MLU_PACKET_CUT
      if(!cut_status::resumed) `uvm_fatal("CUT","cut did not resume")
`endif
      `uvm_info("NEW_UVM_PASS",$sformatf("start=%0d merge=%0d dst=%0d packets=96 flits=%0d",start_src,second_src,dst,total),UVM_NONE)
      phase.drop_objection(this);
    endtask
    bit seen[4][192];
    int next_id[4][2]='{'{0,16},'{0,16},'{0,16},'{0,16}};
  endclass
endpackage
module tb_node_packets;
  import packet_tests::*;
  tb_node_arch base_top();
  initial void'(packet_test::get_type());
endmodule
