`timescale 1ns/1ps
`include "uvm_macros.svh"
interface mlink_if(input logic clk);
 bit rst_n,rx,trigger;bit [4:0] replay_seq;bit [127:0] frame;
 logic tx,ack,nack;logic [4:0] aseq,nseq;logic [127:0] wire_out;logic [31:0] crc_errors,routed,replays;
endinterface
package mlink_pkg;
 import uvm_pkg::*;
 class chip_link_test extends uvm_test;
  `uvm_component_utils(chip_link_test)
  virtual mlink_if v; logic [127:0] expected[$];int submitted,transmitted,corrupt,busy,ticks;
  function new(string name,uvm_component parent);super.new(name,parent);endfunction
  function automatic bit [15:0] checkword(bit [127:0] f);
   bit [111:0] protected_bits={f[127:112],f[95:0]};bit [15:0] c=16'hffff;
   for(int b=13;b>=0;b--) begin c^=16'(protected_bits[b*8+:8])<<8;
    repeat(8) c=c[15]?(c<<1)^16'h1021:c<<1;end
   return c;
  endfunction
  function automatic bit [127:0] frame(int id,bit [63:0] data);
   bit [127:0] f;f=0;f[124:121]=2;f[120:117]=12;f[116:112]=id;f[95:64]=32'h43210000+id;f[63:0]=data;f[111:96]=checkword(f);return f;
  endfunction
  task tick();
   logic [127:0] exp;
   #1;
   if(v.tx) begin
    if(!expected.size()) `uvm_fatal("UNEXPECTED_TX",$sformatf("flit=%h",v.wire_out))
    exp=expected.pop_front();if(v.wire_out!==exp) `uvm_fatal("WIRE_DATA",$sformatf("beat=%0d expected=%h observed=%h",transmitted,exp,v.wire_out))
    transmitted++;
   end
   if(++ticks>5000) `uvm_fatal("TIMEOUT","protocol stalled")
   @(negedge v.clk);
  endtask
  task submit(bit [127:0] f,int flip=-1);
   bit accepted;v.rx=1;v.frame=f;
   if(flip>=0) v.frame[flip]=~v.frame[flip];
   do begin
    #1;accepted=(v.ack===1);
    if(accepted) begin
     if(flip>=0 || v.nack!==0 || v.aseq!==submitted[4:0]) `uvm_fatal("ACK","wrong ACK")
     expected.push_back(f);submitted++;
    end else begin
     if(v.nack!==1 || v.nseq!==submitted[4:0] || v.ack!==0) `uvm_fatal("NACK","wrong NACK")
     if(flip<0) busy++;else corrupt++;
    end
    tick();
   end while(!accepted && flip<0);
   v.rx=0;
  endtask
  task run_phase(uvm_phase phase);
   string mode;bit [127:0] f;bit [63:0] wdata;
   phase.raise_objection(this);
   if(!uvm_config_db#(virtual mlink_if)::get(this,"","vif",v) || !$value$plusargs("MODE=%s",mode)) `uvm_fatal("CFG","vif/mode")
   repeat(4) @(negedge v.clk);v.rst_n=1;tick();
   if(mode=="crc") begin
    for(int b=0;b<128;b++) begin
     wdata=64'd1<<(b%64);if(b>=64) wdata=~wdata;f=frame(submitted,wdata);submit(f,b);submit(f);
    end
   end else begin
    for(int i=0;i<6;i++) submit(frame(i,i));repeat(4) tick();
    for(int i=0;i<6;i++) expected.push_back(frame(i,i));
    v.trigger=1;v.replay_seq=0;tick();v.trigger=0;
    for(int i=6;i<46;i++) submit(frame(i,i));
   end
   repeat(16) tick();
   if(expected.size() || v.routed!==submitted || v.crc_errors!==corrupt ||
      (mode=="stall" && (busy==0 || v.replays==0)))
    `uvm_fatal("LINK_BALANCE",$sformatf("sent=%0d tx=%0d missing=%0d routed=%0d crc=%0d busy_nack=%0d",submitted,transmitted,expected.size(),v.routed,v.crc_errors,busy))
   `uvm_info("NEW_UVM_PASS",$sformatf("mode=%s accepted=%0d wire_beats=%0d crc_reject=%0d busy_retry=%0d routed=%0d",mode,submitted,transmitted,corrupt,busy,v.routed),UVM_NONE)
   phase.drop_objection(this);
  endtask
 endclass
endpackage
module tb_mlu_link_pins;
 import uvm_pkg::*;import mlink_pkg::*;bit clk;always #5 clk=~clk;mlink_if v(clk);
 mlu_chip_top dut(.clk_i(clk),.rst_ni(v.rst_n),.ipu_inst_valid_i('0),.ipu_inst_i('0),.mpu_cmd_valid_i(1'b0),.mpu_cmd_inst_i('0),
 .union_task_mask_i('0),.wram_ping_pong_sel_i(1'b0),.mfu_idx_offset_i('0),.mfu_decomp_bitmap_i('0),.vfu_cos_sin_lut_i('0),
 .noc_allreduce_en_i(1'b0),.ext_sram_valid_i(1'b0),.ext_sram_we_i(1'b0),.ext_sram_addr_i('0),.ext_sram_wdata_i('0),
 .gdram_resp_valid_i(1'b0),.gdram_resp_rdata_i('0),.err_inject_bank_i('0),.err_inject_mask_i('0),
 .c2c_tx_valid_o(v.tx),.c2c_tx_flit_o(v.wire_out),.c2c_rx_valid_i(v.rx),.c2c_rx_flit_i(v.frame),.c2c_err_inject_crc_i(1'b0),
 .c2c_ack_valid_o(v.ack),.c2c_ack_seq_o(v.aseq),.c2c_nack_valid_o(v.nack),.c2c_nack_seq_o(v.nseq),
 .c2c_replay_trigger_i(v.trigger),.c2c_replay_seq_i(v.replay_seq),.c2c_crc_err_cnt_o(v.crc_errors),.routed_flit_cnt_o(v.routed),.c2c_retransmit_cnt_o(v.replays));
 initial begin uvm_config_db#(virtual mlink_if)::set(null,"*","vif",v);run_test();end
endmodule
