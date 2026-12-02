`include "uvm_macros.svh"
package cam_model_pkg;
 import uvm_pkg::*; import mlu_pkg::*;
 class digits_test extends uvm_test;
  `uvm_component_utils(digits_test)
  virtual mlu_chip_top_if v;
  int tag;
  function new(string name,uvm_component parent);super.new(name,parent);endfunction
  task host(input bit wr,input int word_addr,input logic [63:0] wdata,output logic [63:0] rdata);
   v.ext_sram_valid=1; v.ext_sram_we=wr; v.ext_sram_addr=word_addr; v.ext_sram_wdata=wdata;
   #1;if(v.ext_sram_grant!==1) `uvm_fatal("HOST","Denied")
   @(posedge v.clk); #1;
   if(!wr && v.ext_sram_rvalid!==1) `uvm_fatal("HOST","No read response")
   rdata=v.ext_sram_rdata; @(negedge v.clk); v.ext_sram_valid=0;
  endtask
  task issue(mlu_inst_t cmd);
   int previous;
   previous=v.total_retired_insts; cmd.tag_id=tag++; v.ipu_inst[0]=cmd;v.ipu_inst_valid=1;
   #1; if(v.ipu_inst_ready[0]!==1) `uvm_fatal("ISSUE","Not ready")
   @(negedge v.clk); v.ipu_inst_valid=0;
   repeat(100)begin
    if (v.total_retired_insts==previous+1) return;
    @(negedge v.clk);
   end
   `uvm_fatal("TIMEOUT",$sformatf("tag=%0d",cmd.tag_id))
  endtask
  task dma(mlu_mem_space_e src,mlu_mem_space_e dst,int srcbyte,int dstbyte,int beats);
   mlu_inst_t cmd='0;
   cmd.opcode=OP_BANG_MEMCPY_1D; cmd.engine=ENG_MFU_DMA;cmd.prec=PREC_INT8;
   cmd.src_space=src;cmd.dst_space=dst;cmd.src0_addr=srcbyte;cmd.dst_addr=dstbyte;cmd.len_or_dims=beats;
   issue(cmd);
  endtask
  task matmul(int beats=1);
   mlu_inst_t cmd='0;
   cmd.opcode=OP_BANG_MATMUL; cmd.engine=ENG_TFU_MAT; cmd.prec=PREC_INT8;
   cmd.src_space=MEM_SPACE_NRAM;cmd.dst_space=MEM_SPACE_NRAM;cmd.dst_addr=beats*64;cmd.len_or_dims=beats;
   issue(cmd);
  endtask
  task run_phase(uvm_phase phase);
   integer fd,id,label,expected,bias; int n=0, hit=0, exact=0; string path;
   logic [63:0] weights,x,got,unused,wbias;
   phase.raise_objection(this); tag=0;
   if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"","bus",v) || !$value$plusargs("CASES=%s",path)) `uvm_fatal("CFG","missing")
   fd=$fopen(path,"r");if(!fd || $fscanf(fd,"%h %d",weights,bias)!=2) `uvm_fatal("CFG","weights")
   v.rst_n=0;repeat(4) @(negedge v.clk);v.rst_n=1;@(negedge v.clk);
   wbias='0; wbias[7:0]=bias/64;wbias[15:8]=bias%64;
   for(int bank=0;bank<4;bank++)begin
    host(1,8+bank,bank==0 ? weights : bank==1 ? wbias : 64'd0,unused);
    dma(MEM_SPACE_SRAM,MEM_SPACE_WRAM,(8+bank)*8,bank*1024,1);
   end
   v.wram_ping_pong_sel=1;
   while($fscanf(fd,"%d %h %d %d",id,x,expected,label)==4)begin
    for(int bank=0;bank<4;bank++)host(1,20+bank,bank==0 ? x : bank==1 ? 64'h0140 : 64'd0,unused);
    dma(MEM_SPACE_SRAM,MEM_SPACE_NRAM,20*8,0,4);
    // Sentinel ensures missing writeback cannot look like a valid read.
    host(1,40,64'hbadbadbadbadbadb,unused);
    matmul();
    dma(MEM_SPACE_NRAM,MEM_SPACE_SRAM,64,40*8,1);
    host(0,40,0,got);
    $display("CAM_SCORE %d %d %d %h",id,label,expected,got[31:0]);
    if(got[31:0]===expected[31:0]) exact++;
    if(!$isunknown(got[31:0]) && (($signed(got[31:0])>=0)==label)) hit++;
    n++;
   end
   // Three distinct weight and activation rows exercise back-to-back fetches.
   v.wram_ping_pong_sel=0;
   for(int row=0;row<3;row++) begin
    for(int bank=0;bank<4;bank++) begin
     host(1,8+bank,bank==0 ? 64'(row+2) : 64'd0,unused);
     dma(MEM_SPACE_SRAM,MEM_SPACE_WRAM,(8+bank)*8,bank*1024+row*8,1);
     host(1,20+bank,bank==0 ? 64'(2*row+1) : 64'd0,unused);
    end
    dma(MEM_SPACE_SRAM,MEM_SPACE_NRAM,20*8,row*64,4);
   end
   v.wram_ping_pong_sel=1;
   matmul(3);
   dma(MEM_SPACE_NRAM,MEM_SPACE_SRAM,3*64,40*8,1);
   host(0,40,0,got);
   if(got[31:0]!==32'd31) `uvm_error("MULTIBEAT","1*2+3*3+5*4 must equal 31")
   $fclose(fd);
   `uvm_info("CAM_DIGITS",$sformatf("samples=%0d exact=%0d correct=%0d",n,exact,hit),UVM_NONE)
   if(n!=90 || exact!=n || hit!=90) `uvm_error("MODEL_SCORE","Host-read logits disagree with CPU")
   phase.drop_objection(this);
  endtask
 endclass
 // Exercise the architectural instruction and memory interfaces with the same
 // fixed-point reference vectors used to qualify the standalone execution unit.
 class chip_vectors_test extends digits_test;
  `uvm_component_utils(chip_vectors_test)
  function new(string name,uvm_component parent);
   super.new(name,parent);
  endfunction

  task run_phase(uvm_phase phase);
   string path;
   int fd,fields,mode,number,src_byte,dst_byte,failures;
   logic [7:0] vector_tag;
   logic [127:0] inst,a,b,lut,expected,observed;
   logic [63:0] stats,unused;
   logic [15:0] old_max;
   logic [31:0] denom;
   mlu_inst_t cmd;
   phase.raise_objection(this);
   if (!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"","bus",v) ||
       !$value$plusargs("VECTORS=%s",path)) `uvm_fatal("CFG","missing bus or vectors")
   fd=$fopen(path,"r");
   if (!fd) `uvm_fatal("INPUT",path)
   v.rst_n=0; repeat (4) @(negedge v.clk); v.rst_n=1; @(negedge v.clk);
   while (1) begin
    fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h",mode,vector_tag,inst,a,b,lut,expected,stats,old_max,denom);
    if (fields!=10) break;
    src_byte=(2+(number%5))*64; dst_byte=(9+(number%7))*64;
    if ($test$plusargs("BANK_OFFSETS")) begin
     src_byte+=8*(number%8); dst_byte+=8*((number+3)%8);
    end
    for (int word=0;word<4;word++) begin
     host(1,20+word,word<2 ? a[64*(word%2)+:64] : b[64*(word%2)+:64],unused);
    end
    dma(MEM_SPACE_SRAM,MEM_SPACE_NRAM,20*8,src_byte,4);
    // Complement of the expected value detects missing or partial writeback.
    for (int word=0;word<2;word++) host(1,40+word,~expected[word*64+:64],unused);
    dma(MEM_SPACE_SRAM,MEM_SPACE_NRAM,40*8,dst_byte,2);
    cmd=inst; cmd.engine=ENG_VFU_VEC; cmd.src_space=MEM_SPACE_NRAM; cmd.dst_space=MEM_SPACE_NRAM;
    cmd.src0_addr=src_byte; cmd.dst_addr=dst_byte; cmd.len_or_dims=1;
    v.vfu_cos_sin_lut=lut;
    issue(cmd);
    dma(MEM_SPACE_NRAM,MEM_SPACE_SRAM,dst_byte,44*8,2);
    for (int word=0;word<2;word++) host(0,44+word,0,observed[word*64+:64]);
    if ($test$plusargs("FLIP") && number==7) expected[96]=~expected[96];
    if (observed!==expected) begin
     if (failures<4) `uvm_error("CHIP_VECTOR",$sformatf("command=%0d op=%0d src=%h dst=%h want=%h got=%h",number,mode,cmd.src0_addr,cmd.dst_addr,expected,observed))
     failures++;
    end
    number++;
   end
   $fclose(fd);
   if (number!=32 || failures) `uvm_fatal("CHIP_VECTOR_COUNT",$sformatf("vectors=%0d failures=%0d",number,failures))
   `uvm_info("CAM_DIGITS",$sformatf("chip VFU host-read vectors=%0d lanes=%0d",number,8*number),UVM_NONE)
   phase.drop_objection(this);
  endtask
 endclass
endpackage
module cam_model_top;
 import uvm_pkg::*;import cam_model_pkg::*;bit clk;always #5 clk=~clk;
 mlu_chip_top_if bus(clk);mlu_chip_top_dut_wrap dut(bus);
 initial begin uvm_config_db#(virtual mlu_chip_top_if)::set(null,"*","bus",bus);run_test("digits_test");end
endmodule
