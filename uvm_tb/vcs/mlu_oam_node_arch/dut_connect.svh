  mlu_4chip_oam_node #(
    .NUM_CHIPS        (4),
    .PCS_REPLAY_DEPTH (8)
  ) u_dut (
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
    .link_err_inject_i          (vif.link_err_inject),
    .link_ack_valid_o           (vif.link_ack_valid),
    .link_nack_valid_o          (vif.link_nack_valid),
    .total_routed_flits_o       (vif.total_routed_flits),
    .total_crc_errs_o           (vif.total_crc_errs),
    .total_retransmits_o        (vif.total_retransmits),
    .collective_completed_cnt_o (vif.collective_completed_cnt)
  );
