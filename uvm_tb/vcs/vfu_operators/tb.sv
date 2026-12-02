`timescale 1ns/1ps
`include "uvm_macros.svh"
interface operator_if(input logic clk);
  import uvm_pkg::*;
  logic rst_n, vi, ready, vo, done;
  logic [7:0] tag;
  logic [127:0] cmd,a,b,rot,result;
  logic [15:0] lo,hi,am,scale,smmax;
  logic [31:0] den;
  task automatic exercise();
    string path;
    int fd,fields,n,op,bad;
    int counts[8];
    logic [7:0] etag;
    logic [127:0] inst,va,vb,vl,exp_vec;
    logic [63:0] stats;
    logic [15:0] max_exp;
    logic [31:0] den_exp;
    if (!$value$plusargs("VECTORS=%s",path)) `uvm_fatal("INPUT","missing vector path")
    fd=$fopen(path,"r"); if (!fd) `uvm_fatal("INPUT",path)
    rst_n=0; vi=0; cmd=0; a=0; b=0; rot=0;
    repeat (3) @(negedge clk);
    rst_n=1;
    while (1) begin
      fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h",op,etag,inst,va,vb,vl,exp_vec,stats,max_exp,den_exp);
      if (fields!=10) break;
      if (ready!==1'b1) `uvm_fatal("READY","command not accepted at idle")
      {cmd,a,b,rot}={inst,va,vb,vl}; vi=1;
      @(posedge clk); #1;
      if ({vo,done}!==2'b00) `uvm_fatal("EARLY","concurrent early completion")
      @(negedge clk); vi=0; cmd='1; a=~va; b=~vb; rot=~vl;
      @(posedge clk); #1;
      if ({vo,done}!==2'b00) `uvm_fatal("EARLY","early completion")
      @(posedge clk); #1;
      if ($test$plusargs("FLIP") && n==1) exp_vec[77]=~exp_vec[77];
      if ({vo,done,tag,result}!=={2'b11,etag,exp_vec} ||
          (op>=6 && {scale,am,hi,lo}!==stats) || (op==2 && {smmax,den}!=={max_exp,den_exp})) begin
        if (bad<5) `uvm_error("VFU_VALUE",$sformatf("cmd=%0d op=%0d want=%h got=%h denominator want=%0d got=%0d",n,op,exp_vec,result,den_exp,den))
        bad++;
      end
      counts[op]++; n++; @(negedge clk);
    end
    $fclose(fd);
    foreach (counts[i]) $display("VFU_CHECK mode=%0d commands=%0d",i,counts[i]);
    if (n!=10248 || bad) `uvm_fatal("VFU_SUMMARY",$sformatf("commands=%0d failures=%0d",n,bad))
    `uvm_info("NEW_UVM_PASS",$sformatf("commands=%0d lane_results=%0d",n,n*8),UVM_LOW)
  endtask
endinterface

module tb_vfu_operators;
  import uvm_pkg::*;
  bit clk;
  always #5 clk = ~clk;
  operator_if bus(clk);
  mlu_vfu_sfu_pipe dut(.clk_i(clk),.rst_ni(bus.rst_n),.cmd_valid_i(bus.vi),.cmd_ready_o(bus.ready),
    .cmd_inst_i(bus.cmd),.vec_a_i(bus.a),.vec_b_i(bus.b),.cos_sin_lut_i(bus.rot),.vec_out_o(bus.result),
    .vec_out_valid_o(bus.vo),.done_valid_o(bus.done),.done_tag_o(bus.tag),.vfu_busy_o(),
    .min_val_o(bus.lo),.max_val_o(bus.hi),.absmax_o(bus.am),.dyn_scale_o(bus.scale),
    .softmax_sum_o(bus.den),.softmax_max_o(bus.smmax));

  class vfu_operators_test extends uvm_test;
    `uvm_component_utils(vfu_operators_test)
    virtual operator_if vif;
    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction
    task run_phase(uvm_phase phase);
      phase.raise_objection(this);
      if (!uvm_config_db#(virtual operator_if)::get(this, "", "bus", vif))
        `uvm_fatal("CONFIG", "operator interface missing")
      vif.exercise();
      phase.drop_objection(this);
    endtask
  endclass
  initial begin
    uvm_config_db#(virtual operator_if)::set(null, "*", "bus", bus);
    run_test();
  end
endmodule
