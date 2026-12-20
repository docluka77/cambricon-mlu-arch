// =============================================================================
// File: rtl/mlu_vfu_sfu_pipe.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Commercial-Grade Vector & Special Function Unit (VFU/SFU)
//              8-Lane 16-bit (Q8.8 / INT16) 2-Cycle Deterministic Pipeline:
//              - ZERO combinational hardware dividers (eliminates 18x 32-bit
//                dividers via exact multiply-shift /7, /127 and a single
//                shared Stage-1 64-entry PWL reciprocal + 1-step exact
//                remainder correction, proven 100% bit-exact).
//              - ONE shared 16-lane hardware multiplier bank (8x 22b*18b +
//                8x 21b*18b) across all 13 BANG vector & LLM ops:
//                VADD, VSUB, VMUL, VRELU, VMAX, SOFTMAX, ROPE, RMSNORM,
//                SWIGLU, QUANT_STAT, VREQUANT, VCONV_Q2I8, VCONV_I82Q.
// =============================================================================
`include "mlu_pkg.sv"

module mlu_vfu_sfu_pipe #(
  parameter bit DEEP_PIPE = 1'b0
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // Dispatched VFU Command Interface (from BANG ICU)
  input  logic         cmd_valid_i,
  output logic         cmd_ready_o,
  input  logic [127:0] cmd_inst_i,

  // 8-Lane x 16-bit (128-bit) Vector Operands & RoPE Sin/Cos Lookup Table Input
  input  logic [127:0] vec_a_i,
  input  logic [127:0] vec_b_i,
  input  logic [127:0] cos_sin_lut_i,

  // 8-Lane x 16-bit (128-bit) Vector Result & Valid Output
  output logic [127:0] vec_out_o,
  output logic         vec_out_valid_o,

  // FlashAttention Online Safe Softmax Running State Outputs
  output logic [31:0]  softmax_sum_o,
  output logic [15:0]  softmax_max_o,

  // Cambricon-Q Dynamic Statistical Quantizer Outputs
  output logic [15:0]  absmax_o,
  output logic [15:0]  min_val_o,
  output logic [15:0]  max_val_o,
  output logic [15:0]  dyn_scale_o,

  // Status & ICU Completion Handshake
  output logic         vfu_busy_o,
  output logic         done_valid_o,
  output logic [7:0]   done_tag_o
);

  // ---------------------------------------------------------------------------
  // 1. Helper Functions: Sign-Extend, Saturating Clamp, PWL Exp/Sigmoid,
  //    RMSNorm Inv-Sqrt ROM, Exact Constant Div (/7,/127), & Scalar Reciprocal
  // ---------------------------------------------------------------------------
  function automatic logic signed [31:0] sext16(input logic [15:0] v);
    sext16 = $signed({{16{v[15]}}, v});
  endfunction

  function automatic logic signed [15:0] sat_s16(input logic signed [31:0] val);
    if (val > $signed(32'd32767)) begin
      sat_s16 = $signed(16'd32767);
    end else if (val < -$signed(32'd32768)) begin
      sat_s16 = $signed(16'h8000);
    end else begin
      sat_s16 = $signed(val[15:0]);
    end
  endfunction

  function automatic logic [15:0] abs_s16(input logic [15:0] xi);
    abs_s16 = xi[15] ? (~xi + 16'd1) : xi;
  endfunction

  // 6-Segment Piecewise-Linear Approximation of exp(d) for d <= 0 in Q8.8 -> [1..256]
  function automatic logic [15:0] pwl_exp_q88(input logic signed [31:0] d32);
    logic signed [31:0] y;
    if (d32 >= $signed(32'd0)) begin
      y = $signed(32'd256);
    end else if (d32 >= -$signed(32'd256)) begin
      y = $signed(32'd256) + (($signed(32'd162) * d32) >>> 8);
    end else if (d32 >= -$signed(32'd512)) begin
      y = $signed(32'd94)  + (($signed(32'd59)  * (d32 + $signed(32'd256))) >>> 8);
    end else if (d32 >= -$signed(32'd768)) begin
      y = $signed(32'd35)  + (($signed(32'd22)  * (d32 + $signed(32'd512))) >>> 8);
    end else if (d32 >= -$signed(32'd1024)) begin
      y = $signed(32'd13)  + (($signed(32'd8)   * (d32 + $signed(32'd768))) >>> 8);
    end else if (d32 >= -$signed(32'd1536)) begin
      y = $signed(32'd5)   + (($signed(32'd2)   * (d32 + $signed(32'd1024))) >>> 8);
    end else begin
      y = $signed(32'd1);
    end
    pwl_exp_q88 = sat_s16((y < $signed(32'd1)) ? $signed(32'd1) :
                          ((y > $signed(32'd256)) ? $signed(32'd256) : y));
  endfunction

  // Piecewise-Linear Approximation of sigmoid(g) in Q8.8 -> [0 .. 256] (9-bit unsigned)
  function automatic logic [8:0] pwl_sigmoid_q88(input logic [15:0] g_q88);
    logic signed [31:0] g32;
    logic signed [31:0] abs_g;
    logic signed [31:0] pos_sig;
    logic signed [31:0] res_sig;
    g32   = sext16(g_q88);
    abs_g = (g32 < $signed(32'd0)) ? -g32 : g32;
    if (abs_g <= $signed(32'd256)) begin
      pos_sig = $signed(32'd128) + (($signed(32'd60) * abs_g) >>> 8);
    end else if (abs_g <= $signed(32'd512)) begin
      pos_sig = $signed(32'd188) + (($signed(32'd38) * (abs_g - $signed(32'd256))) >>> 8);
    end else if (abs_g <= $signed(32'd1024)) begin
      pos_sig = $signed(32'd226) + (($signed(32'd25) * (abs_g - $signed(32'd512))) >>> 9);
    end else begin
      pos_sig = $signed(32'd256);
    end
    res_sig = (g32 < $signed(32'd0)) ? ($signed(32'd256) - pos_sig) : pos_sig;
    if (res_sig < $signed(32'd0))        pwl_sigmoid_q88 = 9'd0;
    else if (res_sig > $signed(32'd256)) pwl_sigmoid_q88 = 9'd256;
    else                                 pwl_sigmoid_q88 = res_sig[8:0];
  endfunction

  // RMSNorm Inverse-Root 48-Entry Interpolated ROM (Q5.16 unsigned gain in [0,16])
  // Factored into Stage-1B normalization (rms_norm_prep) and Stage-1C ROM+interp
  // (rms_rom_interp) so DEEP_PIPE=1 and DEEP_PIPE=0 share the exact same math.
  function automatic logic [22:0] rms_norm_prep(input logic [31:0] variance_q16);
    int msb, half_exp;
    logic [31:0] mantissa;
    logic [5:0]  interval;
    logic [11:0] frac;
    logic signed [4:0] half_exp_s5;
    msb = 0;
    for (int i = 0; i < 31; i++)
      if (variance_q16[i]) msb = i;
    half_exp = (msb - 16) >>> 1;
    mantissa = (half_exp < 0) ? (variance_q16 << (-2 * half_exp))
                              : (variance_q16 >> (2 * half_exp));
    interval    = 6'((mantissa >> 12) - 16);
    frac        = mantissa[11:0];
    half_exp_s5 = 5'(half_exp);
    rms_norm_prep = {half_exp_s5, interval, frac};
  endfunction

  function automatic logic [20:0] rms_rom_interp(
    input logic signed [4:0] half_exp_s5,
    input logic [5:0]        interval,
    input logic [11:0]       frac
  );
    logic [28:0] coefficients;
    logic [23:0] interpolation;
    logic [11:0] interp_hi;
    logic [20:0] base_gain;
    int          half_exp;
    half_exp = int'(half_exp_s5);
    case (interval)
      6'd0:  coefficients = {17'd65536, 12'd1957};
      6'd1:  coefficients = {17'd63579, 12'd1791};
      6'd2:  coefficients = {17'd61788, 12'd1648};
      6'd3:  coefficients = {17'd60140, 12'd1523};
      6'd4:  coefficients = {17'd58617, 12'd1412};
      6'd5:  coefficients = {17'd57205, 12'd1316};
      6'd6:  coefficients = {17'd55889, 12'd1228};
      6'd7:  coefficients = {17'd54661, 12'd1151};
      6'd8:  coefficients = {17'd53510, 12'd1081};
      6'd9:  coefficients = {17'd52429, 12'd1018};
      6'd10: coefficients = {17'd51411, 12'd961};
      6'd11: coefficients = {17'd50450, 12'd909};
      6'd12: coefficients = {17'd49541, 12'd862};
      6'd13: coefficients = {17'd48679, 12'd818};
      6'd14: coefficients = {17'd47861, 12'd779};
      6'd15: coefficients = {17'd47082, 12'd741};
      6'd16: coefficients = {17'd46341, 12'd708};
      6'd17: coefficients = {17'd45633, 12'd676};
      6'd18: coefficients = {17'd44957, 12'd647};
      6'd19: coefficients = {17'd44310, 12'd619};
      6'd20: coefficients = {17'd43691, 12'd595};
      6'd21: coefficients = {17'd43096, 12'd571};
      6'd22: coefficients = {17'd42525, 12'd548};
      6'd23: coefficients = {17'd41977, 12'd528};
      6'd24: coefficients = {17'd41449, 12'd509};
      6'd25: coefficients = {17'd40940, 12'd490};
      6'd26: coefficients = {17'd40450, 12'd473};
      6'd27: coefficients = {17'd39977, 12'd457};
      6'd28: coefficients = {17'd39520, 12'd442};
      6'd29: coefficients = {17'd39078, 12'd427};
      6'd30: coefficients = {17'd38651, 12'd413};
      6'd31: coefficients = {17'd38238, 12'd401};
      6'd32: coefficients = {17'd37837, 12'd388};
      6'd33: coefficients = {17'd37449, 12'd376};
      6'd34: coefficients = {17'd37073, 12'd365};
      6'd35: coefficients = {17'd36708, 12'd355};
      6'd36: coefficients = {17'd36353, 12'd345};
      6'd37: coefficients = {17'd36008, 12'd335};
      6'd38: coefficients = {17'd35673, 12'd326};
      6'd39: coefficients = {17'd35347, 12'd317};
      6'd40: coefficients = {17'd35030, 12'd308};
      6'd41: coefficients = {17'd34722, 12'd301};
      6'd42: coefficients = {17'd34421, 12'd293};
      6'd43: coefficients = {17'd34128, 12'd285};
      6'd44: coefficients = {17'd33843, 12'd279};
      6'd45: coefficients = {17'd33564, 12'd272};
      6'd46: coefficients = {17'd33292, 12'd265};
      6'd47: coefficients = {17'd33027, 12'd259};
      default: coefficients = {17'd32768, 12'd0};
    endcase
    interpolation = (24'(coefficients[11:0]) * 24'(frac)) + 24'd2048;
    interp_hi     = 12'(interpolation >> 12);
    base_gain     = {4'b0, coefficients[28:12]} - {9'b0, interp_hi};
    if (half_exp <= 0) rms_rom_interp = base_gain << (-half_exp);
    else               rms_rom_interp = (base_gain + (21'd1 << (half_exp - 1))) >> half_exp;
  endfunction

  function automatic logic [20:0] rms_gain_q16(input logic [31:0] variance_q16);
    logic [22:0] prep;
    prep = rms_norm_prep(variance_q16);
    rms_gain_q16 = rms_rom_interp($signed(prep[22:18]), prep[17:12], prep[11:0]);
  endfunction

  // Exact Divider-Free Constant Division (proven 0 mismatches over all 65,536 inputs):
  //   floor(x / 7)   == (x * 74899) >> 19
  //   floor(x / 127) == (x * 66053) >> 23
  function automatic logic [15:0] calc_dyn_scale(
    input logic [15:0]        absmax_v,
    input mlu_pkg::mlu_prec_e prec_v
  );
    logic [38:0] p_div7;
    logic [38:0] p_div127;
    logic [15:0] sc;
    p_div7   = 39'(absmax_v) * 39'd74899;
    p_div127 = 39'(absmax_v) * 39'd66053;
    sc       = (prec_v == mlu_pkg::PREC_INT4) ? 16'(p_div7 >> 19) : 16'(p_div127 >> 23);
    calc_dyn_scale = (absmax_v == 16'd0 || sc == 16'd0) ? 16'd1 : sc;
  endfunction

  // Single Shared 64-Entry PWL Reciprocal Unit for d in [1..65536]
  // Returns {k[4:0], r_q16[16:0]} (22b) with r_q16 / 2^(16+k) ~= 1/d (< 1e-4 err).
  function automatic logic [21:0] calc_recip_q16(input logic [16:0] d_in);
    logic [16:0] d_safe;
    logic [4:0]  k;
    logic [15:0] norm_lo;
    logic [5:0]  idx;
    logic [9:0]  frac;
    logic [27:0] coeff;
    logic [20:0] delta_p;
    logic [16:0] r_q16;
    d_safe = (d_in == 17'd0) ? 17'd1 : d_in;
    k      = 5'd0;
    for (int b = 0; b < 17; b++) begin
      if (d_safe[b]) k = 5'(b);
    end
    norm_lo = 16'(d_safe << (5'd16 - k));
    idx     = norm_lo[15:10];
    frac    = norm_lo[9:0];
    case (idx)
      6'd0:  coeff = {17'd65536, 11'd1008};
      6'd1:  coeff = {17'd64528, 11'd978};
      6'd2:  coeff = {17'd63550, 11'd948};
      6'd3:  coeff = {17'd62602, 11'd921};
      6'd4:  coeff = {17'd61681, 11'd894};
      6'd5:  coeff = {17'd60787, 11'd868};
      6'd6:  coeff = {17'd59919, 11'd844};
      6'd7:  coeff = {17'd59075, 11'd821};
      6'd8:  coeff = {17'd58254, 11'd798};
      6'd9:  coeff = {17'd57456, 11'd776};
      6'd10: coeff = {17'd56680, 11'd756};
      6'd11: coeff = {17'd55924, 11'd736};
      6'd12: coeff = {17'd55188, 11'd717};
      6'd13: coeff = {17'd54471, 11'd698};
      6'd14: coeff = {17'd53773, 11'd681};
      6'd15: coeff = {17'd53092, 11'd663};
      6'd16: coeff = {17'd52429, 11'd647};
      6'd17: coeff = {17'd51782, 11'd632};
      6'd18: coeff = {17'd51150, 11'd616};
      6'd19: coeff = {17'd50534, 11'd602};
      6'd20: coeff = {17'd49932, 11'd587};
      6'd21: coeff = {17'd49345, 11'd574};
      6'd22: coeff = {17'd48771, 11'd561};
      6'd23: coeff = {17'd48210, 11'd547};
      6'd24: coeff = {17'd47663, 11'd536};
      6'd25: coeff = {17'd47127, 11'd524};
      6'd26: coeff = {17'd46603, 11'd512};
      6'd27: coeff = {17'd46091, 11'd501};
      6'd28: coeff = {17'd45590, 11'd490};
      6'd29: coeff = {17'd45100, 11'd480};
      6'd30: coeff = {17'd44620, 11'd469};
      6'd31: coeff = {17'd44151, 11'd460};
      6'd32: coeff = {17'd43691, 11'd451};
      6'd33: coeff = {17'd43240, 11'd441};
      6'd34: coeff = {17'd42799, 11'd432};
      6'd35: coeff = {17'd42367, 11'd424};
      6'd36: coeff = {17'd41943, 11'd415};
      6'd37: coeff = {17'd41528, 11'd407};
      6'd38: coeff = {17'd41121, 11'd400};
      6'd39: coeff = {17'd40721, 11'd391};
      6'd40: coeff = {17'd40330, 11'd384};
      6'd41: coeff = {17'd39946, 11'd377};
      6'd42: coeff = {17'd39569, 11'd370};
      6'd43: coeff = {17'd39199, 11'd363};
      6'd44: coeff = {17'd38836, 11'd356};
      6'd45: coeff = {17'd38480, 11'd350};
      6'd46: coeff = {17'd38130, 11'd343};
      6'd47: coeff = {17'd37787, 11'd338};
      6'd48: coeff = {17'd37449, 11'd331};
      6'd49: coeff = {17'd37118, 11'd326};
      6'd50: coeff = {17'd36792, 11'd320};
      6'd51: coeff = {17'd36472, 11'd314};
      6'd52: coeff = {17'd36158, 11'd309};
      6'd53: coeff = {17'd35849, 11'd304};
      6'd54: coeff = {17'd35545, 11'd299};
      6'd55: coeff = {17'd35246, 11'd293};
      6'd56: coeff = {17'd34953, 11'd289};
      6'd57: coeff = {17'd34664, 11'd284};
      6'd58: coeff = {17'd34380, 11'd280};
      6'd59: coeff = {17'd34100, 11'd275};
      6'd60: coeff = {17'd33825, 11'd271};
      6'd61: coeff = {17'd33554, 11'd266};
      6'd62: coeff = {17'd33288, 11'd262};
      default: coeff = {17'd33026, 11'd258};
    endcase
    delta_p = (21'(coeff[10:0]) * 21'(frac));
    r_q16   = coeff[27:11] - 17'(delta_p >> 10);
    calc_recip_q16 = {k, r_q16};
  endfunction

  mlu_pkg::mlu_inst_t dec_cmd;
  assign dec_cmd = cmd_inst_i;

  generate
  if (!DEEP_PIPE) begin : gen_legacy_2cycle
  // ---------------------------------------------------------------------------
  // 2. Pipeline State & Latched Operands (2-Cycle Deterministic Execution)
  // ---------------------------------------------------------------------------
  typedef enum logic [1:0] {
    VFU_IDLE = 2'b00,
    VFU_S1   = 2'b01,
    VFU_S2   = 2'b10
  } vfu_state_e;

  vfu_state_e           state_q;
  mlu_pkg::mlu_opcode_e op_q;
  mlu_pkg::mlu_prec_e   prec_q;
  logic [7:0]           tag_q;
  logic                 cont_mode_q;
  logic [127:0]         a_q;
  logic [127:0]         b_q;
  logic [127:0]         lut_q;

  logic signed [15:0]   s1_max_q;
  logic signed [15:0]   s1_min_q;
  logic [15:0]          s1_absmax_q;
  logic [15:0]          s1_dyn_scale_q;
  logic signed [15:0]   s1_m_new_q;
  logic [31:0]          s1_l_new_q;
  logic [127:0]         s1_exp_q;
  logic [20:0]          s1_rsqrt_q;
  logic [16:0]          s1_recip_r_q;
  logic [4:0]           s1_recip_k_q;
  logic [8:0]           s1_sig_q [0:7];

  assign cmd_ready_o = (state_q == VFU_IDLE);
  assign vfu_busy_o  = (state_q != VFU_IDLE);

  // ---------------------------------------------------------------------------
  // 3. Stage 1 Combinational Reductions + Shared Scalar Reciprocal + Sigmoid
  // ---------------------------------------------------------------------------
  logic signed [15:0] comb_max;
  logic signed [15:0] comb_min;
  logic [15:0]        comb_absmax;
  logic [15:0]        comb_dyn_scale;
  logic signed [15:0] comb_m_new;
  logic [15:0]        comb_old_exp;
  logic [127:0]       comb_exp_lane;
  logic [47:0]        old_sum_product;
  logic [31:0]        comb_l_scaled;
  logic [31:0]        comb_l_new;
  logic [33:0]        comb_sq_sum;
  logic [31:0]        comb_mean_sq;
  logic [20:0]        comb_rsqrt;
  logic [16:0]        comb_recip_in;
  logic [21:0]        comb_recip_kr;
  logic [8:0]         comb_sig [0:7];

  always_comb begin
    logic [15:0] ai, av;
    ai             = 16'd0;
    av             = 16'd0;
    comb_max       = $signed(a_q[15:0]);
    comb_min       = $signed(a_q[15:0]);
    comb_absmax    = 16'd0;
    comb_sq_sum    = 34'd0;
    comb_dyn_scale = 16'd1;
    comb_m_new     = $signed(a_q[15:0]);
    comb_old_exp   = 16'd256;
    comb_exp_lane  = 128'd0;
    comb_l_scaled  = 32'd0;
    comb_l_new     = 32'd1;
    comb_mean_sq   = 32'd1;
    comb_rsqrt     = 21'd65536;

    for (int i = 0; i < 8; i++) begin
      ai = a_q[(i*16) +: 16];
      av = abs_s16(ai);
      if ($signed(ai) > comb_max) comb_max = $signed(ai);
      if ($signed(ai) < comb_min) comb_min = $signed(ai);
      if (av > comb_absmax) comb_absmax = av;
      comb_sq_sum = comb_sq_sum + (34'(av) * 34'(av));
      comb_sig[i] = pwl_sigmoid_q88(ai);
    end

    comb_dyn_scale  = calc_dyn_scale(comb_absmax, prec_q);
    comb_m_new      = (cont_mode_q && ($signed(softmax_max_o) > comb_max)) ? $signed(softmax_max_o) : comb_max;
    comb_old_exp    = pwl_exp_q88(sext16(softmax_max_o) - sext16(comb_m_new));
    old_sum_product = {16'd0, softmax_sum_o} * {32'd0, comb_old_exp};
    comb_l_scaled   = cont_mode_q ? 32'(old_sum_product >> 8) : 32'd0;
    comb_l_new      = comb_l_scaled;

    for (int i = 0; i < 8; i++) begin
      comb_exp_lane[(i*16) +: 16] = pwl_exp_q88(sext16(a_q[(i*16) +: 16]) - sext16(comb_m_new));
      comb_l_new                  = comb_l_new + {16'd0, comb_exp_lane[(i*16) +: 16]};
    end
    if (comb_l_new == 32'd0) comb_l_new = 32'd1;

    comb_mean_sq  = 32'(comb_sq_sum >> 3) + 32'd256;
    comb_rsqrt    = rms_gain_q16(comb_mean_sq);

    // Single shared scalar reciprocal input (SOFTMAX denominator vs QUANT_STAT scale)
    comb_recip_in = (op_q == mlu_pkg::OP_BANG_SOFTMAX) ?
                    ((comb_l_new > 32'd65536) ? 17'd65536 : comb_l_new[16:0]) :
                    {1'b0, comb_dyn_scale};
    comb_recip_kr = calc_recip_q16(comb_recip_in);
  end

  // ---------------------------------------------------------------------------
  // 4. Stage 2 Shared 16-Lane Multiplier Bank (Bank A: 8x 22b*18b, Bank B: 8x 21b*18b)
  //    Zero hardware dividers; all 13 BANG ops share these 16 multipliers.
  // ---------------------------------------------------------------------------
  logic signed [21:0] ma_a [0:7];
  logic signed [17:0] ma_b [0:7];
  logic signed [39:0] ma_p [0:7];

  logic signed [20:0] mb_a [0:7];
  logic signed [17:0] mb_b [0:7];
  logic signed [38:0] mb_p [0:7];

  logic [31:0]        s2_denom_safe;
  logic [15:0]        s2_sc_safe;
  logic [15:0]        s2_rq_mult, s2_q_mult, s2_d_mult;
  logic [4:0]         s2_rq_sh, s2_q_sh, s2_d_sh;
  logic               s2_rq_relu;
  logic signed [31:0] s2_acc_b [0:3];
  logic [15:0]        s2_abs_a [0:7];
  logic [8:0]         s2_sm_q0 [0:7];
  logic [7:0]         s2_qs_q0 [0:7];
  logic [127:0]       s2_vec_res;

  assign s2_denom_safe = (s1_l_new_q == 32'd0) ? 32'd1 : s1_l_new_q;
  assign s2_sc_safe    = (s1_dyn_scale_q == 16'd0) ? 16'd1 : s1_dyn_scale_q;
  assign s2_rq_mult    = (lut_q[15:0] == 16'd0) ? 16'd1 : lut_q[15:0];
  assign s2_rq_sh      = lut_q[20:16];
  assign s2_rq_relu    = lut_q[24];
  assign s2_q_mult     = (lut_q[15:0] == 16'd0) ? 16'd1 : lut_q[15:0];
  assign s2_q_sh       = lut_q[20:16];
  assign s2_d_mult     = (lut_q[15:0] == 16'd0) ? 16'd256 : lut_q[15:0];
  assign s2_d_sh       = lut_q[20:16];

  // Bank A Operand Mux & Execution (8x 22b x 18b signed)
  always_comb begin
    logic signed [31:0] ab;
    ab = 32'sd0;
    for (int i = 0; i < 4; i++) begin
      ab = $signed(a_q[(i*32) +: 32]) + $signed(b_q[(i*32) +: 32]);
      s2_acc_b[i] = (s2_rq_relu && (ab < 32'sd0)) ? 32'sd0 : ab;
    end
    for (int i = 0; i < 8; i++) begin
      s2_abs_a[i] = abs_s16(a_q[(i*16) +: 16]);
      ma_a[i]     = 22'sd0;
      ma_b[i]     = 18'sd0;
    end

    case (op_q)
      mlu_pkg::OP_BANG_VMUL: begin
        for (int i = 0; i < 8; i++) begin
          ma_a[i] = $signed({{6{a_q[i*16+15]}}, a_q[(i*16) +: 16]});
          ma_b[i] = $signed({{2{b_q[i*16+15]}}, b_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_SOFTMAX: begin
        for (int i = 0; i < 8; i++) begin
          ma_a[i] = $signed({5'd0, s1_exp_q[(i*16) +: 9], 8'd0});
          ma_b[i] = $signed({1'b0, s1_recip_r_q});
        end
      end
      mlu_pkg::OP_BANG_ROPE: begin
        for (int k = 0; k < 4; k++) begin
          ma_a[2*k]   = $signed({{6{a_q[2*k*16+15]}},     a_q[(2*k*16) +: 16]});
          ma_b[2*k]   = $signed({{2{lut_q[2*k*16+15]}},   lut_q[(2*k*16) +: 16]});
          ma_a[2*k+1] = $signed({{6{a_q[(2*k+1)*16+15]}}, a_q[((2*k+1)*16) +: 16]});
          ma_b[2*k+1] = $signed({{2{lut_q[(2*k+1)*16+15]}}, lut_q[((2*k+1)*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_RMSNORM: begin
        for (int i = 0; i < 8; i++) begin
          ma_a[i] = $signed({1'b0, s1_rsqrt_q});
          ma_b[i] = $signed({{2{a_q[i*16+15]}}, a_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_SWIGLU: begin
        for (int i = 0; i < 8; i++) begin
          ma_a[i] = $signed({{6{a_q[i*16+15]}}, a_q[(i*16) +: 16]});
          ma_b[i] = $signed({9'd0, s1_sig_q[i]});
        end
      end
      mlu_pkg::OP_BANG_QUANT_STAT: begin
        for (int i = 0; i < 8; i++) begin
          ma_a[i] = $signed({6'd0, s2_abs_a[i]});
          ma_b[i] = $signed({1'b0, s1_recip_r_q});
        end
      end
      mlu_pkg::OP_BANG_VREQUANT: begin
        for (int i = 0; i < 4; i++) begin
          ma_a[i]   = $signed({6'd0, s2_acc_b[i][15:0]});
          ma_b[i]   = $signed({2'b0, s2_rq_mult});
          ma_a[4+i] = $signed({{6{s2_acc_b[i][31]}}, s2_acc_b[i][31:16]});
          ma_b[4+i] = $signed({2'b0, s2_rq_mult});
        end
      end
      mlu_pkg::OP_BANG_VCONV_Q2I8: begin
        for (int i = 0; i < 8; i++) begin
          ma_a[i] = $signed({{6{a_q[i*16+15]}}, a_q[(i*16) +: 16]});
          ma_b[i] = $signed({2'b0, s2_q_mult});
        end
      end
      mlu_pkg::OP_BANG_VCONV_I82Q: begin
        for (int i = 0; i < 8; i++) begin
          ma_a[i] = $signed({{14{a_q[i*8+7]}}, a_q[(i*8) +: 8]});
          ma_b[i] = $signed({2'b0, s2_d_mult});
        end
      end
      default: ;
    endcase

    for (int i = 0; i < 8; i++) begin
      ma_p[i] = 40'(ma_a[i]) * 40'(ma_b[i]);
    end
  end

  // Bank B Operand Mux & Execution (8x 21b x 18b signed)
  always_comb begin
    logic [39:0] q_sh;
    q_sh = 40'd0;
    for (int i = 0; i < 8; i++) begin
      q_sh        = $unsigned(ma_p[i]) >> (6'd16 + {1'b0, s1_recip_k_q});
      s2_sm_q0[i] = (q_sh > 40'd256) ? 9'd256 : q_sh[8:0];
      s2_qs_q0[i] = (q_sh > 40'd128) ? 8'd128 : q_sh[7:0];
      mb_a[i]     = 21'sd0;
      mb_b[i]     = 18'sd0;
    end

    case (op_q)
      mlu_pkg::OP_BANG_SOFTMAX: begin
        for (int i = 0; i < 8; i++) begin
          mb_a[i] = $signed({12'd0, s2_sm_q0[i]});
          mb_b[i] = $signed({1'b0, s2_denom_safe[16:0]});
        end
      end
      mlu_pkg::OP_BANG_ROPE: begin
        for (int k = 0; k < 4; k++) begin
          mb_a[2*k]   = $signed({{5{a_q[2*k*16+15]}},     a_q[(2*k*16) +: 16]});
          mb_b[2*k]   = $signed({{2{lut_q[(2*k+1)*16+15]}}, lut_q[((2*k+1)*16) +: 16]});
          mb_a[2*k+1] = $signed({{5{a_q[(2*k+1)*16+15]}}, a_q[((2*k+1)*16) +: 16]});
          mb_b[2*k+1] = $signed({{2{lut_q[2*k*16+15]}},   lut_q[(2*k*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_RMSNORM: begin
        for (int i = 0; i < 8; i++) begin
          mb_a[i] = 21'(ma_p[i] >>> 16);
          mb_b[i] = $signed({{2{b_q[i*16+15]}}, b_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_SWIGLU: begin
        for (int i = 0; i < 8; i++) begin
          mb_a[i] = 21'(ma_p[i] >>> 8);
          mb_b[i] = $signed({{2{b_q[i*16+15]}}, b_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_QUANT_STAT: begin
        for (int i = 0; i < 8; i++) begin
          mb_a[i] = $signed({13'd0, s2_qs_q0[i]});
          mb_b[i] = $signed({2'b0, s2_sc_safe});
        end
      end
      default: ;
    endcase

    for (int i = 0; i < 8; i++) begin
      mb_p[i] = 39'(mb_a[i]) * 39'(mb_b[i]);
    end
  end

  // Stage 2 Output Formatting & Exact Remainder Correction
  always_comb begin
    logic [26:0]        num27, prod27, den27;
    logic [8:0]         q_fix;
    logic [24:0]        av25, sc25, prod25;
    logic [7:0]         q_mag;
    logic signed [15:0] q_signed;
    logic signed [31:0] xv, av, bv, prod32;
    logic signed [63:0] prod64, rnd64, sh64;
    logic signed [47:0] p48, r48, s48;
    num27 = 27'd0; prod27 = 27'd0; den27 = 27'd0; q_fix = 9'd0;
    av25 = 25'd0; sc25 = 25'd0; prod25 = 25'd0; q_mag = 8'd0; q_signed = 16'sd0;
    xv = 32'sd0; av = 32'sd0; bv = 32'sd0; prod32 = 32'sd0;
    prod64 = 64'sd0; rnd64 = 64'sd0; sh64 = 64'sd0;
    p48 = 48'sd0; r48 = 48'sd0; s48 = 48'sd0;
    s2_vec_res = 128'd0;
    unique case (op_q)
      mlu_pkg::OP_BANG_VADD: begin
        for (int i = 0; i < 8; i++)
          s2_vec_res[(i*16) +: 16] = sat_s16(sext16(a_q[(i*16) +: 16]) + sext16(b_q[(i*16) +: 16]));
      end
      mlu_pkg::OP_BANG_VMUL: begin
        for (int i = 0; i < 8; i++)
          s2_vec_res[(i*16) +: 16] = sat_s16(32'(ma_p[i] >>> 8));
      end
      mlu_pkg::OP_BANG_SOFTMAX: begin
        for (int i = 0; i < 8; i++) begin
          num27  = {10'd0, s1_exp_q[(i*16) +: 9], 8'd0};
          den27  = {10'd0, s2_denom_safe[16:0]};
          prod27 = mb_p[i][26:0];
          if (s2_denom_safe > 32'd65536) begin
            q_fix = 9'd0;
          end else if ((s2_denom_safe <= 32'd256) && ({7'd0, s1_exp_q[(i*16) +: 9]} >= s2_denom_safe[15:0])) begin
            q_fix = 9'd256;
          end else if (prod27 > num27) begin
            q_fix = s2_sm_q0[i] - 9'd1;
          end else if ((prod27 + den27) <= num27) begin
            q_fix = (s2_sm_q0[i] == 9'd256) ? 9'd256 : (s2_sm_q0[i] + 9'd1);
          end else begin
            q_fix = s2_sm_q0[i];
          end
          s2_vec_res[(i*16) +: 16] = {7'd0, q_fix};
        end
      end
      mlu_pkg::OP_BANG_ROPE: begin
        for (int k = 0; k < 4; k++) begin
          s2_vec_res[(2*k*16) +: 16]     = sat_s16(32'((ma_p[2*k] - ma_p[2*k+1]) >>> 8));
          s2_vec_res[((2*k+1)*16) +: 16] = sat_s16(32'((mb_p[2*k] + mb_p[2*k+1]) >>> 8));
        end
      end
      mlu_pkg::OP_BANG_RMSNORM: begin
        for (int i = 0; i < 8; i++)
          s2_vec_res[(i*16) +: 16] = sat_s16(32'(mb_p[i] >>> 8));
      end
      mlu_pkg::OP_BANG_SWIGLU: begin
        for (int i = 0; i < 8; i++)
          s2_vec_res[(i*16) +: 16] = sat_s16(32'(mb_p[i] >>> 8));
      end
      mlu_pkg::OP_BANG_QUANT_STAT: begin
        for (int i = 0; i < 8; i++) begin
          av25   = {9'd0, s2_abs_a[i]};
          sc25   = {9'd0, s2_sc_safe};
          prod25 = mb_p[i][24:0];
          if (av25 >= (sc25 << 7)) begin
            q_mag = 8'd128;
          end else if (prod25 > av25) begin
            q_mag = s2_qs_q0[i] - 8'd1;
          end else if ((prod25 + sc25) <= av25) begin
            q_mag = (s2_qs_q0[i] == 8'd128) ? 8'd128 : (s2_qs_q0[i] + 8'd1);
          end else begin
            q_mag = s2_qs_q0[i];
          end
          q_signed = a_q[i*16+15] ? -$signed({8'd0, q_mag}) : $signed({8'd0, q_mag});
          if (prec_q == mlu_pkg::PREC_INT4) begin
            s2_vec_res[(i*16) +: 16] = (q_signed > 16'sd7) ? 16'sd7 :
                                       ((q_signed < -16'sd8) ? -16'sd8 : q_signed);
          end else begin
            s2_vec_res[(i*16) +: 16] = (q_signed > 16'sd127) ? 16'sd127 :
                                       ((q_signed < -16'sd128) ? -16'sd128 : q_signed);
          end
        end
      end
      mlu_pkg::OP_BANG_VSUB: begin
        for (int i = 0; i < 8; i++)
          s2_vec_res[(i*16) +: 16] = sat_s16(sext16(a_q[(i*16) +: 16]) - sext16(b_q[(i*16) +: 16]));
      end
      mlu_pkg::OP_BANG_VRELU: begin
        for (int i = 0; i < 8; i++) begin
          xv = sext16(a_q[(i*16) +: 16]);
          s2_vec_res[(i*16) +: 16] = (xv < 32'sd0) ? 16'd0 : sat_s16(xv);
        end
      end
      mlu_pkg::OP_BANG_VMAX: begin
        for (int i = 0; i < 8; i++) begin
          av = sext16(a_q[(i*16) +: 16]);
          bv = sext16(b_q[(i*16) +: 16]);
          s2_vec_res[(i*16) +: 16] = (av >= bv) ? a_q[(i*16) +: 16] : b_q[(i*16) +: 16];
        end
      end
      mlu_pkg::OP_BANG_VREQUANT: begin
        for (int i = 0; i < 4; i++) begin
          prod64 = ($signed({{24{ma_p[4+i][39]}}, ma_p[4+i]}) <<< 16) +
                   $signed({{24{ma_p[i][39]}}, ma_p[i]});
          rnd64  = (s2_rq_sh > 5'd0) ? (prod64 + ($signed(64'd1) <<< (s2_rq_sh - 5'd1))) : prod64;
          sh64   = rnd64 >>> s2_rq_sh;
          if (sh64 > 64'sd32767)       s2_vec_res[(i*16) +: 16] = 16'h7FFF;
          else if (sh64 < -64'sd32768) s2_vec_res[(i*16) +: 16] = 16'h8000;
          else                         s2_vec_res[(i*16) +: 16] = sh64[15:0];
          if (sh64 > 64'sd127)         s2_vec_res[(64 + i*8) +: 8] = 8'h7F;
          else if (sh64 < -64'sd128)   s2_vec_res[(64 + i*8) +: 8] = 8'h80;
          else                         s2_vec_res[(64 + i*8) +: 8] = sh64[7:0];
          if (sh64 > 64'sd7)           s2_vec_res[(96 + i*4) +: 4] = 4'h7;
          else if (sh64 < -64'sd8)     s2_vec_res[(96 + i*4) +: 4] = 4'h8;
          else                         s2_vec_res[(96 + i*4) +: 4] = sh64[3:0];
        end
      end
      mlu_pkg::OP_BANG_VCONV_Q2I8: begin
        for (int i = 0; i < 8; i++) begin
          p48 = $signed({{8{ma_p[i][39]}}, ma_p[i]});
          r48 = (s2_q_sh > 5'd0) ? (p48 + ($signed(48'd1) <<< (s2_q_sh - 5'd1))) : p48;
          s48 = r48 >>> s2_q_sh;
          if (s48 > 48'sd127)        s2_vec_res[(i*8) +: 8] = 8'h7F;
          else if (s48 < -48'sd128)  s2_vec_res[(i*8) +: 8] = 8'h80;
          else                       s2_vec_res[(i*8) +: 8] = s48[7:0];
          if (s48 > 48'sd7)          s2_vec_res[(64 + i*4) +: 4] = 4'h7;
          else if (s48 < -48'sd8)    s2_vec_res[(64 + i*4) +: 4] = 4'h8;
          else                       s2_vec_res[(64 + i*4) +: 4] = s48[3:0];
        end
      end
      mlu_pkg::OP_BANG_VCONV_I82Q: begin
        for (int i = 0; i < 8; i++) begin
          prod32 = 32'(ma_p[i] >>> s2_d_sh);
          s2_vec_res[(i*16) +: 16] = sat_s16(prod32);
        end
      end
      default: s2_vec_res = a_q;
    endcase
  end

  // ---------------------------------------------------------------------------
  // 5. Sequential Pipeline Control & Output Register Stage (2-Cycle Legacy)
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q         <= VFU_IDLE;
      op_q            <= mlu_pkg::OP_NOP;
      prec_q          <= mlu_pkg::PREC_FP16;
      tag_q           <= 8'd0;
      cont_mode_q     <= 1'b0;
      a_q             <= '0;
      b_q             <= '0;
      lut_q           <= '0;
      s1_max_q        <= $signed(16'd0);
      s1_min_q        <= $signed(16'd0);
      s1_absmax_q     <= 16'd0;
      s1_dyn_scale_q  <= 16'd1;
      s1_m_new_q      <= $signed(16'h8000);
      s1_l_new_q      <= 32'd0;
      s1_exp_q        <= '0;
      s1_rsqrt_q      <= 21'd65536;
      s1_recip_r_q    <= 17'd65536;
      s1_recip_k_q    <= 5'd0;
      for (int i = 0; i < 8; i++) s1_sig_q[i] <= 9'd0;
      vec_out_o       <= 128'd0;
      vec_out_valid_o <= 1'b0;
      softmax_sum_o   <= 32'd0;
      softmax_max_o   <= 16'h8000;
      absmax_o        <= 16'd0;
      min_val_o       <= 16'd0;
      max_val_o       <= 16'd0;
      dyn_scale_o     <= 16'd1;
      done_valid_o    <= 1'b0;
      done_tag_o      <= 8'd0;
    end else begin
      vec_out_valid_o <= 1'b0;
      done_valid_o    <= 1'b0;

      unique case (state_q)
        VFU_IDLE: begin
          if (cmd_valid_i && cmd_ready_o) begin
            op_q        <= dec_cmd.opcode;
            prec_q      <= dec_cmd.prec;
            tag_q       <= dec_cmd.tag_id;
            cont_mode_q <= dec_cmd.src1_or_strd[0];
            a_q         <= vec_a_i;
            b_q         <= vec_b_i;
            lut_q       <= cos_sin_lut_i;
            state_q     <= VFU_S1;
          end
        end

        VFU_S1: begin
          s1_max_q       <= comb_max;
          s1_min_q       <= comb_min;
          s1_absmax_q    <= comb_absmax;
          s1_dyn_scale_q <= comb_dyn_scale;
          s1_m_new_q     <= comb_m_new;
          s1_l_new_q     <= comb_l_new;
          s1_exp_q       <= comb_exp_lane;
          s1_rsqrt_q     <= comb_rsqrt;
          s1_recip_k_q   <= comb_recip_kr[21:17];
          s1_recip_r_q   <= comb_recip_kr[16:0];
          for (int i = 0; i < 8; i++) s1_sig_q[i] <= comb_sig[i];
          state_q        <= VFU_S2;
        end

        VFU_S2: begin
          vec_out_o       <= s2_vec_res;
          vec_out_valid_o <= 1'b1;
          done_valid_o    <= 1'b1;
          done_tag_o      <= tag_q;

          if (op_q == mlu_pkg::OP_BANG_SOFTMAX) begin
            softmax_max_o <= s1_m_new_q;
            softmax_sum_o <= s1_l_new_q;
          end

          if (op_q == mlu_pkg::OP_BANG_QUANT_STAT) begin
            absmax_o    <= s1_absmax_q;
            min_val_o   <= s1_min_q;
            max_val_o   <= s1_max_q;
            dyn_scale_o <= s1_dyn_scale_q;
          end

          state_q <= VFU_IDLE;
        end

        default: state_q <= VFU_IDLE;
      endcase
    end
  end

  logic _unused_s1_exp_hi;
  always_comb begin
    _unused_s1_exp_hi = 1'b0;
    for (int i = 0; i < 8; i++) begin
      _unused_s1_exp_hi = _unused_s1_exp_hi ^ (^s1_exp_q[(i*16+9) +: 7]);
    end
  end

  wire _unused_legacy_bits = &{1'b0, _unused_s1_exp_hi, old_sum_product[47:40], old_sum_product[7:0]};

  end else begin : gen_deep_7cycle
  // ===========================================================================
  // Commercial 7-Stage Balanced GHz Deep Pipeline (DEEP_PIPE = 1)
  //   S1A: Balanced max/min/absmax trees, 8x sq, 8x pwl_sigmoid, 4x acc_b
  //   S1B: calc_dyn_scale, 8x pwl_exp, sq_sum tree + rms_norm_prep
  //   S1C: old_sum_product + exp_sum tree (l_new), rms_rom_interp (rsqrt)
  //   S1D: Shared 64-entry PWL scalar reciprocal (calc_recip_q16)
  //   S2A: Shared Bank A (8x 22b*18b signed multiplier array)
  //   S2B: Quotient shift + Shared Bank B (8x 21b*18b signed multiplier array)
  //   S2C: Remainder correction, 64b requant shift/round, saturate & commit
  // ===========================================================================
  typedef enum logic [2:0] {
    D_IDLE = 3'd0,
    D_S1A  = 3'd1,
    D_S1B  = 3'd2,
    D_S1C  = 3'd3,
    D_S1D  = 3'd4,
    D_S2A  = 3'd5,
    D_S2B  = 3'd6,
    D_S2C  = 3'd7
  } d_state_e;

  d_state_e             d_state_q;
  mlu_pkg::mlu_opcode_e d_op_q;
  mlu_pkg::mlu_prec_e   d_prec_q;
  logic [7:0]           d_tag_q;
  logic                 d_cont_q;
  logic [127:0]         d_a_q, d_b_q, d_lut_q;

  // Stage S1A registers
  logic signed [15:0]   s1a_max_q, s1a_min_q;
  logic [15:0]          s1a_absmax_q;
  logic [15:0]          s1a_abs_a_q [0:7];
  logic [31:0]          s1a_sq_q    [0:7];
  logic [8:0]           s1a_sig_q   [0:7];
  logic signed [31:0]   s1a_acc_b_q [0:3];

  // Stage S1B registers
  logic [15:0]          s1b_dyn_scale_q;
  logic signed [15:0]   s1b_m_new_q;
  logic [8:0]           s1b_old_exp_q;
  logic [8:0]           s1b_exp_q   [0:7];
  logic signed [4:0]    s1b_rms_he_q;
  logic [5:0]           s1b_rms_iv_q;
  logic [11:0]          s1b_rms_fr_q;

  // Stage S1C registers
  logic [31:0]          s1c_l_new_q;
  logic [20:0]          s1c_rsqrt_q;

  // Stage S1D registers
  logic [4:0]           s1d_recip_k_q;
  logic [16:0]          s1d_recip_r_q;

  // Stage S2A & S2B registers
  logic signed [39:0]   s2a_ma_p_q  [0:7];
  logic signed [38:0]   s2b_mb_p_q  [0:7];
  logic [8:0]           s2b_sm_q0_q [0:7];
  logic [7:0]           s2b_qs_q0_q [0:7];

  assign cmd_ready_o = (d_state_q == D_IDLE);
  assign vfu_busy_o  = (d_state_q != D_IDLE);

  // --- S1A Combinational: Balanced 3-level trees, 8x squares, sigmoid, acc_b ---
  logic signed [15:0] c1a_max, c1a_min;
  logic [15:0]        c1a_absmax;
  logic [15:0]        c1a_abs_a [0:7];
  logic [31:0]        c1a_sq    [0:7];
  logic [8:0]         c1a_sig   [0:7];
  logic signed [31:0] c1a_acc_b [0:3];

  always_comb begin
    logic signed [15:0] mx1 [0:3], mx2 [0:1];
    logic signed [15:0] mn1 [0:3], mn2 [0:1];
    logic [15:0]        am1 [0:3], am2 [0:1];
    logic signed [31:0] ab;
    logic               rq_relu;
    rq_relu = d_lut_q[24];
    ab      = 32'sd0;
    for (int i = 0; i < 8; i++) begin
      c1a_abs_a[i] = abs_s16(d_a_q[(i*16) +: 16]);
      c1a_sq[i]    = 32'(c1a_abs_a[i]) * 32'(c1a_abs_a[i]);
      c1a_sig[i]   = pwl_sigmoid_q88(d_a_q[(i*16) +: 16]);
    end
    for (int i = 0; i < 4; i++) begin
      mx1[i] = ($signed(d_a_q[(2*i*16) +: 16]) > $signed(d_a_q[((2*i+1)*16) +: 16])) ?
               $signed(d_a_q[(2*i*16) +: 16]) : $signed(d_a_q[((2*i+1)*16) +: 16]);
      mn1[i] = ($signed(d_a_q[(2*i*16) +: 16]) < $signed(d_a_q[((2*i+1)*16) +: 16])) ?
               $signed(d_a_q[(2*i*16) +: 16]) : $signed(d_a_q[((2*i+1)*16) +: 16]);
      am1[i] = (c1a_abs_a[2*i] > c1a_abs_a[2*i+1]) ? c1a_abs_a[2*i] : c1a_abs_a[2*i+1];
      ab     = $signed(d_a_q[(i*32) +: 32]) + $signed(d_b_q[(i*32) +: 32]);
      c1a_acc_b[i] = (rq_relu && (ab < 32'sd0)) ? 32'sd0 : ab;
    end
    for (int i = 0; i < 2; i++) begin
      mx2[i] = (mx1[2*i] > mx1[2*i+1]) ? mx1[2*i] : mx1[2*i+1];
      mn2[i] = (mn1[2*i] < mn1[2*i+1]) ? mn1[2*i] : mn1[2*i+1];
      am2[i] = (am1[2*i] > am1[2*i+1]) ? am1[2*i] : am1[2*i+1];
    end
    c1a_max    = (mx2[0] > mx2[1]) ? mx2[0] : mx2[1];
    c1a_min    = (mn2[0] < mn2[1]) ? mn2[0] : mn2[1];
    c1a_absmax = (am2[0] > am2[1]) ? am2[0] : am2[1];
  end

  // --- S1B Combinational: dyn_scale, m_new + 8x pwl_exp, sq_sum + rms_norm_prep ---
  logic [15:0]        c1b_dyn_scale;
  logic signed [15:0] c1b_m_new;
  logic [8:0]         c1b_old_exp;
  logic [8:0]         c1b_exp   [0:7];
  logic [22:0]        c1b_rms_prep;
  logic               c1b_exp_hi_unused;

  always_comb begin
    logic [33:0] sq_l1 [0:3], sq_l2 [0:1], sq_sum;
    logic [31:0] mean_sq;
    logic [15:0] exp_tmp;
    c1b_exp_hi_unused = 1'b0;
    c1b_dyn_scale = calc_dyn_scale(s1a_absmax_q, d_prec_q);
    c1b_m_new     = (d_cont_q && ($signed(softmax_max_o) > s1a_max_q)) ?
                    $signed(softmax_max_o) : s1a_max_q;
    exp_tmp           = pwl_exp_q88(sext16(softmax_max_o) - sext16(c1b_m_new));
    c1b_old_exp       = exp_tmp[8:0];
    c1b_exp_hi_unused = ^exp_tmp[15:9];
    for (int i = 0; i < 8; i++) begin
      exp_tmp           = pwl_exp_q88(sext16(d_a_q[(i*16) +: 16]) - sext16(c1b_m_new));
      c1b_exp[i]        = exp_tmp[8:0];
      c1b_exp_hi_unused = c1b_exp_hi_unused ^ (^exp_tmp[15:9]);
    end
    for (int i = 0; i < 4; i++) sq_l1[i] = {2'd0, s1a_sq_q[2*i]} + {2'd0, s1a_sq_q[2*i+1]};
    sq_l2[0]     = sq_l1[0] + sq_l1[1];
    sq_l2[1]     = sq_l1[2] + sq_l1[3];
    sq_sum       = sq_l2[0] + sq_l2[1];
    mean_sq      = 32'(sq_sum >> 3) + 32'd256;
    c1b_rms_prep = rms_norm_prep(mean_sq);
  end

  // --- S1C Combinational: old_sum_product + balanced exp_sum, rms_rom_interp ---
  logic [40:0] c1c_old_prod;
  logic [31:0] c1c_l_new;
  logic [20:0] c1c_rsqrt;

  always_comb begin
    logic [11:0] e_l1 [0:3], e_l2 [0:1], e_sum;
    logic [31:0] l_scaled, l_raw;
    c1c_old_prod = {9'd0, softmax_sum_o} * {32'd0, s1b_old_exp_q};
    l_scaled     = d_cont_q ? 32'(c1c_old_prod >> 8) : 32'd0;
    for (int i = 0; i < 4; i++) e_l1[i] = {3'd0, s1b_exp_q[2*i]} + {3'd0, s1b_exp_q[2*i+1]};
    e_l2[0]      = e_l1[0] + e_l1[1];
    e_l2[1]      = e_l1[2] + e_l1[3];
    e_sum        = e_l2[0] + e_l2[1];
    l_raw        = l_scaled + {20'd0, e_sum};
    c1c_l_new    = (l_raw == 32'd0) ? 32'd1 : l_raw;
    c1c_rsqrt    = rms_rom_interp(s1b_rms_he_q, s1b_rms_iv_q, s1b_rms_fr_q);
  end

  // --- S1D Combinational: Shared Scalar 64-Entry PWL Reciprocal ---
  logic [16:0] c1d_recip_in;
  logic [21:0] c1d_recip_kr;
  always_comb begin
    c1d_recip_in = (d_op_q == mlu_pkg::OP_BANG_SOFTMAX) ?
                   ((s1c_l_new_q > 32'd65536) ? 17'd65536 : s1c_l_new_q[16:0]) :
                   {1'b0, s1b_dyn_scale_q};
    c1d_recip_kr = calc_recip_q16(c1d_recip_in);
  end

  // --- S2A Combinational: Shared Bank A (8x 22b*18b signed multiplier bank) ---
  logic signed [21:0] d_ma_a [0:7];
  logic signed [17:0] d_ma_b [0:7];
  logic signed [39:0] d_ma_p [0:7];
  logic [15:0]        d_rq_mult, d_q_mult, d_d_mult;
  logic [4:0]         d_rq_sh, d_q_sh, d_d_sh;
  logic [31:0]        d_denom_safe;
  logic [15:0]        d_sc_safe;

  assign d_denom_safe = (s1c_l_new_q == 32'd0) ? 32'd1 : s1c_l_new_q;
  assign d_sc_safe    = (s1b_dyn_scale_q == 16'd0) ? 16'd1 : s1b_dyn_scale_q;
  assign d_rq_mult    = (d_lut_q[15:0] == 16'd0) ? 16'd1 : d_lut_q[15:0];
  assign d_rq_sh      = d_lut_q[20:16];
  assign d_q_mult     = (d_lut_q[15:0] == 16'd0) ? 16'd1 : d_lut_q[15:0];
  assign d_q_sh       = d_lut_q[20:16];
  assign d_d_mult     = (d_lut_q[15:0] == 16'd0) ? 16'd256 : d_lut_q[15:0];
  assign d_d_sh       = d_lut_q[20:16];

  always_comb begin
    for (int i = 0; i < 8; i++) begin
      d_ma_a[i] = 22'sd0;
      d_ma_b[i] = 18'sd0;
    end
    case (d_op_q)
      mlu_pkg::OP_BANG_VMUL: begin
        for (int i = 0; i < 8; i++) begin
          d_ma_a[i] = $signed({{6{d_a_q[i*16+15]}}, d_a_q[(i*16) +: 16]});
          d_ma_b[i] = $signed({{2{d_b_q[i*16+15]}}, d_b_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_SOFTMAX: begin
        for (int i = 0; i < 8; i++) begin
          d_ma_a[i] = $signed({5'd0, s1b_exp_q[i], 8'd0});
          d_ma_b[i] = $signed({1'b0, s1d_recip_r_q});
        end
      end
      mlu_pkg::OP_BANG_ROPE: begin
        for (int k = 0; k < 4; k++) begin
          d_ma_a[2*k]   = $signed({{6{d_a_q[2*k*16+15]}},       d_a_q[(2*k*16) +: 16]});
          d_ma_b[2*k]   = $signed({{2{d_lut_q[2*k*16+15]}},     d_lut_q[(2*k*16) +: 16]});
          d_ma_a[2*k+1] = $signed({{6{d_a_q[(2*k+1)*16+15]}},   d_a_q[((2*k+1)*16) +: 16]});
          d_ma_b[2*k+1] = $signed({{2{d_lut_q[(2*k+1)*16+15]}}, d_lut_q[((2*k+1)*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_RMSNORM: begin
        for (int i = 0; i < 8; i++) begin
          d_ma_a[i] = $signed({1'b0, s1c_rsqrt_q});
          d_ma_b[i] = $signed({{2{d_a_q[i*16+15]}}, d_a_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_SWIGLU: begin
        for (int i = 0; i < 8; i++) begin
          d_ma_a[i] = $signed({{6{d_a_q[i*16+15]}}, d_a_q[(i*16) +: 16]});
          d_ma_b[i] = $signed({9'd0, s1a_sig_q[i]});
        end
      end
      mlu_pkg::OP_BANG_QUANT_STAT: begin
        for (int i = 0; i < 8; i++) begin
          d_ma_a[i] = $signed({6'd0, s1a_abs_a_q[i]});
          d_ma_b[i] = $signed({1'b0, s1d_recip_r_q});
        end
      end
      mlu_pkg::OP_BANG_VREQUANT: begin
        for (int i = 0; i < 4; i++) begin
          d_ma_a[i]   = $signed({6'd0, s1a_acc_b_q[i][15:0]});
          d_ma_b[i]   = $signed({2'b0, d_rq_mult});
          d_ma_a[4+i] = $signed({{6{s1a_acc_b_q[i][31]}}, s1a_acc_b_q[i][31:16]});
          d_ma_b[4+i] = $signed({2'b0, d_rq_mult});
        end
      end
      mlu_pkg::OP_BANG_VCONV_Q2I8: begin
        for (int i = 0; i < 8; i++) begin
          d_ma_a[i] = $signed({{6{d_a_q[i*16+15]}}, d_a_q[(i*16) +: 16]});
          d_ma_b[i] = $signed({2'b0, d_q_mult});
        end
      end
      mlu_pkg::OP_BANG_VCONV_I82Q: begin
        for (int i = 0; i < 8; i++) begin
          d_ma_a[i] = $signed({{14{d_a_q[i*8+7]}}, d_a_q[(i*8) +: 8]});
          d_ma_b[i] = $signed({2'b0, d_d_mult});
        end
      end
      default: ;
    endcase
    for (int i = 0; i < 8; i++) d_ma_p[i] = 40'(d_ma_a[i]) * 40'(d_ma_b[i]);
  end

  // --- S2B Combinational: Quotient Shift + Shared Bank B (8x 21b*18b mult) ---
  logic signed [20:0] d_mb_a [0:7];
  logic signed [17:0] d_mb_b [0:7];
  logic signed [38:0] d_mb_p [0:7];
  logic [8:0]         d_sm_q0 [0:7];
  logic [7:0]         d_qs_q0 [0:7];

  always_comb begin
    logic [39:0] q_sh;
    q_sh = 40'd0;
    for (int i = 0; i < 8; i++) begin
      q_sh       = $unsigned(s2a_ma_p_q[i]) >> (6'd16 + {1'b0, s1d_recip_k_q});
      d_sm_q0[i] = (q_sh > 40'd256) ? 9'd256 : q_sh[8:0];
      d_qs_q0[i] = (q_sh > 40'd128) ? 8'd128 : q_sh[7:0];
      d_mb_a[i]  = 21'sd0;
      d_mb_b[i]  = 18'sd0;
    end
    case (d_op_q)
      mlu_pkg::OP_BANG_SOFTMAX: begin
        for (int i = 0; i < 8; i++) begin
          d_mb_a[i] = $signed({12'd0, d_sm_q0[i]});
          d_mb_b[i] = $signed({1'b0, d_denom_safe[16:0]});
        end
      end
      mlu_pkg::OP_BANG_ROPE: begin
        for (int k = 0; k < 4; k++) begin
          d_mb_a[2*k]   = $signed({{5{d_a_q[2*k*16+15]}},       d_a_q[(2*k*16) +: 16]});
          d_mb_b[2*k]   = $signed({{2{d_lut_q[(2*k+1)*16+15]}}, d_lut_q[((2*k+1)*16) +: 16]});
          d_mb_a[2*k+1] = $signed({{5{d_a_q[(2*k+1)*16+15]}},   d_a_q[((2*k+1)*16) +: 16]});
          d_mb_b[2*k+1] = $signed({{2{d_lut_q[2*k*16+15]}},     d_lut_q[(2*k*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_RMSNORM: begin
        for (int i = 0; i < 8; i++) begin
          d_mb_a[i] = 21'(s2a_ma_p_q[i] >>> 16);
          d_mb_b[i] = $signed({{2{d_b_q[i*16+15]}}, d_b_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_SWIGLU: begin
        for (int i = 0; i < 8; i++) begin
          d_mb_a[i] = 21'(s2a_ma_p_q[i] >>> 8);
          d_mb_b[i] = $signed({{2{d_b_q[i*16+15]}}, d_b_q[(i*16) +: 16]});
        end
      end
      mlu_pkg::OP_BANG_QUANT_STAT: begin
        for (int i = 0; i < 8; i++) begin
          d_mb_a[i] = $signed({13'd0, d_qs_q0[i]});
          d_mb_b[i] = $signed({2'b0, d_sc_safe});
        end
      end
      default: ;
    endcase
    for (int i = 0; i < 8; i++) d_mb_p[i] = 39'(d_mb_a[i]) * 39'(d_mb_b[i]);
  end

  // --- S2C Combinational: Exact Remainder Correction, Requant & Saturation ---
  logic [127:0] d_vec_res;
  always_comb begin
    logic [26:0]        num27, prod27, den27;
    logic [8:0]         q_fix;
    logic [24:0]        av25, sc25, prod25;
    logic [7:0]         q_mag;
    logic signed [15:0] q_signed;
    logic signed [31:0] xv, av, bv, prod32;
    logic signed [63:0] prod64, rnd64, sh64;
    logic signed [47:0] p48, r48, s48;
    num27 = 27'd0; prod27 = 27'd0; den27 = 27'd0; q_fix = 9'd0;
    av25 = 25'd0; sc25 = 25'd0; prod25 = 25'd0; q_mag = 8'd0; q_signed = 16'sd0;
    xv = 32'sd0; av = 32'sd0; bv = 32'sd0; prod32 = 32'sd0;
    prod64 = 64'sd0; rnd64 = 64'sd0; sh64 = 64'sd0;
    p48 = 48'sd0; r48 = 48'sd0; s48 = 48'sd0;
    d_vec_res = 128'd0;
    unique case (d_op_q)
      mlu_pkg::OP_BANG_VADD: begin
        for (int i = 0; i < 8; i++)
          d_vec_res[(i*16) +: 16] = sat_s16(sext16(d_a_q[(i*16) +: 16]) + sext16(d_b_q[(i*16) +: 16]));
      end
      mlu_pkg::OP_BANG_VMUL: begin
        for (int i = 0; i < 8; i++)
          d_vec_res[(i*16) +: 16] = sat_s16(32'(s2a_ma_p_q[i] >>> 8));
      end
      mlu_pkg::OP_BANG_SOFTMAX: begin
        for (int i = 0; i < 8; i++) begin
          num27  = {10'd0, s1b_exp_q[i], 8'd0};
          den27  = {10'd0, d_denom_safe[16:0]};
          prod27 = s2b_mb_p_q[i][26:0];
          if (d_denom_safe > 32'd65536) begin
            q_fix = 9'd0;
          end else if ((d_denom_safe <= 32'd256) && ({7'd0, s1b_exp_q[i]} >= d_denom_safe[15:0])) begin
            q_fix = 9'd256;
          end else if (prod27 > num27) begin
            q_fix = s2b_sm_q0_q[i] - 9'd1;
          end else if ((prod27 + den27) <= num27) begin
            q_fix = (s2b_sm_q0_q[i] == 9'd256) ? 9'd256 : (s2b_sm_q0_q[i] + 9'd1);
          end else begin
            q_fix = s2b_sm_q0_q[i];
          end
          d_vec_res[(i*16) +: 16] = {7'd0, q_fix};
        end
      end
      mlu_pkg::OP_BANG_ROPE: begin
        for (int k = 0; k < 4; k++) begin
          d_vec_res[(2*k*16) +: 16]     = sat_s16(32'((s2a_ma_p_q[2*k] - s2a_ma_p_q[2*k+1]) >>> 8));
          d_vec_res[((2*k+1)*16) +: 16] = sat_s16(32'((s2b_mb_p_q[2*k] + s2b_mb_p_q[2*k+1]) >>> 8));
        end
      end
      mlu_pkg::OP_BANG_RMSNORM, mlu_pkg::OP_BANG_SWIGLU: begin
        for (int i = 0; i < 8; i++)
          d_vec_res[(i*16) +: 16] = sat_s16(32'(s2b_mb_p_q[i] >>> 8));
      end
      mlu_pkg::OP_BANG_QUANT_STAT: begin
        for (int i = 0; i < 8; i++) begin
          av25   = {9'd0, s1a_abs_a_q[i]};
          sc25   = {9'd0, d_sc_safe};
          prod25 = s2b_mb_p_q[i][24:0];
          if (av25 >= (sc25 << 7)) begin
            q_mag = 8'd128;
          end else if (prod25 > av25) begin
            q_mag = s2b_qs_q0_q[i] - 8'd1;
          end else if ((prod25 + sc25) <= av25) begin
            q_mag = (s2b_qs_q0_q[i] == 8'd128) ? 8'd128 : (s2b_qs_q0_q[i] + 8'd1);
          end else begin
            q_mag = s2b_qs_q0_q[i];
          end
          q_signed = d_a_q[i*16+15] ? -$signed({8'd0, q_mag}) : $signed({8'd0, q_mag});
          if (d_prec_q == mlu_pkg::PREC_INT4) begin
            d_vec_res[(i*16) +: 16] = (q_signed > 16'sd7) ? 16'sd7 :
                                      ((q_signed < -16'sd8) ? -16'sd8 : q_signed);
          end else begin
            d_vec_res[(i*16) +: 16] = (q_signed > 16'sd127) ? 16'sd127 :
                                      ((q_signed < -16'sd128) ? -16'sd128 : q_signed);
          end
        end
      end
      mlu_pkg::OP_BANG_VSUB: begin
        for (int i = 0; i < 8; i++)
          d_vec_res[(i*16) +: 16] = sat_s16(sext16(d_a_q[(i*16) +: 16]) - sext16(d_b_q[(i*16) +: 16]));
      end
      mlu_pkg::OP_BANG_VRELU: begin
        for (int i = 0; i < 8; i++) begin
          xv = sext16(d_a_q[(i*16) +: 16]);
          d_vec_res[(i*16) +: 16] = (xv < 32'sd0) ? 16'd0 : sat_s16(xv);
        end
      end
      mlu_pkg::OP_BANG_VMAX: begin
        for (int i = 0; i < 8; i++) begin
          av = sext16(d_a_q[(i*16) +: 16]);
          bv = sext16(d_b_q[(i*16) +: 16]);
          d_vec_res[(i*16) +: 16] = (av >= bv) ? d_a_q[(i*16) +: 16] : d_b_q[(i*16) +: 16];
        end
      end
      mlu_pkg::OP_BANG_VREQUANT: begin
        for (int i = 0; i < 4; i++) begin
          prod64 = ($signed({{24{s2a_ma_p_q[4+i][39]}}, s2a_ma_p_q[4+i]}) <<< 16) +
                   $signed({{24{s2a_ma_p_q[i][39]}}, s2a_ma_p_q[i]});
          rnd64  = (d_rq_sh > 5'd0) ? (prod64 + ($signed(64'd1) <<< (d_rq_sh - 5'd1))) : prod64;
          sh64   = rnd64 >>> d_rq_sh;
          if (sh64 > 64'sd32767)       d_vec_res[(i*16) +: 16] = 16'h7FFF;
          else if (sh64 < -64'sd32768) d_vec_res[(i*16) +: 16] = 16'h8000;
          else                         d_vec_res[(i*16) +: 16] = sh64[15:0];
          if (sh64 > 64'sd127)         d_vec_res[(64 + i*8) +: 8] = 8'h7F;
          else if (sh64 < -64'sd128)   d_vec_res[(64 + i*8) +: 8] = 8'h80;
          else                         d_vec_res[(64 + i*8) +: 8] = sh64[7:0];
          if (sh64 > 64'sd7)           d_vec_res[(96 + i*4) +: 4] = 4'h7;
          else if (sh64 < -64'sd8)     d_vec_res[(96 + i*4) +: 4] = 4'h8;
          else                         d_vec_res[(96 + i*4) +: 4] = sh64[3:0];
        end
      end
      mlu_pkg::OP_BANG_VCONV_Q2I8: begin
        for (int i = 0; i < 8; i++) begin
          p48 = $signed({{8{s2a_ma_p_q[i][39]}}, s2a_ma_p_q[i]});
          r48 = (d_q_sh > 5'd0) ? (p48 + ($signed(48'd1) <<< (d_q_sh - 5'd1))) : p48;
          s48 = r48 >>> d_q_sh;
          if (s48 > 48'sd127)        d_vec_res[(i*8) +: 8] = 8'h7F;
          else if (s48 < -48'sd128)  d_vec_res[(i*8) +: 8] = 8'h80;
          else                       d_vec_res[(i*8) +: 8] = s48[7:0];
          if (s48 > 48'sd7)          d_vec_res[(64 + i*4) +: 4] = 4'h7;
          else if (s48 < -48'sd8)    d_vec_res[(64 + i*4) +: 4] = 4'h8;
          else                       d_vec_res[(64 + i*4) +: 4] = s48[3:0];
        end
      end
      mlu_pkg::OP_BANG_VCONV_I82Q: begin
        for (int i = 0; i < 8; i++) begin
          prod32 = 32'(s2a_ma_p_q[i] >>> d_d_sh);
          d_vec_res[(i*16) +: 16] = sat_s16(prod32);
        end
      end
      default: d_vec_res = d_a_q;
    endcase
  end

  // --- 7-Stage Sequential Pipeline FSM ---
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      d_state_q       <= D_IDLE;
      d_op_q          <= mlu_pkg::OP_NOP;
      d_prec_q        <= mlu_pkg::PREC_FP16;
      d_tag_q         <= 8'd0;
      d_cont_q        <= 1'b0;
      d_a_q           <= '0;
      d_b_q           <= '0;
      d_lut_q         <= '0;
      s1a_max_q       <= 16'sd0;
      s1a_min_q       <= 16'sd0;
      s1a_absmax_q    <= 16'd0;
      for (int i = 0; i < 8; i++) begin
        s1a_abs_a_q[i] <= 16'd0;
        s1a_sq_q[i]    <= 32'd0;
        s1a_sig_q[i]   <= 9'd0;
        s1b_exp_q[i]   <= 9'd0;
        s2a_ma_p_q[i]  <= 40'sd0;
        s2b_mb_p_q[i]  <= 39'sd0;
        s2b_sm_q0_q[i] <= 9'd0;
        s2b_qs_q0_q[i] <= 8'd0;
      end
      for (int i = 0; i < 4; i++) s1a_acc_b_q[i] <= 32'sd0;
      s1b_dyn_scale_q <= 16'd1;
      s1b_m_new_q     <= $signed(16'h8000);
      s1b_old_exp_q   <= 9'd256;
      s1b_rms_he_q    <= 5'sd0;
      s1b_rms_iv_q    <= 6'd0;
      s1b_rms_fr_q    <= 12'd0;
      s1c_l_new_q     <= 32'd1;
      s1c_rsqrt_q     <= 21'd65536;
      s1d_recip_k_q   <= 5'd0;
      s1d_recip_r_q   <= 17'd65536;
      vec_out_o       <= 128'd0;
      vec_out_valid_o <= 1'b0;
      softmax_sum_o   <= 32'd0;
      softmax_max_o   <= 16'h8000;
      absmax_o        <= 16'd0;
      min_val_o       <= 16'd0;
      max_val_o       <= 16'd0;
      dyn_scale_o     <= 16'd1;
      done_valid_o    <= 1'b0;
      done_tag_o      <= 8'd0;
    end else begin
      vec_out_valid_o <= 1'b0;
      done_valid_o    <= 1'b0;

      unique case (d_state_q)
        D_IDLE: begin
          if (cmd_valid_i && cmd_ready_o) begin
            d_op_q    <= dec_cmd.opcode;
            d_prec_q  <= dec_cmd.prec;
            d_tag_q   <= dec_cmd.tag_id;
            d_cont_q  <= dec_cmd.src1_or_strd[0];
            d_a_q     <= vec_a_i;
            d_b_q     <= vec_b_i;
            d_lut_q   <= cos_sin_lut_i;
            d_state_q <= D_S1A;
          end
        end

        D_S1A: begin
          s1a_max_q    <= c1a_max;
          s1a_min_q    <= c1a_min;
          s1a_absmax_q <= c1a_absmax;
          for (int i = 0; i < 8; i++) begin
            s1a_abs_a_q[i] <= c1a_abs_a[i];
            s1a_sq_q[i]    <= c1a_sq[i];
            s1a_sig_q[i]   <= c1a_sig[i];
          end
          for (int i = 0; i < 4; i++) s1a_acc_b_q[i] <= c1a_acc_b[i];
          d_state_q <= D_S1B;
        end

        D_S1B: begin
          s1b_dyn_scale_q <= c1b_dyn_scale;
          s1b_m_new_q     <= c1b_m_new;
          s1b_old_exp_q   <= c1b_old_exp;
          for (int i = 0; i < 8; i++) s1b_exp_q[i] <= c1b_exp[i];
          s1b_rms_he_q    <= $signed(c1b_rms_prep[22:18]);
          s1b_rms_iv_q    <= c1b_rms_prep[17:12];
          s1b_rms_fr_q    <= c1b_rms_prep[11:0];
          d_state_q       <= D_S1C;
        end

        D_S1C: begin
          s1c_l_new_q <= c1c_l_new;
          s1c_rsqrt_q <= c1c_rsqrt;
          d_state_q   <= D_S1D;
        end

        D_S1D: begin
          s1d_recip_k_q <= c1d_recip_kr[21:17];
          s1d_recip_r_q <= c1d_recip_kr[16:0];
          d_state_q     <= D_S2A;
        end

        D_S2A: begin
          for (int i = 0; i < 8; i++) s2a_ma_p_q[i] <= d_ma_p[i];
          d_state_q <= D_S2B;
        end

        D_S2B: begin
          for (int i = 0; i < 8; i++) begin
            s2b_mb_p_q[i]  <= d_mb_p[i];
            s2b_sm_q0_q[i] <= d_sm_q0[i];
            s2b_qs_q0_q[i] <= d_qs_q0[i];
          end
          d_state_q <= D_S2C;
        end

        D_S2C: begin
          vec_out_o       <= d_vec_res;
          vec_out_valid_o <= 1'b1;
          done_valid_o    <= 1'b1;
          done_tag_o      <= d_tag_q;
          if (d_op_q == mlu_pkg::OP_BANG_SOFTMAX) begin
            softmax_max_o <= s1b_m_new_q;
            softmax_sum_o <= s1c_l_new_q;
          end
          if (d_op_q == mlu_pkg::OP_BANG_QUANT_STAT) begin
            absmax_o    <= s1a_absmax_q;
            min_val_o   <= s1a_min_q;
            max_val_o   <= s1a_max_q;
            dyn_scale_o <= s1b_dyn_scale_q;
          end
          d_state_q <= D_IDLE;
        end

        default: d_state_q <= D_IDLE;
      endcase
    end
  end

  wire _unused_deep_bits = &{1'b0, c1b_exp_hi_unused, c1c_old_prod[40], c1c_old_prod[7:0]};
  end
  endgenerate

  wire _unused_cmd_bits = &{1'b0,
                            dec_cmd.engine, dec_cmd.sparse_mode, dec_cmd.src_space,
                            dec_cmd.dst_space, dec_cmd.dep_mask, dec_cmd.dst_addr,
                            dec_cmd.src0_addr, dec_cmd.src1_or_strd[15:1], dec_cmd.len_or_dims};

endmodule : mlu_vfu_sfu_pipe
