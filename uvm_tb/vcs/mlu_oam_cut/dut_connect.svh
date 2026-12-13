  logic [3:0] down,locked,flip,isolated,restarting;
  wire [3:0][31:0] recovered,discarded;
  int cut_src,cut_beat,cut_len,age;
  bit hit,was_nack,was_reset,returned;
  logic [127:0] lost;
  initial begin
    if(!$value$plusargs("START=%d",cut_src) || !$value$plusargs("BEAT=%d",cut_beat) ||
       !$value$plusargs("DURATION=%d",cut_len)) $fatal(1,"missing fault coordinates");
    down=0;locked=15;flip=0;
  end
  bit erase;
  int suppressed,returns,erased;
  logic [3:0] drop,dup;
  initial begin erase=$test$plusargs("ACK_LOSS");drop=0;end
  // Fail the replay following a CRC rejection, even for a one-cycle cut.
  always @(negedge clk) begin
    #1;
    flip=0;drop=0;
    if(vif.rst_n) begin
      if(!hit && u_dut.pcs_tx_valid[cut_src] && u_dut.pcs_tx_ready[cut_src] &&
           u_dut.pcs_tx_flit[cut_src][31:0]==cut_beat &&
           u_dut.pcs_tx_flit[cut_src][63:56]==cut_src) begin
        if(erase) drop[cut_src]=1; else flip[cut_src]=1;
        hit=1;lost=u_dut.pcs_tx_flit[cut_src];
      end else if(hit) begin
        age++;
        // Repeated ACK erasures after retraining. An ACK for a duplicate
        // must not emit another FIFO entry.
        if(erase && erased<4) drop[cut_src]=1;
        down[cut_src]=age<=cut_len;
        locked[cut_src]=age>cut_len && age!=cut_len+5;
      end
    end
  end
  always @(posedge clk) if(vif.rst_n && hit) begin
    if(u_dut.pcs_rx_valid[cut_src] && drop[cut_src]) erased++;
    if(dup[cut_src]) suppressed++;
    if(u_dut.pcs_rx_valid[cut_src] && !returned) returns++;
    if(flip[cut_src]) was_nack=vif.link_nack_valid[cut_src];
    if(restarting[cut_src]) was_reset=1;
    if(|(isolated & ~(4'b1<<cut_src)) || |discarded)
      $fatal(1,"unexpected peer isolation or drop");
    if(!returned && vif.link_ack_valid[cut_src]) begin
      if(!was_reset || (!erase && !was_nack) || recovered[cut_src]!=1 ||
         u_dut.pcs_tx_flit[cut_src]!==lost) $fatal(1,"wrong first transfer after PCS reset");
      if(erase && (erased!=4 || suppressed!=4 || returns!=5))
        $fatal(1,"bad erasure accounting");
      if(erase) $display("ACK_LOSS erased=%0d suppressed=%0d good=%0d",erased,suppressed,returns);
      returned=1;cut_status::resumed=1;
      $display("PACKET_RESUMED link=%0d beat=%0d elapsed=%0d",cut_src,cut_beat,age);
    end
  end
  mlu_4chip_oam_node #(
    .LINK_GUARD(1),.ACK_ERASURE(1),.NUM_CHIPS        (4),
    .PCS_REPLAY_DEPTH (8)
  ) u_dut (
    .drop_ack_i(drop),.duplicate_o(dup),
    .clk_i                      (clk),
    .rst_ni                     (vif.rst_n),
    .allreduce_start_i          (vif.allreduce_start),
    .allreduce_mode_i           (vif.allreduce_mode),
    .local_grad_i               (vif.local_grad),
    .allreduce_done_o           (vif.allreduce_done),
    .final_allreduce_sum_o      (vif.final_allreduce_sum),
    .allreduce_busy_o           (vif.allreduce_busy),
    .allreduce_hops_taken_o     (vif.allreduce_hops_taken),
    .chip_tx_valid_i            (vif.chip_tx_valid),
    .chip_tx_ready_o            (vif.chip_tx_ready),
    .chip_tx_flit_i             (vif.chip_tx_flit),
    .chip_rx_valid_o            (vif.chip_rx_valid),
    .chip_rx_ready_i            (vif.chip_rx_ready),
    .chip_rx_flit_o             (vif.chip_rx_flit),
    .link_err_inject_i          (vif.link_err_inject | flip),
    .link_down_i(down),.link_locked_i(locked),.isolated_o(isolated),
    .pcs_reset_o(restarting),.recoveries_o(recovered),.discards_o(discarded),
    .link_ack_valid_o           (vif.link_ack_valid),
    .link_nack_valid_o          (vif.link_nack_valid),
    .total_routed_flits_o       (vif.total_routed_flits),
    .total_crc_errs_o           (vif.total_crc_errs),
    .total_retransmits_o        (vif.total_retransmits),
    .collective_completed_cnt_o (vif.collective_completed_cnt)
  );
