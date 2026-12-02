class collective_rows_test extends uvm_test;
  `uvm_component_utils(collective_rows_test)
  virtual mlu_chip_top_if v;
  bit[63:0] mem[2048];int checks,commands,beats;
  function new(string n,uvm_component p);super.new(n,p);endfunction
  task access_word(int a,bit wr,bit[63:0] data=0);
    v.ext_sram_valid=1;v.ext_sram_we=wr;v.ext_sram_addr=a;v.ext_sram_wdata=data;
    #1;if(v.ext_sram_grant!==1) `uvm_fatal("SRAM_GRANT","idle MPU must grant host")
    @(posedge v.clk);#1;
    if(wr) mem[a]=data;
    else begin
      if(v.ext_sram_rvalid!==1 || v.ext_sram_rdata!==mem[a])
        `uvm_fatal("COLLECTIVE_DATA",$sformatf("word=%03h expected=%016h actual=%016h",a,mem[a],v.ext_sram_rdata))
      checks++;
    end
    @(negedge v.clk);v.ext_sram_valid=0;
  endtask
  task reduce_words(int src,int dst,int len,int tag);
    int sent=0,done=0;int count=len?len:1;
    if(v.mpu_cmd_ready!==1) `uvm_fatal("CMD_READY","command not accepted")
    v.mpu_cmd_inst=make_bang_inst(OP_MPU_ALLREDUCE,ENG_MPU_COL,PREC_FP16,SPARSE_DENSE,MEM_SPACE_SRAM,MEM_SPACE_MLULK,0,tag,dst*8,src*8,12,len);
    v.mpu_cmd_valid=1;@(negedge v.clk);v.mpu_cmd_valid=0;
    for(int k=0;k<count*8+25;k++) begin
      if(v.c2c_tx_valid) begin
        if(sent>=count || v.c2c_tx_flit[95:64]!==32'(dst+sent) || v.c2c_tx_flit[63:0]!==mem[src+sent])
          `uvm_fatal("REDUCE_TX",$sformatf("beat=%d src=%h dst=%h wire=%h expected_payload=%h",sent,src,dst,v.c2c_tx_flit,mem[src+sent]))
        sent++;
      end
      if(v.mpu_done_valid) begin done++;if(v.mpu_done_tag!==8'(tag)) `uvm_fatal("CMD_TAG","completion mismatch") end
      @(negedge v.clk);
    end
    if(sent!=count || done!=1) `uvm_fatal("CMD_COUNT",$sformatf("beats=%d/%d done=%d",sent,count,done))
    for(int i=0;i<count;i++) begin mem[dst+i]+=mem[src+i];access_word(dst+i,0);access_word(src+i,0);end
    beats+=sent;commands++;
  endtask
  task run_phase(uvm_phase phase);
    int n,s,d,a;bit[63:0] data;
    phase.raise_objection(this);
    if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"","vif",v)) `uvm_fatal("CFG","missing chip interface")
    repeat(4) @(negedge v.clk);v.rst_n=1;@(negedge v.clk);
    for(int bank=0;bank<8;bank++) begin
      s=256*((bank+1)%8)+33;d=256*bank+90;n=(bank==0)?1:(bank==7)?17:3+bank;
      for(int i=0;i<n;i++) begin
        data={$urandom,$urandom};access_word(s+i,1,data);
        data={$urandom,$urandom};access_word(d+i,1,data);
      end
      for(int i=0;i<n;i++) begin a=d+i+64;access_word(a,1,64'hdeadbeef00000000+a);end
      reduce_words(s,d,bank==0?0:n,8'h91+bank);
      for(int i=0;i<n;i++)access_word(d+i+64,0);
    end
    `uvm_info("COLLECTIVE_ROWS_PASS",$sformatf("banks=8 commands=%0d link_beats=%0d full_word_checks=%0d",commands,beats,checks),UVM_NONE)
    phase.drop_objection(this);
  endtask
endclass
