`timescale 1ns/1ps
`include "uvm_macros.svh"
package replay_tests;
  import uvm_pkg::*;
  class replay_window_test extends pcs_tests::pcs_wire_test;
    `uvm_component_utils(replay_window_test)
    function new(string name,uvm_component parent);super.new(name,parent);endfunction
    // Exercise an empty request, same-cycle loopback, and the alias between
    // a newly accepted flit and the oldest resident flit on a full ring.
    task edge_cases();
      bit [127:0] frames[9];
      v.trigger=1; v.replay_seq=31;
      @(negedge v.clk); v.trigger=0; #1;
      if ({v.txr,v.wv,v.retrans} !== {2'b10,32'd0})
        `uvm_fatal("EMPTY","empty ring generated a replay")
      for (int i=0;i<=8;i++) begin
        @(negedge v.clk);
        v.trigger=(i==0 || i==8); v.replay_seq=0;
        v.txv=1; v.tx={$urandom,$urandom,$urandom,$urandom}; #1;
        frames[i]=v.tx;
        frames[i][116:112]=5'(i);
        frames[i][111:96]=crc({frames[i][127:112],frames[i][95:0]});
        if ({v.txr,v.wv,v.wire_flit} !== {2'b11,frames[i]})
          `uvm_fatal("OVERLAP","TX was lost during feedback")
        if(i==0) begin
          @(negedge v.clk); v.trigger=0; v.txv=0; #1;
          if ({v.txr,v.wv,v.wire_flit} !== {2'b01,frames[0]})
            `uvm_fatal("BYPASS","immediate NACK was lost")
        end
      end
      for (int i=0;i<=8;i++) begin
        @(negedge v.clk); v.txv=0; v.trigger=(i==2 || i==8);
        v.replay_seq=(i==2)?0:31; #1;
        if ({v.txr,v.wv,v.wire_flit} !== {2'b01,frames[i]})
          `uvm_fatal("EVICT",$sformatf("wrong replay frame %0d",i))
      end
      @(negedge v.clk); v.trigger=1; v.replay_seq=0;
      @(negedge v.clk); v.trigger=0; #1;
      if ({v.txr,v.wv,v.retrans} !== {2'b10,32'd10})
        `uvm_fatal("STALE","stale/future sequence restarted replay")
      v.rst_n=0; repeat(2) @(negedge v.clk); v.rst_n=1;
    endtask
    task run_phase(uvm_phase phase);
      bit [127:0] bank[32],word;
      int first,n,expected,sent,requests,cycles;
      bit restart_mid,restart_last;
      phase.raise_objection(this);
      if(!uvm_config_db#(virtual pcs_if)::get(this,"","vif",v)) `uvm_fatal("CONFIG","no PCS bus")
      v.rst_n=0;v.txv=0;v.inv=0;v.in_flit=0;v.trigger=0;v.replay_seq=0;
      repeat(3) @(negedge v.clk);v.rst_n=1;
      edge_cases();
      for(int round=0;round<10;round++) begin
        // Rotate the eight-entry physical buffer across the five-bit sequence wrap.
        n=(round==0)?34:9;
        for(int j=0;j<n;j++) begin
          @(negedge v.clk);word={$urandom,$urandom,$urandom,$urandom};v.txv=1;v.tx=word;#1;
          word[116:112]=5'(sent);word[111:96]=crc({word[127:112],word[95:0]});
          if({v.txr,v.wv}!==2'b11 || v.wire_flit!==word) `uvm_fatal("TX","encoded frame or grant mismatch")
          bank[sent%32]=word;sent++;
        end
        first=(sent-8)%32;
        @(negedge v.clk);v.txv=0;v.trigger=1;v.replay_seq=first;requests++;
        expected=first;restart_mid=0;restart_last=0;
        while(1) begin
          @(negedge v.clk); v.trigger=0;#1;
          if(v.txr) break;
          if(v.wv!==1 || v.wire_flit!==bank[expected]) `uvm_fatal("WINDOW",$sformatf("round=%0d expected_seq=%0d got=%h",round,expected,v.wire_flit))
          cycles++;
          if(!restart_mid && expected==(first+2)%32) begin
            v.trigger=1;v.replay_seq=first;expected=first;restart_mid=1;requests++;
          end else if(!restart_last && expected==(sent-1)%32) begin
            v.trigger=1;v.replay_seq=(sent-2)%32;expected=(sent-2)%32;restart_last=1;requests++;
          end else expected=(expected+1)%32;
          if(cycles>(round+1)*13) `uvm_fatal("TIMEOUT","replay failed to finish")
        end
        if(!restart_mid || !restart_last || v.wv!==0 || v.retrans!==cycles || expected!=sent%32)
          `uvm_fatal("COUNT",$sformatf("round=%0d cycles=%0d next=%0d",round,cycles,expected))
      end
      if(cycles!=130 || requests!=30) `uvm_fatal("COUNT","incomplete window campaign")
      `uvm_info("NEW_UVM_PASS",$sformatf("tx=%0d requests=%0d replayed=%0d",sent,requests,cycles),UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage
module tb_pcs_window;
  import replay_tests::*; tb_pcs_wire base_top();
  initial void'(replay_window_test::get_type());
endmodule
