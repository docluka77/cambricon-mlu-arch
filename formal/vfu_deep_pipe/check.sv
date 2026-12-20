// =============================================================================
// File: formal/vfu_deep_pipe/check.sv
// Description: SymbiYosys + Bitwuzla Formal Bit-Exact Equivalence Proof for
//              mlu_vfu_sfu_pipe #(.DEEP_PIPE(1'b1)) (7-stage GHz pipeline)
//              vs reference #(.DEEP_PIPE(1'b0)) (2-stage legacy pipeline):
//              - OP_GROUP=0 (bmc_linear): Full 16-bit VADD/VSUB/VRELU/VMAX
//              - OP_GROUP=1 (bmc_mult):   4-bit signed VMUL/ROPE/VCONV_Q2I8/I82Q
//              - OP_GROUP=2 (bmc_sfu):    4-bit signed SOFTMAX/RMSNORM/SWIGLU/QUANT_STAT
// =============================================================================
`include "mlu_pkg.sv"

module vfu_deep_pipe_formal #(
  parameter int unsigned OP_GROUP = 0
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic [1:0]   op_sel_i,
  input  logic         cmd_valid_i,
  input  logic [127:0] cmd_inst_i,
  input  logic [15:0]  a_lo_i,
  input  logic [15:0]  b_lo_i,
  input  logic [3:0]   lut_c_i,
  input  logic [3:0]   lut_s_i
);
  logic init_q = 1'b0;
  always_ff @(posedge clk_i) init_q <= 1'b1;
  always_comb begin
    if (!init_q) assume (!rst_ni);
    else         assume (rst_ni);
  end

  mlu_pkg::mlu_inst_t eff_cmd;
  logic [15:0]        a16, b16;
  logic [127:0]       va_bus, vb_bus, lut_bus;

  always_comb begin
    eff_cmd = cmd_inst_i;
    eff_cmd.src1_or_strd[0] = 1'b0;
    if (OP_GROUP == 0) begin
      a16     = a_lo_i;
      b16     = b_lo_i;
      lut_bus = 128'd0;
      unique case (op_sel_i)
        2'd0: eff_cmd.opcode = mlu_pkg::OP_BANG_VADD;
        2'd1: eff_cmd.opcode = mlu_pkg::OP_BANG_VSUB;
        2'd2: eff_cmd.opcode = mlu_pkg::OP_BANG_VRELU;
        default: eff_cmd.opcode = mlu_pkg::OP_BANG_VMAX;
      endcase
    end else if (OP_GROUP == 1) begin
      a16     = {{12{a_lo_i[3]}}, a_lo_i[3:0]};
      b16     = {{12{b_lo_i[3]}}, b_lo_i[3:0]};
      lut_bus = {4{{{12{lut_s_i[3]}}, lut_s_i}, {{12{lut_c_i[3]}}, lut_c_i}}};
      unique case (op_sel_i)
        2'd0: eff_cmd.opcode = mlu_pkg::OP_BANG_VMUL;
        2'd1: eff_cmd.opcode = mlu_pkg::OP_BANG_ROPE;
        2'd2: eff_cmd.opcode = mlu_pkg::OP_BANG_VCONV_Q2I8;
        default: eff_cmd.opcode = mlu_pkg::OP_BANG_VCONV_I82Q;
      endcase
    end else begin
      a16     = {{12{a_lo_i[3]}}, a_lo_i[3:0]};
      b16     = {{12{b_lo_i[3]}}, b_lo_i[3:0]};
      lut_bus = 128'd0;
      unique case (op_sel_i)
        2'd0: eff_cmd.opcode = mlu_pkg::OP_BANG_SOFTMAX;
        2'd1: eff_cmd.opcode = mlu_pkg::OP_BANG_RMSNORM;
        2'd2: eff_cmd.opcode = mlu_pkg::OP_BANG_SWIGLU;
        default: eff_cmd.opcode = mlu_pkg::OP_BANG_QUANT_STAT;
      endcase
    end
    va_bus = {8{a16}};
    vb_bus = {8{b16}};
  end

  logic         ref_rdy, ref_vo, ref_done, ref_busy;
  logic [127:0] ref_out;
  logic [7:0]   ref_tag;
  logic [31:0]  ref_sm_sum;
  logic [15:0]  ref_sm_max, ref_am, ref_mn, ref_mx, ref_sc;

  logic         dp_rdy, dp_vo, dp_done, dp_busy;
  logic [127:0] dp_out;
  logic [7:0]   dp_tag;
  logic [31:0]  dp_sm_sum;
  logic [15:0]  dp_sm_max, dp_am, dp_mn, dp_mx, dp_sc;

  wire fire = cmd_valid_i && ref_rdy && dp_rdy;

  mlu_vfu_sfu_pipe #(.DEEP_PIPE(1'b0)) u_ref (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .cmd_valid_i(fire), .cmd_ready_o(ref_rdy), .cmd_inst_i(eff_cmd),
    .vec_a_i(va_bus), .vec_b_i(vb_bus), .cos_sin_lut_i(lut_bus),
    .vec_out_o(ref_out), .vec_out_valid_o(ref_vo),
    .softmax_sum_o(ref_sm_sum), .softmax_max_o(ref_sm_max),
    .absmax_o(ref_am), .min_val_o(ref_mn), .max_val_o(ref_mx), .dyn_scale_o(ref_sc),
    .vfu_busy_o(ref_busy), .done_valid_o(ref_done), .done_tag_o(ref_tag)
  );

  mlu_vfu_sfu_pipe #(.DEEP_PIPE(1'b1)) u_deep (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .cmd_valid_i(fire), .cmd_ready_o(dp_rdy), .cmd_inst_i(eff_cmd),
    .vec_a_i(va_bus), .vec_b_i(vb_bus), .cos_sin_lut_i(lut_bus),
    .vec_out_o(dp_out), .vec_out_valid_o(dp_vo),
    .softmax_sum_o(dp_sm_sum), .softmax_max_o(dp_sm_max),
    .absmax_o(dp_am), .min_val_o(dp_mn), .max_val_o(dp_mx), .dyn_scale_o(dp_sc),
    .vfu_busy_o(dp_busy), .done_valid_o(dp_done), .done_tag_o(dp_tag)
  );

  logic         ref_pend_q;
  logic [127:0] ref_out_q;
  logic [7:0]   ref_tag_q;
  logic [31:0]  ref_sm_sum_q;
  logic [15:0]  ref_sm_max_q, ref_am_q, ref_mn_q, ref_mx_q, ref_sc_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ref_pend_q   <= 1'b0;
      ref_out_q    <= '0;
      ref_tag_q    <= '0;
      ref_sm_sum_q <= '0;
      ref_sm_max_q <= '0;
      ref_am_q     <= '0;
      ref_mn_q     <= '0;
      ref_mx_q     <= '0;
      ref_sc_q     <= '0;
    end else begin
      if (ref_done) begin
        ref_pend_q   <= 1'b1;
        ref_out_q    <= ref_out;
        ref_tag_q    <= ref_tag;
        ref_sm_sum_q <= ref_sm_sum;
        ref_sm_max_q <= ref_sm_max;
        ref_am_q     <= ref_am;
        ref_mn_q     <= ref_mn;
        ref_mx_q     <= ref_mx;
        ref_sc_q     <= ref_sc;
      end else if (dp_done) begin
        ref_pend_q <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (init_q && rst_ni) begin
      assert (dp_rdy == !dp_busy);
      assert (dp_vo == dp_done);
      if (dp_done) begin
        assert (ref_pend_q);
        assert (dp_out    == ref_out_q);
        assert (dp_tag    == ref_tag_q);
        assert (dp_sm_sum == ref_sm_sum_q);
        assert (dp_sm_max == ref_sm_max_q);
        assert (dp_am     == ref_am_q);
        assert (dp_mn     == ref_mn_q);
        assert (dp_mx     == ref_mx_q);
        assert (dp_sc     == ref_sc_q);
      end
      cover (dp_done && (dp_out != 128'd0));
    end
  end
endmodule : vfu_deep_pipe_formal
