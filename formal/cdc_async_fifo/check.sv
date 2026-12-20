// =============================================================================
// File: formal/cdc_async_fifo/check.sv
// Description: SymbiYosys + Bitwuzla Multi-Clock Asynchronous Formal Proof for
//              mlu_async_fifo_cdc (Cummings Gray-Coded Dual-Clock Async FIFO).
//              Proves across ALL arbitrary asynchronous wclk_i / rclk_i toggle
//              schedules, phase offsets, and pointer wrap-arounds:
//              1. Gray-code single-bit transition invariant on both domains
//              2. Zero overflow (never overwrites unread entry)
//              3. Zero underflow (never asserts rvalid when mathematically empty)
//              4. Strict FIFO ordering & 100% bit-exact data integrity
//              5. Cover reachability: full, wrap-around, and multi-word transfer
// =============================================================================
module cdc_async_fifo_formal (
  input  logic       wclk_i,
  input  logic       rclk_i,
  input  logic       arst_ni,
  input  logic       wvalid_i,
  input  logic [7:0] wdata_i,
  input  logic       rready_i
);
  localparam int unsigned DATA_W = 8;
  localparam int unsigned ADDR_W = 2; // Depth = 4 (fast wrap-around proof in depth 18)
  localparam int unsigned DEPTH  = (1 << ADDR_W);

  logic              wready_o, wfull_o;
  logic              rvalid_o, rempty_o;
  logic [DATA_W-1:0] rdata_o;

  // Global formal clock forces initial reset active for cycle 0, then released
  logic f_init_q = 1'b0;
  always @($global_clock) begin
    f_init_q <= 1'b1;
  end

  always_comb begin
    if (!f_init_q) assume (!arst_ni);
    else           assume (arst_ni);
  end

  mlu_async_fifo_cdc #(
    .DATA_W (DATA_W),
    .ADDR_W (ADDR_W)
  ) u_dut (
    .wclk_i   (wclk_i),
    .wrst_ni  (arst_ni),
    .wvalid_i (wvalid_i),
    .wready_o (wready_o),
    .wdata_i  (wdata_i),
    .wfull_o  (wfull_o),
    .rclk_i   (rclk_i),
    .rrst_ni  (arst_ni),
    .rvalid_o (rvalid_o),
    .rready_i (rready_i),
    .rdata_o  (rdata_o),
    .rempty_o (rempty_o)
  );

  // Independent Golden Reference Queue (same clock-edge semantics as DUT)
  logic [DATA_W-1:0] gold_mem [0:DEPTH-1];
  logic [ADDR_W:0]   gold_wr_ptr_q, gold_rd_ptr_q;
  wire  [ADDR_W:0]   gold_occ = gold_wr_ptr_q - gold_rd_ptr_q;

  always_ff @(posedge wclk_i or negedge arst_ni) begin
    if (!arst_ni) begin
      gold_wr_ptr_q <= '0;
    end else if (wvalid_i && wready_o) begin
      gold_mem[gold_wr_ptr_q[ADDR_W-1:0]] <= wdata_i;
      gold_wr_ptr_q <= gold_wr_ptr_q + 1'b1;
    end
  end

  always_ff @(posedge rclk_i or negedge arst_ni) begin
    if (!arst_ni) begin
      gold_rd_ptr_q <= '0;
    end else if (rvalid_o && rready_i) begin
      gold_rd_ptr_q <= gold_rd_ptr_q + 1'b1;
    end
  end

  // Formal Safety Invariants & Reachability Covers
  always @($global_clock) begin
    if (f_init_q && arst_ni) begin
      // 1. Flag complementarity (Gray-code 1-bit invariant checked inside DUT `ifdef FORMAL)
      assert (wready_o == !wfull_o);
      assert (rvalid_o == !rempty_o);

      // 2. Zero overflow: occupancy never exceeds DEPTH, and never accepts when truly full
      assert (gold_occ <= (ADDR_W+1)'(DEPTH));
      if (gold_occ == (ADDR_W+1)'(DEPTH)) begin
        assert (wfull_o == 1'b1);
      end

      // 4. Zero underflow & 100% bit-exact FIFO ordering whenever rvalid_o is asserted
      if (rvalid_o) begin
        assert (gold_occ > '0);
        assert (rdata_o == gold_mem[gold_rd_ptr_q[ADDR_W-1:0]]);
      end

      // 5. Reachability covers: full flag, data pop, and pointer MSB wrap-around (>= 5 pops)
      cover (wfull_o);
      cover (rvalid_o && rready_i && (rdata_o == 8'hA5));
      cover (gold_rd_ptr_q >= 3'd5);
    end
  end
endmodule : cdc_async_fifo_formal
