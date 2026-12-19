// Align a COMPUTING timeout and an INFLIGHT timeout on one edge.
module tb_concurrent_fence;
  bit clk, rst_n, admit, done, receive_flit, retire;
  bit [1:0] retry;
  logic ready, slot, stale, allowed, retired;
  logic [1:0] fenced, active;
  logic [31:0] count, ret_count;
  always #5 clk = !clk;
  mlu_tx_lifecycle_tracker #(.NUM_SLOTS(2),.DEADLINE_CYCLES(4)) dut(
    .clk(clk),.rst_n(rst_n),.admit_valid_i(admit),.admit_ready_o(ready),
    .admit_tag_i(32'h123),.admit_slot_o(slot),
    .compute_done_valid_i(done),.compute_done_slot_i(1'b0),.retry_event_i(retry),
    .rx_valid_i(receive_flit),.rx_slot_i(1'b0),.rx_epoch_i(4'd0),
    .rx_tag_i(32'h123),.rx_flit_idx_i(4'd0),.stale_reject_o(stale),.commit_allow_o(allowed),
    .wb_req_valid_i(1'b0),.wb_req_slot_i(1'b0),
    .retire_valid_i(retire),.retire_slot_i(1'b0),.retire_ok_o(retired),
    .slot_fenced_o(fenced),.slot_active_o(active),
    .timeout_fenced_o(count),.total_retired_o(ret_count));
  initial begin
    repeat (2) @(negedge clk); rst_n=1; admit=1;
    @(negedge clk); admit=0;
    @(negedge clk); admit=1; done=1;
    @(negedge clk); admit=0; done=0;
    repeat(5) @(negedge clk);
    if (fenced !== 2'b11 || count !== 2) $fatal(1,"fenced=%b count=%0d want 2",fenced,count);
    receive_flit=1; retire=1; #1;
    if (stale !== 1 || allowed !== 0 || retired !== 1) $fatal(1,"stale fence");
    @(negedge clk); retire=0; admit=1;
    @(negedge clk); admit=0;
    repeat (3) @(negedge clk);
    if (ret_count !== 1 || count !== 2 || active !== 3 || stale !== 1) $fatal(1,"reuse");
    repeat (3) @(negedge clk);
    if (count !== 3 || fenced !== 3) $fatal(1,"single timeout");
    $display("CONCURRENT_FENCE_PASS"); $finish;
  end
endmodule
