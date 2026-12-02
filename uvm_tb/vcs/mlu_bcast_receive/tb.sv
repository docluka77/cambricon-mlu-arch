`timescale 1ns/1ps
`include "uvm_macros.svh"
package overlap_tests;
  import uvm_pkg::*;
  import mlu_pkg::*;
  class receive_test extends uvm_test;
    `uvm_component_utils(receive_test)
    virtual mlu_chip_top_if v;
    function new(string name,uvm_component parent);
      super.new(name,parent);
    endfunction
    task host_word(int addr,bit write_en,logic [63:0] value);
      v.ext_sram_valid=1;
      v.ext_sram_we=write_en;
      v.ext_sram_addr=11'(addr);
      v.ext_sram_wdata=value;
      #1;
      if(v.ext_sram_grant!==1) `uvm_fatal("HOST","idle SRAM request declined")
      @(posedge v.clk); #1;
      if(!write_en && (v.ext_sram_rvalid!==1 || v.ext_sram_rdata!==value))
        `uvm_fatal("RX_COMMIT",$sformatf("word=%0d expected=%016h actual=%016h",addr,value,v.ext_sram_rdata))
      @(negedge v.clk);
      v.ext_sram_valid=0;
    endtask
    task command(bit broadcast);
      mlu_inst_t cmd='0;
      cmd.opcode=broadcast ? OP_MPU_BCAST_SRAM : OP_MPU_ALLREDUCE;
      cmd.tag_id=broadcast ? 8'hba : 8'h51;
      cmd.src0_addr=broadcast ? 0 : 32*8;
      cmd.dst_addr=256*8;
      cmd.src1_or_strd=12;
      cmd.len_or_dims=broadcast ? 24 : 1;
      cmd.engine=ENG_MPU_COL;
      v.mpu_cmd_inst=cmd;
      v.mpu_cmd_valid=1;
      if(v.mpu_cmd_ready!==1) `uvm_fatal("COMMAND","MPU not ready")
      @(negedge v.clk);
      v.mpu_cmd_valid=0;
    endtask
    task run_phase(uvm_phase phase);
      int overlap=0, done_reduce=0, done_bcast=0;
      phase.raise_objection(this);
      if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"","vif",v))
        `uvm_fatal("CFG","missing chip interface")
      repeat(4) @(negedge v.clk);
      v.rst_n=1;
      @(negedge v.clk);
      host_word(32,1,3);
      host_word(256,1,16);
      host_word(257,1,77);
      command(0);
      for(int t=0;t<12 && !v.mpu_cmd_ready;t++) begin
        if(v.mpu_done_valid && v.mpu_done_tag===8'h51) done_reduce++;
        @(negedge v.clk);
      end
      command(1);
      repeat(48) begin
        if(v.c2c_rx_valid && done_bcast==0) overlap++;
        if(v.mpu_done_valid && v.mpu_done_tag===8'hba) done_bcast++;
        @(negedge v.clk);
      end
      if(overlap!=1 || done_reduce!=1 || done_bcast!=1 || v.c2c_crc_err_cnt!==0)
        `uvm_fatal("WINDOW",$sformatf("physical_returns_during_broadcast=%0d completions=%0d/%0d crc=%0d",overlap,done_reduce,done_bcast,v.c2c_crc_err_cnt))
      host_word(256,0,19);
      host_word(257,0,77);
      host_word(32,0,3);
      `uvm_info("NEW_UVM_PASS","one link return during broadcast, two tagged commands completed, destination=19 and source+neighbor intact",UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage
module tb_bcast_receive;
  import uvm_pkg::*;
  import overlap_tests::*;
  bit clk;
  always #5 clk=~clk;
  mlu_chip_top_if v(clk);
  mlu_chip_top_dut_wrap dut(v);
  initial begin
    uvm_config_db#(virtual mlu_chip_top_if)::set(null,"uvm_test_top","vif",v);
    run_test();
  end
endmodule
