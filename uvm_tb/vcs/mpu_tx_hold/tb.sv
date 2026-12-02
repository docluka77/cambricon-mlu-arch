`timescale 1ns/1ps
`include "uvm_macros.svh"
interface transfer_if(input bit clk);
 import uvm_pkg::*;
 import mlu_pkg::*;
 bit rst,cmd_valid,host_valid,host_we,tx_ready,rx_valid;
 mlu_inst_t cmd;
 bit [10:0] addr;
 bit [63:0] data;
 logic [63:0] rd;
 logic grant,rv,cmd_ready,done,tx_valid,rx_ready;
 logic [7:0] tag;
 logic [127:0] tx,rx;
 task word(bit wr,int a,logic[63:0] value,string failure_id="HOST_DATA");
   host_valid=1;host_we=wr;addr=a;data=value;#1;
   if(grant!==1) `uvm_fatal("GRANT","idle host blocked")
   @(posedge clk);#1;
   if(!wr && (rv!==1 || rd!==value))
     `uvm_fatal(failure_id,$sformatf("addr=%h got=%h expected=%h",a,rd,value))
   @(negedge clk);host_valid=0;
 endtask
endinterface
package hold_pkg;
 import uvm_pkg::*;import mlu_pkg::*;
 class hold_test extends uvm_test;
   `uvm_component_utils(hold_test)
   virtual transfer_if v;
   function new(string name,uvm_component parent);super.new(name,parent);endfunction
   task run_phase(uvm_phase phase);
     logic [127:0] held,returned[$];
     bit stalled, rx_sent; int seen,done,waits,stall_at,rx_vc;
     bit check_rx;
     phase.raise_objection(this);
     if(!uvm_config_db#(virtual transfer_if)::get(this,"","vif",v)) `uvm_fatal("CFG","missing interface")
     repeat(4) @(negedge v.clk);v.rst=1;
     for(int i=0;i<3;i++) begin v.word(1,32+i,1<<i);v.word(1,256+i,16<<i);end
     v.word(1,259,64'h9234);
     check_rx=$value$plusargs("OVERLAP_VC=%d",rx_vc);
     if(check_rx) v.word(1,260,64'd16);
     v.cmd='0;v.cmd.opcode=OP_MPU_ALLREDUCE;v.cmd.src0_addr=32*8;
     v.cmd.dst_addr=256*8;v.cmd.src1_or_strd=12;v.cmd.len_or_dims=3;v.cmd.tag_id='h52;
     if(!$value$plusargs("STALL_AT=%d",stall_at)) stall_at=1;
     v.cmd_valid=1;v.tx_ready=1;#1;
     if(v.cmd_ready!==1) `uvm_fatal("CMD","command not accepted")
     @(negedge v.clk);v.cmd_valid=0;
     for(int cyc=0;cyc<48;cyc++) begin
       v.tx_ready=!(seen==stall_at && waits<3);
       v.rx_valid=check_rx && waits==1 && !rx_sent;
       if(v.rx_valid) begin
         v.rx='0;
         v.rx[127:126]=FLIT_HEAD_TAIL;
         v.rx[125]=1'(rx_vc);
         v.rx[95:64]=32'd260;
         v.rx[63:0]=64'd3;
       end
       @(posedge v.clk);
       if(v.rx_valid) begin
         if(v.rx_ready!==1 || !stalled || v.tx_ready)
           `uvm_fatal("RX_OVERLAP","incoming write missed TX hold window")
         rx_sent=1;
       end
       if(stalled && (v.tx_valid!==1 || v.tx!==held))
         `uvm_fatal("TX_HOLD",$sformatf("beat=%0d held=%h now=%h valid=%b",seen,held,v.tx,v.tx_valid))
       stalled=v.tx_valid && !v.tx_ready;
       if(stalled) begin held=v.tx;waits++;end
       if(v.tx_valid && v.tx_ready) begin
         if(seen>=3 || v.tx[95:64]!==32'(256+seen) || v.tx[63:0]!==(64'd1<<seen))
           `uvm_fatal("TX_ORDER",$sformatf("index=%d flit=%h",seen,v.tx))
         returned.push_back(v.tx);seen++;
       end
       if(v.done) begin if(v.tag!==8'h52 || seen!=3) `uvm_fatal("TAG","early/wrong completion") done++;end
       @(negedge v.clk);
     end
     if(seen!=3 || waits!=3 || done!=1) `uvm_fatal("COUNTS","missing transfer/stall/completion")
     if(check_rx) begin
       if(!rx_sent) `uvm_fatal("RX_OVERLAP","missing incoming write")
       v.word(0,260,rx_vc ? 19 : 3,"VC_WRITE_MODE");
     end
     while(returned.size()) begin
       v.rx=returned.pop_front();v.rx_valid=1;#1;
       if(v.rx_ready!==1) `uvm_fatal("RX","blocked response")
       @(negedge v.clk);
     end
     v.rx_valid=0;
     for(int i=0;i<3;i++) begin v.word(0,256+i,17<<i);v.word(0,32+i,1<<i);end
     v.word(0,259,64'h9234);
     `uvm_info("NEW_UVM_PASS",$sformatf("3 accepted beats, 3 stalled cycles, 1 completion, %0d correct readbacks",7+int'(check_rx)),UVM_NONE)
     phase.drop_objection(this);
   endtask
 endclass
endpackage
module tb_mpu_hold;
 import uvm_pkg::*; import hold_pkg::*;
 bit clk;always #5 clk=~clk;transfer_if v(clk);
 mlu_mpu_core dut(.clk_i(clk),.rst_ni(v.rst),.mpu_cmd_valid_i(v.cmd_valid),.mpu_cmd_ready_o(v.cmd_ready),
 .mpu_cmd_inst_i(v.cmd),.mpu_done_valid_o(v.done),.mpu_done_tag_o(v.tag),.ipu_req_valid_i('0),.ipu_req_we_i('0),
 .ipu_req_addr_i('0),.ipu_req_wdata_i('0),.ext_dma_valid_i(v.host_valid),.ext_dma_we_i(v.host_we),.ext_dma_addr_i(v.addr),
 .ext_dma_wdata_i(v.data),.ext_dma_grant_o(v.grant),.ext_dma_rdata_o(v.rd),.ext_dma_rvalid_o(v.rv),
 .noc_tx_valid_o(v.tx_valid),.noc_tx_ready_i(v.tx_ready),.noc_tx_flit_o(v.tx),
 .noc_rx_valid_i(v.rx_valid),.noc_rx_ready_o(v.rx_ready),.noc_rx_flit_i(v.rx),.err_inject_bank_i('0),.err_inject_mask_i('0));
 initial begin uvm_config_db#(virtual transfer_if)::set(null,"*","vif",v);run_test();end
endmodule
