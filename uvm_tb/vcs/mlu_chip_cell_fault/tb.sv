`timescale 1ns/1ps
`include "uvm_macros.svh"
package cell_fault_tests;
  import uvm_pkg::*;
  import chip_mem_tests::*;
  class cell_fault_test extends chip_mem_test;
    `uvm_component_utils(cell_fault_test)
    logic [71:0] saved[8];
    function string cell_path(int bank);
      return $sformatf("tb_cell_fault.dut.u_chip_top.u_mtp_cluster.u_mpu_core.u_mpu_shared_sram.gen_shared_sram_banks[%0d].u_mpu_bank.mem_array[97]",bank);
    endfunction
    function new(string name,uvm_component parent); super.new(name,parent); endfunction
    // Save each clean ECC codeword exactly as encoded by the DUT.
    // Each upset starts from the saved word, so faults cannot accumulate across trials.
    task select_fault(int bank,bit [71:0] mask,bit snapshot=0);
      uvm_hdl_data_t raw;
      if(snapshot) begin
        for(int i=0;i<8;i++) begin
          if(!uvm_hdl_read(cell_path(i),raw) || $isunknown(raw[71:0]))
            `uvm_fatal("HDL_READ",cell_path(i))
          saved[i]=raw[71:0];
        end
      end else begin
        raw='0;
        raw[71:0]=saved[bank]^mask;
        if(!uvm_hdl_deposit(cell_path(bank),raw)) `uvm_fatal("HDL_DEPOSIT",cell_path(bank))
        if(!uvm_hdl_read(cell_path(bank),raw) || raw[71:0]!==(saved[bank]^mask))
          `uvm_fatal("HDL_VERIFY",cell_path(bank))
      end
      #1;
    endtask
    task run_phase(uvm_phase phase);
      int bank,addr,outside;
      bit [71:0] mask;
      phase.raise_objection(this);
      if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"","vif",v)) `uvm_fatal("CONFIG","interfaces")
      if(!$value$plusargs("BANK=%d",bank) || bank<0 || bank>7) `uvm_fatal("CONFIG","BANK")
      v.rst_n=0; repeat(4) @(negedge v.clk); v.rst_n=1;
      for(int b=0;b<8;b++) request(1,b*256+97,{$urandom,$urandom},0,0,0);
      select_fault(0,0,1);
      addr=bank*256+97; outside=(bank^1)*256+97;
      for(int i=0;i<72;i++) begin
        mask=72'd1<<i;
        select_fault(bank,mask); request(0,addr,0,0,0,1);
        request(0,outside,0,0,0,0); isolated++;
        for(int j=i+1;j<72;j++) begin
          select_fault(bank,mask|(72'd1<<j)); request(0,addr,0,0,0,2);
        end
      end
      select_fault(bank,0); request(0,addr,0,0,0,0);
      @(negedge v.clk); v.ext_sram_valid=0;
      @(posedge v.clk); #1;
      if({v.ext_sram_rvalid,v.chip_sec_err,v.chip_ded_err}!==0 || corrected!=72 || detected!=2556 || isolated!=72)
        `uvm_fatal("COUNT","incomplete cell campaign or RAS did not clear")
      `uvm_info("NEW_UVM_PASS",$sformatf("bank=%0d row=97 sec=%0d ded=%0d unaffected_reads=%0d clean_restored=1",bank,corrected,detected,isolated),UVM_NONE)
      phase.drop_objection(this);
    endtask
  endclass
endpackage
module tb_cell_fault;
  import uvm_pkg::*; import cell_fault_tests::*;
  bit clk; always #5 clk=~clk;
  mlu_chip_top_if v(clk);
  mlu_chip_top_dut_wrap dut(v);
  initial begin
    uvm_config_db#(virtual mlu_chip_top_if)::set(null,"*","vif",v);
    run_test();
  end
endmodule
