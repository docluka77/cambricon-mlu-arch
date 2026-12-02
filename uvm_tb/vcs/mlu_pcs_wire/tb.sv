`timescale 1ns/1ps
`include "uvm_macros.svh"
interface pcs_if(input logic clk);
  logic rst_n, txv, txr, wv, inv, rv, ack, nack, trigger;
  logic [127:0] tx, wire_flit, in_flit, rx;
  logic [4:0] ack_seq, nack_seq, replay_seq;
  logic [31:0] errors, retrans;
endinterface
package pcs_tests;
  import uvm_pkg::*;
  class pcs_wire_test extends uvm_test;
    `uvm_component_utils(pcs_wire_test)
    virtual pcs_if v;
    int checked, rejected, replayed;
    logic [4:0] seq_id;
    function new(string name, uvm_component parent); super.new(name,parent); endfunction
    // Polynomial long division of (data XOR the initial remainder) * x^16.
    function automatic bit [15:0] crc(bit [111:0] d);
      bit [127:0] remainder;
      remainder={d ^ {16'hffff,96'b0},16'b0};
      for(int i=127;i>=16;i--) if(remainder[i])
        remainder[i -: 17] ^= 17'h11021;
      return remainder[15:0];
    endfunction
    task frame(input bit [127:0] word, input int bad_bit);
      logic [127:0] gold, damaged;
      gold=word;
      gold[116:112]=seq_id;
      gold[111:96]=crc({gold[127:112],gold[95:0]});
      @(negedge v.clk); v.txv=1; v.tx=word; #1;
      if({v.txr,v.wv}!==2'b11 || v.wire_flit!==gold)
        `uvm_fatal("TX_WIRE",$sformatf("seq=%0d input=%h expected=%h observed=%h",seq_id,word,gold,v.wire_flit))
      damaged=v.wire_flit;
      if(bad_bit>=0) damaged[bad_bit]=~damaged[bad_bit];
      v.in_flit=damaged; v.inv=1; #1;
      if(bad_bit>=0) begin
        if({v.rv,v.ack,v.nack}!==3'b001 || v.nack_seq!==seq_id)
          `uvm_fatal("RX_NACK",$sformatf("bit=%0d seq=%0d",bad_bit,seq_id))
        v.trigger=1; v.replay_seq=seq_id;
        @(negedge v.clk); v.txv=0; v.trigger=0; #1;
        rejected++;
        if(v.errors!==rejected || {v.txr,v.wv}!==2'b01 || v.wire_flit!==gold)
          `uvm_fatal("REPLAY",$sformatf("bit=%0d seq=%0d errors=%0d",bad_bit,seq_id,v.errors))
        v.in_flit=v.wire_flit; #1; replayed++;
      end
      if({v.rv,v.ack,v.nack}!==3'b110 || v.rx!==gold || v.ack_seq!==seq_id)
        `uvm_fatal("RX_FRAME",$sformatf("seq=%0d expected=%h observed=%h",seq_id,gold,v.rx))
      @(negedge v.clk); v.txv=0; v.inv=0; #1;
      if(v.retrans!==replayed || v.errors!==rejected || {v.txr,v.wv,v.ack,v.nack,v.rv}!==5'b10000)
        `uvm_fatal("QUIET","idle handshake or counter mismatch")
      seq_id++; checked++;
    endtask
    task run_phase(uvm_phase phase);
      string mode;
      bit [127:0] word;
      phase.raise_objection(this);
      if(!uvm_config_db#(virtual pcs_if)::get(this,"","vif",v)) `uvm_fatal("CONFIG","vif")
      v.rst_n=0; v.txv=0; v.inv=0; v.trigger=0; v.tx=0; v.in_flit=0; v.replay_seq=0; seq_id=0;
      repeat(3) @(negedge v.clk); v.rst_n=1;
      if(!$value$plusargs("MODE=%s",mode)) `uvm_fatal("CONFIG","MODE")
      if(mode=="walk" || mode=="inverse") begin
        for(int b=0;b<128;b++) begin
          word=128'b1<<b;
          frame(mode=="walk"?word:~word,-1);
        end
      end else if(mode=="faults") begin
        for(int b=0;b<128;b++) frame({$urandom,$urandom,$urandom,$urandom},b);
      end else `uvm_fatal("CONFIG",mode)
      if(checked!=128 || (mode=="faults" && (rejected!=128 || replayed!=128))) `uvm_fatal("COUNT","incomplete sweep")
      `uvm_info("NEW_UVM_PASS",$sformatf("mode=%s checked=%0d rejected=%0d replayed=%0d",mode,checked,rejected,replayed),UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage
module tb_pcs_wire;
  import uvm_pkg::*; import pcs_tests::*;
  bit clk; always #5 clk=~clk;
  pcs_if v(clk);
  mlu_c2c_serdes_pcs dut(.clk(clk),.rst_n(v.rst_n),.tx_valid_i(v.txv),.tx_ready_o(v.txr),.tx_flit_i(v.tx),
    .link_tx_valid_o(v.wv),.link_tx_flit_o(v.wire_flit),.link_rx_valid_i(v.inv),.link_rx_flit_i(v.in_flit),.err_inject_crc_i(1'b0),
    .rx_valid_o(v.rv),.rx_flit_o(v.rx),.ack_valid_o(v.ack),.ack_seq_o(v.ack_seq),.nack_valid_o(v.nack),.nack_seq_o(v.nack_seq),
    .replay_trigger_i(v.trigger),.replay_seq_i(v.replay_seq),.crc_err_cnt_o(v.errors),.retransmit_cnt_o(v.retrans));
  initial begin uvm_config_db#(virtual pcs_if)::set(null,"*","vif",v); run_test(); end
endmodule
