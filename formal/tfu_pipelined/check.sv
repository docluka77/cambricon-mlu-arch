// =============================================================================
// File: formal/tfu_pipelined/check.sv
// Description: SymbiYosys + Bitwuzla Formal Equivalence & Safety Proof for
//              mlu_tfu_fractal_mac #(.PIPELINE_EN(1'b1)) vs reference
//              PIPELINE_EN=1'b0 across INT4/INT8/FP8/FP16/BF16, sparsity,
//              pipeline bubbles, and OP_BANG_GEMM_TILE accumulation.
// =============================================================================
`include "mlu_pkg.sv"

module tfu_pipelined_formal #(
  parameter bit          DEEP_INT_ONLY = 1'b0,
  parameter int unsigned PIPE_STAGES   = 2
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         cmd_valid_i,
  input  logic [127:0] cmd_inst_i,
  input  logic         stream_valid_i,
  input  logic [15:0]  act_lo_i,
  input  logic [15:0]  wt_lo_i,
  input  logic [31:0]  sparse_meta_i
);
  // 16-bit symbolic slice in bmc_allprec/cover covers 1×FP16/BF16, 2×FP8/INT8, 4×INT4;
  // 4-bit slice in bmc_deep keeps multi-command depth-14 unrolling fast in Bitwuzla.
  wire [255:0] act_bus = DEEP_INT_ONLY ? {252'd0, act_lo_i[3:0]} : {240'd0, act_lo_i};
  wire [255:0] wt_bus  = DEEP_INT_ONLY ? {252'd0, wt_lo_i[3:0]}  : {240'd0, wt_lo_i};
  localparam logic [15:0] QUANT_SCALE_C = 16'h0100;
  localparam logic [7:0]  QUANT_ZP_C    = 8'd0;

  // Restrict command length to 1..2 beats (and M=1..2 for GEMM_TILE) so full
  // launch -> multi-beat stream w/ bubbles -> drain -> wb -> relaunch fits depth 9.
  mlu_pkg::mlu_inst_t eff_cmd;
  always_comb begin
    eff_cmd = cmd_inst_i;
    if (DEEP_INT_ONLY) begin
      eff_cmd.prec = cmd_inst_i[2] ? mlu_pkg::PREC_INT8 : mlu_pkg::PREC_INT4;
    end
    if (eff_cmd.opcode == mlu_pkg::OP_BANG_GEMM_TILE) begin
      eff_cmd.len_or_dims = {7'd0, (cmd_inst_i[1] ? 1'b1 : 1'b0), 7'd0, (cmd_inst_i[0] ? 1'b1 : 1'b0)};
      if (eff_cmd.len_or_dims[15:8] == 8'd0) eff_cmd.len_or_dims[15:8] = 8'd1;
      if (eff_cmd.len_or_dims[7:0]  == 8'd0) eff_cmd.len_or_dims[7:0]  = 8'd1;
    end else begin
      eff_cmd.len_or_dims = cmd_inst_i[0] ? 16'd2 : 16'd1;
    end
  end

  logic         ref_cmd_rdy, ref_str_rdy, ref_busy, ref_res_v, ref_done_v;
  logic [255:0] ref_res;
  logic [7:0]   ref_tag;
  logic [31:0]  ref_zskip, ref_macs;

  logic         pip_cmd_rdy, pip_str_rdy, pip_busy, pip_res_v, pip_done_v;
  logic [255:0] pip_res;
  logic [7:0]   pip_tag;
  logic [31:0]  pip_zskip, pip_macs;

  // Lockstep command/stream issue whenever BOTH are ready
  wire eff_cmd_v = cmd_valid_i && ref_cmd_rdy && pip_cmd_rdy;
  wire eff_str_v = stream_valid_i && ref_str_rdy && pip_str_rdy;

  mlu_tfu_fractal_mac #(.PIPELINE_EN(1'b0)) u_ref (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .cmd_valid_i(eff_cmd_v), .cmd_ready_o(ref_cmd_rdy), .cmd_inst_i(eff_cmd),
    .stream_valid_i(eff_str_v), .stream_ready_o(ref_str_rdy),
    .nram_act_i(act_bus), .wram_wt_i(wt_bus), .wram_sparse_meta_i(sparse_meta_i),
    .quant_scale_i(QUANT_SCALE_C), .quant_zp_i(QUANT_ZP_C),
    .tfu_busy_o(ref_busy), .result_data_o(ref_res), .result_valid_o(ref_res_v),
    .done_valid_o(ref_done_v), .done_tag_o(ref_tag),
    .zero_skip_cnt_o(ref_zskip), .total_mac_ops_o(ref_macs)
  );

  mlu_tfu_fractal_mac #(.PIPELINE_EN(1'b1), .PIPE_STAGES(PIPE_STAGES)) u_pip (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .cmd_valid_i(eff_cmd_v), .cmd_ready_o(pip_cmd_rdy), .cmd_inst_i(eff_cmd),
    .stream_valid_i(eff_str_v), .stream_ready_o(pip_str_rdy),
    .nram_act_i(act_bus), .wram_wt_i(wt_bus), .wram_sparse_meta_i(sparse_meta_i),
    .quant_scale_i(QUANT_SCALE_C), .quant_zp_i(QUANT_ZP_C),
    .tfu_busy_o(pip_busy), .result_data_o(pip_res), .result_valid_o(pip_res_v),
    .done_valid_o(pip_done_v), .done_tag_o(pip_tag),
    .zero_skip_cnt_o(pip_zskip), .total_mac_ops_o(pip_macs)
  );

  // Capture reference completion result (fires 1 cycle before pipelined version on non-skip)
  logic         ref_latched_q;
  logic [255:0] ref_res_q;
  logic [7:0]   ref_tag_q;
  logic [31:0]  ref_zskip_q, ref_macs_q;
  logic         init_q = 1'b0;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ref_latched_q <= 1'b0;
      ref_res_q     <= 256'd0;
      ref_tag_q     <= 8'd0;
      ref_zskip_q   <= 32'd0;
      ref_macs_q    <= 32'd0;
    end else begin
      if (ref_done_v && !pip_done_v) begin
        ref_latched_q <= 1'b1;
        ref_res_q     <= ref_res;
        ref_tag_q     <= ref_tag;
        ref_zskip_q   <= ref_zskip;
        ref_macs_q    <= ref_macs;
      end else if (pip_done_v) begin
        ref_latched_q <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i) init_q <= 1'b1;

  always_comb begin
    if (!init_q) assume (!rst_ni);
    else         assume (rst_ni);
  end

  always_ff @(posedge clk_i) begin
    if (init_q && rst_ni) begin
      // Handshake invariants on pipelined TFU
      assert (pip_cmd_rdy == !pip_busy);
      assert (pip_res_v == pip_done_v);
      assert (!(pip_cmd_rdy && pip_str_rdy));

      // Exact bit-for-bit output, tag, MAC count, and zero-skip equivalence!
      if (pip_done_v) begin
        if (ref_done_v) begin
          // Single-beat zero-skip fast path: same cycle completion!
          assert (pip_res   == ref_res);
          assert (pip_tag   == ref_tag);
          assert (pip_zskip == ref_zskip);
          assert (pip_macs  == ref_macs);
        end else begin
          assert (ref_latched_q);
          assert (pip_res   == ref_res_q);
          assert (pip_tag   == ref_tag_q);
          assert (pip_zskip == ref_zskip_q);
          assert (pip_macs  == ref_macs_q);
        end
      end

      // Reachability covers
      cover (pip_done_v && ref_done_v && (pip_zskip > 32'd0));                // 1-cycle zero-skip fast path
      cover (pip_done_v && ref_latched_q && (pip_macs >= 32'd64));            // Multi-beat pipelined MAC commit
      cover (pip_done_v && ref_latched_q && (pip_res[31:0] != 32'd0));        // Non-zero pipelined result matches bit-exact
    end
  end
endmodule : tfu_pipelined_formal
