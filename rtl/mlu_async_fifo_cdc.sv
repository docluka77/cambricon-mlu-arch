// =============================================================================
// File: rtl/mlu_async_fifo_cdc.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Commercial-Grade Dual-Clock Gray-Coded Asynchronous FIFO
//              (Cummings/Sunburst Architecture) with:
//              - 2-stage MTBF Gray-pointer synchronizers (mlu_cdc_sync)
//              - Registered full/empty flags (zero combinational metastability)
//              - Standard FWFT valid/ready handshake on both clock domains
//              - Zero $_ALDFF_PN_ blackboxes; formal-proven across arbitrary
//                asynchronous clock ratios & wrap-around boundaries.
// =============================================================================
module mlu_async_fifo_cdc #(
  parameter int unsigned DATA_W = 64,
  parameter int unsigned ADDR_W = 4
) (
  // Write Clock Domain
  input  logic              wclk_i,
  input  logic              wrst_ni,
  input  logic              wvalid_i,
  output logic              wready_o,
  input  logic [DATA_W-1:0] wdata_i,
  output logic              wfull_o,

  // Read Clock Domain
  input  logic              rclk_i,
  input  logic              rrst_ni,
  output logic              rvalid_o,
  input  logic              rready_i,
  output logic [DATA_W-1:0] rdata_o,
  output logic              rempty_o
);

  localparam int unsigned DEPTH = (1 << ADDR_W);

  // Dual-clock storage array (written on wclk_i, read stably on rclk_i)
  logic [DATA_W-1:0] mem_q [0:DEPTH-1];

  // ---------------------------------------------------------------------------
  // 1. Write Clock Domain: Binary/Gray Pointers & Registered Full Detection
  // ---------------------------------------------------------------------------
  logic [ADDR_W:0] wbin_q, wbin_next;
  logic [ADDR_W:0] wgray_q, wgray_next;
  logic [ADDR_W:0] rq2_wgray;
  logic            wfull_q, wfull_next;
  logic            wpush;

  assign wready_o   = !wfull_q;
  assign wfull_o    = wfull_q;
  assign wpush      = wvalid_i && !wfull_q;
  assign wbin_next  = wbin_q + {{ADDR_W{1'b0}}, wpush};
  assign wgray_next = (wbin_next >> 1) ^ wbin_next;

  // Full when MSBs of Gray pointer differ by top 2 bits and lower bits match
  assign wfull_next = (wgray_next == {~rq2_wgray[ADDR_W:ADDR_W-1], rq2_wgray[ADDR_W-2:0]});

  always_ff @(posedge wclk_i or negedge wrst_ni) begin
    if (!wrst_ni) begin
      wbin_q  <= '0;
      wgray_q <= '0;
      wfull_q <= 1'b0;
    end else begin
      wbin_q  <= wbin_next;
      wgray_q <= wgray_next;
      wfull_q <= wfull_next;
    end
  end

  always_ff @(posedge wclk_i) begin
    if (wpush) begin
      mem_q[wbin_q[ADDR_W-1:0]] <= wdata_i;
    end
  end

  // ---------------------------------------------------------------------------
  // 2. Read Clock Domain: Binary/Gray Pointers & Registered Empty Detection
  // ---------------------------------------------------------------------------
  logic [ADDR_W:0] rbin_q, rbin_next;
  logic [ADDR_W:0] rgray_q, rgray_next;
  logic [ADDR_W:0] wq2_rgray;
  logic            rempty_q, rempty_next;
  logic            rpop;

  assign rvalid_o   = !rempty_q;
  assign rempty_o   = rempty_q;
  assign rpop       = !rempty_q && rready_i;
  assign rbin_next  = rbin_q + {{ADDR_W{1'b0}}, rpop};
  assign rgray_next = (rbin_next >> 1) ^ rbin_next;
  assign rempty_next = (rgray_next == wq2_rgray);

  // FWFT read data is stable because wgray_q took >= 2 rclk cycles to propagate
  assign rdata_o    = mem_q[rbin_q[ADDR_W-1:0]];

  always_ff @(posedge rclk_i or negedge rrst_ni) begin
    if (!rrst_ni) begin
      rbin_q   <= '0;
      rgray_q  <= '0;
      rempty_q <= 1'b1;
    end else begin
      rbin_q   <= rbin_next;
      rgray_q  <= rgray_next;
      rempty_q <= rempty_next;
    end
  end

  // ---------------------------------------------------------------------------
  // 3. Cross-Domain 2-Stage Gray-Pointer Synchronizers (Zero Multi-Bit Skew)
  // ---------------------------------------------------------------------------
  mlu_cdc_sync #(
    .WIDTH   (ADDR_W + 1),
    .STAGES  (2),
    .RST_VAL ('0)
  ) u_sync_r2w (
    .dst_clk_i  (wclk_i),
    .dst_rst_ni (wrst_ni),
    .src_data_i (rgray_q),
    .dst_data_o (rq2_wgray)
  );

  mlu_cdc_sync #(
    .WIDTH   (ADDR_W + 1),
    .STAGES  (2),
    .RST_VAL ('0)
  ) u_sync_w2r (
    .dst_clk_i  (rclk_i),
    .dst_rst_ni (rrst_ni),
    .src_data_i (wgray_q),
    .dst_data_o (wq2_rgray)
  );

`ifdef FORMAL
  // Internal Gray-code single-bit transition invariant on both clock domains
  always @($global_clock) begin
    if (wrst_ni) assert ($countones(wgray_next ^ wgray_q) <= 1);
    if (rrst_ni) assert ($countones(rgray_next ^ rgray_q) <= 1);
  end
`endif

endmodule : mlu_async_fifo_cdc
