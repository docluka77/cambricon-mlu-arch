// =============================================================================
// File: formal/coll_barrier/check.sv
// Description: Bounded Model Checking proof for mlu_collective_fabric
//              2-phase hardware Barrier safety under unconstrained staggered
//              rank arrivals, CRC flips, ACK drops, link cuts, and PCS resets.
// =============================================================================
module coll_barrier_check (
  input logic       clk,
  input logic       rst_n,
  input logic       valid_i,
  input logic [3:0] rank_arrive_i,
  input logic [3:0] up_i,
  input logic [3:0] corrupt_i,
  input logic [3:0] drop_ack_i,
  input logic [3:0] link_reset_i,
  input logic [3:0] ready_i
);
  logic             ready_o, fault_o;
  logic [3:0]       valid_o, tx_o, rx_o, retry_o, dup_o, crc_o, pcs_reset_o;
  logic [31:0]      tag_o;
  logic [3:0]       epoch_o;
  logic [3:0][3:0][33:0] result_o;

  mlu_collective_fabric #(
    .NUM_RANKS      (4),
    .NUM_ELEMS      (4),
    .WINDOW_DEPTH   (2),
    .REPLAY_DEPTH   (2),
    .TIMEOUT_CYCLES (2)
  ) dut (
    .clk           (clk),
    .rst_n         (rst_n),
    .valid_i       (valid_i),
    .ready_o       (ready_o),
    .coll_op_i     (3'd6), // COLL_BARRIER
    .red_func_i    (2'd0),
    .root_i        (2'd0),
    .tag_i         (32'hBA77_0001),
    .rank_arrive_i (rank_arrive_i),
    .data_i        ('0),
    .up_i          (up_i),
    .corrupt_i     (corrupt_i),
    .drop_ack_i    (drop_ack_i),
    .link_reset_i  (link_reset_i),
    .ready_i       (ready_i),
    .valid_o       (valid_o),
    .tag_o         (tag_o),
    .epoch_o       (epoch_o),
    .result_o      (result_o),
    .tx_o          (tx_o),
    .rx_o          (rx_o),
    .retry_o       (retry_o),
    .dup_o         (dup_o),
    .crc_o         (crc_o),
    .pcs_reset_o   (pcs_reset_o),
    .fault_o       (fault_o)
  );

  logic       past_valid = 1'b0;
  logic       bar_active_q;
  logic [3:0] ever_arrived_q;
  logic [3:0] retired_q;
  logic       saw_stagger_q;
  logic       saw_fault_q;
  logic       bar_done_q;

  always_comb assume (rst_n == past_valid);

  wire launch = valid_i && ready_o;
  wire [3:0] next_arrived = ever_arrived_q | rank_arrive_i;
  wire [3:0] next_retired = retired_q | (valid_o & ready_i);

  always_ff @(posedge clk) begin
    if (!past_valid) begin
      past_valid     <= 1'b1;
      bar_active_q   <= 1'b0;
      ever_arrived_q <= 4'd0;
      retired_q      <= 4'd0;
      saw_stagger_q  <= 1'b0;
      saw_fault_q    <= 1'b0;
      bar_done_q     <= 1'b0;
    end else begin
      // Launch at most one barrier in this BMC window for clean accounting
      if (bar_active_q || bar_done_q) assume (!valid_i);

      // Core safety invariants
      assert (!fault_o);

      // STRICT BARRIER CAUSALITY:
      // No rank may assert valid_o before ALL 4 ranks have arrived!
      if (bar_active_q && !(&ever_arrived_q)) begin
        assert (valid_o == 4'd0);
      end

      if (launch) begin
        bar_active_q   <= 1'b1;
        ever_arrived_q <= rank_arrive_i;
        retired_q      <= 4'd0;
        if ((rank_arrive_i != 4'd0) && (rank_arrive_i != 4'hF))
          saw_stagger_q <= 1'b1;
      end else if (bar_active_q) begin
        ever_arrived_q <= next_arrived;
        retired_q      <= next_retired;
        if ((next_arrived != 4'd0) && (next_arrived != 4'hF))
          saw_stagger_q <= 1'b1;
        if ((|crc_o) || (|retry_o) || (|pcs_reset_o) || (|dup_o))
          saw_fault_q <= 1'b1;
        if (&next_retired) begin
          bar_active_q <= 1'b0;
          bar_done_q   <= 1'b1;
        end
      end

      // Reachability covers: staggered completion & fault-recovered completion
      cover (bar_done_q && saw_stagger_q);
      cover (bar_done_q && saw_stagger_q && saw_fault_q);
    end
  end
endmodule : coll_barrier_check
