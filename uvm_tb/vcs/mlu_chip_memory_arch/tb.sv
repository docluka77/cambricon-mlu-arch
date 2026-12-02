`timescale 1ns/1ps
`include "uvm_macros.svh"
package chip_mem_tests;
  import uvm_pkg::*;
  class chip_mem_test extends uvm_test;
    `uvm_component_utils(chip_mem_test)
    virtual mlu_chip_top_if v;
    bit [63:0] gold[2048];
    int reads,writes,corrected,detected,isolated;
    bit perturb;
    function new(string name,uvm_component parent); super.new(name,parent); endfunction
    // Issue on the falling edge. Qualify the transfer before the sampling edge,
    // then sample grant-qualified data and RAS flags after the registered update.
    task request(bit wr, int addr, bit [63:0] data, bit [71:0] mask, int injected_bank, int severity);
      logic [63:0] seen;
      @(negedge v.clk);
      v.ext_sram_valid=1; v.ext_sram_we=wr; v.ext_sram_addr=addr;
      v.ext_sram_wdata=data; v.err_inject_bank=injected_bank; v.err_inject_mask=mask;
      #1;
      if(v.ext_sram_grant!==1'b1) `uvm_fatal("HOST_GRANT",$sformatf("addr=%0d",addr))
      @(posedge v.clk); #1;
      if(v.ext_sram_rvalid!==!wr) `uvm_fatal("HOST_VALID",$sformatf("addr=%0d wr=%b",addr,wr))
      if({v.chip_ded_err,v.chip_sec_err}!==severity[1:0])
        `uvm_fatal("CHIP_RAS",$sformatf("addr=%0d mask=%h expected=%0d ded/sec=%b%b",addr,mask,severity,v.chip_ded_err,v.chip_sec_err))
      if(wr) begin gold[addr]=data; writes++; end
      else begin
        reads++; seen=v.ext_sram_rdata;
        if(perturb && addr==1337) seen[47]=~seen[47];
        if(severity!=2 && seen!==gold[addr])
          `uvm_fatal("HOST_DATA",$sformatf("addr=%0d exp=%h got=%h xor=%h",addr,gold[addr],seen,seen^gold[addr]))
        case(severity)
          1: corrected++;
          2: detected++;
          default: if(mask!=0) isolated++;
        endcase
      end
    endtask
    task run_phase(uvm_phase phase);
      string mode;
      int bank,addr;
      bit [71:0] mask;
      bit [63:0] data;
      phase.raise_objection(this);
      if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"","vif",v)) `uvm_fatal("CONFIG","vif")
      if(!$value$plusargs("MODE=%s",mode)) `uvm_fatal("CONFIG","MODE")
      perturb=$test$plusargs("CHECKER_FLIP");
      v.rst_n=0; repeat(4) @(negedge v.clk); v.rst_n=1;
      if(mode=="addresses") begin
        for(int a=0;a<2048;a++) begin
          data={$urandom,$urandom}; data[10:0]=a;
          request(1,a,data,0,0,0);
        end
        for(int a=2047;a>=0;a--) request(0,a,0,0,0,0);
        for(int a=1;a<2048;a+=2) request(1,a,~gold[a],0,0,0);
        for(int a=0;a<2048;a++) request(0,(a*1031+13)%2048,0,0,0,0);
        if(reads!=4096 || writes!=3072) `uvm_fatal("COUNT","address sweep")
      end else if(mode=="walking") begin
        for(int b=0;b<64;b++) for(int bk=0;bk<8;bk++) begin
          addr=256*bk+(b*17)%256; data=64'd1<<b;
          request(1,addr,data,0,0,0); request(0,addr,0,0,0,0);
          request(1,addr,~data,0,0,0); request(0,addr,0,0,0,0);
        end
        if(reads!=1024 || writes!=1024) `uvm_fatal("COUNT","walking sweep")
      end else if(mode=="ecc" || mode=="ipu_pin_isolation") begin
        if(!$value$plusargs("BANK=%d",bank) || bank<0 || bank>7) `uvm_fatal("CONFIG","BANK")
        addr=bank*256+97; data={$urandom,$urandom};
        request(1,addr,data,0,0,0);
        for(int i=0;i<72;i++) begin
          mask=72'd1<<i; request(0,addr,0,mask,bank,mode=="ecc" ? 1 : 0);
          request(0,addr,0,mask,bank^1,0);
          for(int j=i+1;j<72;j++) request(0,addr,0,mask|(72'd1<<j),bank,mode=="ecc" ? 2 : 0);
        end
        request(0,addr,0,0,bank,0);
        if(mode=="ipu_pin_isolation" && (corrected!=0 || detected!=0 || isolated!=2700))
          `uvm_fatal("COUNT","default IPU injection must be isolated from MPU")
        if(mode=="ecc" && (corrected!=72 || detected!=2556 || isolated!=72)) `uvm_fatal("COUNT","ECC sweep")
      end else `uvm_fatal("CONFIG",mode)
      @(negedge v.clk); v.ext_sram_valid=0; v.err_inject_mask=0;
      @(posedge v.clk); #1;
      if({v.ext_sram_rvalid,v.chip_sec_err,v.chip_ded_err}!==3'b000) `uvm_fatal("HOST_IDLE","stale valid or RAS after read")
      `uvm_info("NEW_UVM_PASS",$sformatf("mode=%s bank=%0d reads=%0d writes=%0d sec=%0d ded=%0d isolated=%0d",mode,bank,reads,writes,corrected,detected,isolated),UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage
module tb_chip_mem;
  import uvm_pkg::*; import chip_mem_tests::*;
  bit clk; always #5 clk=~clk;
  mlu_chip_top_if v(clk);
  mlu_chip_top_dut_wrap dut(v);
  initial begin uvm_config_db#(virtual mlu_chip_top_if)::set(null,"*","vif",v); run_test(); end
endmodule
