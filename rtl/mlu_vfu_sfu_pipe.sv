// =============================================================================
// File: rtl/mlu_vfu_sfu_pipe.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Stage 5 — Vector Function Unit (VFU) & Special Function Unit (SFU)
//              8-Lane 16-bit (Q8.8 / INT16) Pipeline implementing all 7 BANG ISA
//              Vector & LLM Operations:
//              - OP_BANG_VADD       : 8-lane saturating vector addition
//              - OP_BANG_VMUL       : 8-lane Q8.8 fixed-point vector multiplication
//              - OP_BANG_SOFTMAX    : FlashAttention Online Safe Softmax (Max + PWL Exp + Norm)
//              - OP_BANG_ROPE       : Rotary Position Embedding (4x Complex Pair Rotation)
//              - OP_BANG_RMSNORM    : Root-Mean-Square LayerNorm (normalized inverse-root interpolation)
//              - OP_BANG_SWIGLU     : Fused SiLU(Gate) * Up-Projection Activation
//              - OP_BANG_QUANT_STAT : Cambricon-Q Dynamic Min/Max/AbsMax & Scale Analyzer
// =============================================================================
`include "mlu_pkg.sv"

module mlu_vfu_sfu_pipe (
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
  // 1. Helper Functions: Sign-Extend, Saturating Clamp, PWL Exp/Sigmoid, Rsqrt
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
    return xi[15] ? (~xi + 16'd1) : xi;
  endfunction

  // 6-Segment Piecewise-Linear Approximation of exp(d) for d <= 0 in Q8.8
  // Returns unsigned Q8.8 value in [1 .. 256], where 256 == 1.0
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

  // Piecewise-Linear Approximation of sigmoid(g) in Q8.8 -> [0 .. 256]
  function automatic logic signed [15:0] pwl_sigmoid_q88(input logic [15:0] g_q88);
    logic signed [31:0] g32;
    logic signed [31:0] abs_g;
    logic signed [31:0] pos_sig;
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
    pwl_sigmoid_q88 = sat_s16((g32 < $signed(32'd0)) ? ($signed(32'd256) - pos_sig) : pos_sig);
  endfunction

  // Normalize the Q16.16 mean square to [1,4). Each ROM entry contains the
  // Q16 inverse-root value at the left endpoint and its drop over 1/16.
  // The fixed epsilon bounds the output gain to [0,16] in unsigned Q5.16.
  function automatic logic [20:0] rms_gain_q16(input logic [31:0] variance_q16);
    int msb, half_exp;
    logic [31:0] mantissa;
    logic [5:0] interval;
    logic [28:0] coefficients;
    logic [23:0] interpolation;
    logic [20:0] base_gain;
    msb = 0;
    for (int i=0; i<31; i++)
      if (variance_q16[i]) msb = i;
    half_exp = (msb-16) >>> 1;
    mantissa = (half_exp < 0) ? (variance_q16 << (-2*half_exp))
                              : (variance_q16 >> (2*half_exp));
    interval = 6'((mantissa >> 12) - 16);
    case (interval)
        6'd0: coefficients = {17'd65536,12'd1957};
        6'd1: coefficients = {17'd63579,12'd1791};
        6'd2: coefficients = {17'd61788,12'd1648};
        6'd3: coefficients = {17'd60140,12'd1523};
        6'd4: coefficients = {17'd58617,12'd1412};
        6'd5: coefficients = {17'd57205,12'd1316};
        6'd6: coefficients = {17'd55889,12'd1228};
        6'd7: coefficients = {17'd54661,12'd1151};
        6'd8: coefficients = {17'd53510,12'd1081};
        6'd9: coefficients = {17'd52429,12'd1018};
        6'd10: coefficients = {17'd51411,12'd961};
        6'd11: coefficients = {17'd50450,12'd909};
        6'd12: coefficients = {17'd49541,12'd862};
        6'd13: coefficients = {17'd48679,12'd818};
        6'd14: coefficients = {17'd47861,12'd779};
        6'd15: coefficients = {17'd47082,12'd741};
        6'd16: coefficients = {17'd46341,12'd708};
        6'd17: coefficients = {17'd45633,12'd676};
        6'd18: coefficients = {17'd44957,12'd647};
        6'd19: coefficients = {17'd44310,12'd619};
        6'd20: coefficients = {17'd43691,12'd595};
        6'd21: coefficients = {17'd43096,12'd571};
        6'd22: coefficients = {17'd42525,12'd548};
        6'd23: coefficients = {17'd41977,12'd528};
        6'd24: coefficients = {17'd41449,12'd509};
        6'd25: coefficients = {17'd40940,12'd490};
        6'd26: coefficients = {17'd40450,12'd473};
        6'd27: coefficients = {17'd39977,12'd457};
        6'd28: coefficients = {17'd39520,12'd442};
        6'd29: coefficients = {17'd39078,12'd427};
        6'd30: coefficients = {17'd38651,12'd413};
        6'd31: coefficients = {17'd38238,12'd401};
        6'd32: coefficients = {17'd37837,12'd388};
        6'd33: coefficients = {17'd37449,12'd376};
        6'd34: coefficients = {17'd37073,12'd365};
        6'd35: coefficients = {17'd36708,12'd355};
        6'd36: coefficients = {17'd36353,12'd345};
        6'd37: coefficients = {17'd36008,12'd335};
        6'd38: coefficients = {17'd35673,12'd326};
        6'd39: coefficients = {17'd35347,12'd317};
        6'd40: coefficients = {17'd35030,12'd308};
        6'd41: coefficients = {17'd34722,12'd301};
        6'd42: coefficients = {17'd34421,12'd293};
        6'd43: coefficients = {17'd34128,12'd285};
        6'd44: coefficients = {17'd33843,12'd279};
        6'd45: coefficients = {17'd33564,12'd272};
        6'd46: coefficients = {17'd33292,12'd265};
        6'd47: coefficients = {17'd33027,12'd259};
        default: coefficients = {17'd32768,12'd0};
    endcase
    interpolation = coefficients[11:0] * mantissa[11:0] + 24'd2048;
    base_gain = {4'b0,coefficients[28:12]} - {9'b0,interpolation[23:12]};
    if (half_exp <= 0) return base_gain << (-half_exp);
    return (base_gain + (21'd1 << (half_exp-1))) >> half_exp;
  endfunction

  function automatic logic [15:0] calc_dyn_scale(
    input logic [15:0]        absmax_v,
    input mlu_pkg::mlu_prec_e prec_v
  );
    logic [31:0] sc;
    sc = (prec_v == mlu_pkg::PREC_INT4) ? ({16'd0, absmax_v} / 32'd7)
                                        : ({16'd0, absmax_v} / 32'd127);
    if (absmax_v == 16'd0 || sc == 32'd0) begin
      calc_dyn_scale = 16'd1;
    end else if (sc > 32'd65535) begin
      calc_dyn_scale = 16'hFFFF;
    end else begin
      calc_dyn_scale = sc[15:0];
    end
  endfunction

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

  assign cmd_ready_o = (state_q == VFU_IDLE);
  assign vfu_busy_o  = (state_q != VFU_IDLE);

  // ---------------------------------------------------------------------------
  // 3. Stage 1 Combinational Reductions (Max/Min/AbsMax, Softmax Exp, RMS Var)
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

  always_comb begin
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
      if ($signed(a_q[(i*16) +: 16]) > comb_max) comb_max = $signed(a_q[(i*16) +: 16]);
      if ($signed(a_q[(i*16) +: 16]) < comb_min) comb_min = $signed(a_q[(i*16) +: 16]);
      if (abs_s16(a_q[(i*16) +: 16]) > comb_absmax) comb_absmax = abs_s16(a_q[(i*16) +: 16]);
      comb_sq_sum = comb_sq_sum + (abs_s16(a_q[(i*16) +: 16]) * abs_s16(a_q[(i*16) +: 16]));
    end

    comb_dyn_scale = calc_dyn_scale(comb_absmax, prec_q);
    comb_m_new     = (cont_mode_q && ($signed(softmax_max_o) > comb_max)) ? $signed(softmax_max_o) : comb_max;
    comb_old_exp   = pwl_exp_q88(sext16(softmax_max_o) - sext16(comb_m_new));
    // Keep the Q8 fractional bits until after multiplying the running sum.
    old_sum_product = softmax_sum_o * comb_old_exp;
    comb_l_scaled   = cont_mode_q ? old_sum_product[39:8] : 32'd0;
    comb_l_new     = comb_l_scaled;

    for (int i = 0; i < 8; i++) begin
      comb_exp_lane[(i*16) +: 16] = pwl_exp_q88(sext16(a_q[(i*16) +: 16]) - sext16(comb_m_new));
      comb_l_new                  = comb_l_new + {16'd0, comb_exp_lane[(i*16) +: 16]};
    end
    if (comb_l_new == 32'd0) comb_l_new = 32'd1;

    comb_mean_sq = 32'(comb_sq_sum >> 3) + 32'd256; // epsilon = 1/256
    comb_rsqrt   = rms_gain_q16(comb_mean_sq);
  end

  // ---------------------------------------------------------------------------
  // 4. Stage 2 Pure Automatic Function for 8-Lane Vector Output
  // ---------------------------------------------------------------------------
  function automatic logic [127:0] calc_s2_vec(
    input mlu_pkg::mlu_opcode_e op_v,
    input mlu_pkg::mlu_prec_e   prec_v,
    input logic [127:0]         va,
    input logic [127:0]         vb,
    input logic [127:0]         vlut,
    input logic [127:0]         vexp,
    input logic [31:0]          l_denom,
    input logic [20:0]          rsqrt_v,
    input logic [15:0]          dscale_v
  );
    logic [127:0]       res;
    logic [31:0]        denom_safe;
    logic signed [31:0] sc_safe;
    logic [31:0]        p_val;
    logic signed [37:0] norm_product;
    logic signed [31:0] nx;
    logic signed [31:0] silu_v;
    logic signed [31:0] qv;
    res        = 128'd0;
    denom_safe = (l_denom == 32'd0) ? 32'd1 : l_denom;
    sc_safe    = (dscale_v == 16'd0) ? $signed(32'd1) : $signed({16'd0, dscale_v});
    p_val      = 32'd0;
    norm_product = '0;
    nx         = $signed(32'd0);
    silu_v     = $signed(32'd0);
    qv         = $signed(32'd0);

    unique case (op_v)
      mlu_pkg::OP_BANG_VADD: begin
        for (int i = 0; i < 8; i++)
          res[(i*16) +: 16] = sat_s16(sext16(va[(i*16) +: 16]) + sext16(vb[(i*16) +: 16]));
      end
      mlu_pkg::OP_BANG_VMUL: begin
        for (int i = 0; i < 8; i++)
          res[(i*16) +: 16] = sat_s16((sext16(va[(i*16) +: 16]) * sext16(vb[(i*16) +: 16])) >>> 8);
      end
      mlu_pkg::OP_BANG_SOFTMAX: begin
        for (int i = 0; i < 8; i++) begin
          p_val             = ({16'd0, vexp[(i*16) +: 16]} << 8) / denom_safe;
          res[(i*16) +: 16] = (p_val > 32'd256) ? 16'd256 : p_val[15:0];
        end
      end
      mlu_pkg::OP_BANG_ROPE: begin
        for (int k = 0; k < 4; k++) begin
          res[(2*k*16) +: 16]     = sat_s16((sext16(va[(2*k*16) +: 16])     * sext16(vlut[(2*k*16) +: 16]) -
                                             sext16(va[((2*k+1)*16) +: 16]) * sext16(vlut[((2*k+1)*16) +: 16])) >>> 8);
          res[((2*k+1)*16) +: 16] = sat_s16((sext16(va[(2*k*16) +: 16])     * sext16(vlut[((2*k+1)*16) +: 16]) +
                                             sext16(va[((2*k+1)*16) +: 16]) * sext16(vlut[(2*k*16) +: 16])) >>> 8);
        end
      end
      mlu_pkg::OP_BANG_RMSNORM: begin
        for (int i = 0; i < 8; i++) begin
          norm_product      = $signed(va[(i*16) +: 16]) * $signed({1'b0,rsqrt_v});
          nx                = 32'(norm_product >>> 16);
          res[(i*16) +: 16] = sat_s16((nx * sext16(vb[(i*16) +: 16])) >>> 8);
        end
      end
      mlu_pkg::OP_BANG_SWIGLU: begin
        for (int i = 0; i < 8; i++) begin
          silu_v            = (sext16(va[(i*16) +: 16]) * sext16(pwl_sigmoid_q88(va[(i*16) +: 16]))) >>> 8;
          res[(i*16) +: 16] = sat_s16((silu_v * sext16(vb[(i*16) +: 16])) >>> 8);
        end
      end
      mlu_pkg::OP_BANG_QUANT_STAT: begin
        for (int i = 0; i < 8; i++) begin
          qv = sext16(va[(i*16) +: 16]) / sc_safe;
          if (prec_v == mlu_pkg::PREC_INT4) begin
            res[(i*16) +: 16] = (qv > $signed(32'd7)) ? $signed(16'd7) :
                                ((qv < -$signed(32'd8)) ? -$signed(16'd8) : $signed(qv[15:0]));
          end else begin
            res[(i*16) +: 16] = (qv > $signed(32'd127)) ? $signed(16'd127) :
                                ((qv < -$signed(32'd128)) ? -$signed(16'd128) : $signed(qv[15:0]));
          end
        end
      end
      mlu_pkg::OP_BANG_VSUB: begin
        for (int i = 0; i < 8; i++)
          res[(i*16) +: 16] = sat_s16(sext16(va[(i*16) +: 16]) - sext16(vb[(i*16) +: 16]));
      end
      mlu_pkg::OP_BANG_VRELU: begin
        for (int i = 0; i < 8; i++) begin
          logic signed [31:0] xv;
          xv = sext16(va[(i*16) +: 16]);
          res[(i*16) +: 16] = (xv < $signed(32'd0)) ? 16'd0 : sat_s16(xv);
        end
      end
      mlu_pkg::OP_BANG_VMAX: begin
        for (int i = 0; i < 8; i++) begin
          logic signed [31:0] av, bv;
          av = sext16(va[(i*16) +: 16]);
          bv = sext16(vb[(i*16) +: 16]);
          res[(i*16) +: 16] = (av >= bv) ? va[(i*16) +: 16] : vb[(i*16) +: 16];
        end
      end
      mlu_pkg::OP_BANG_VREQUANT: begin
        // 4x INT32 acc in va + 4x INT32 bias in vb -> mult=vlut[15:0], shift=vlut[20:16], relu=vlut[24]
        // Output packs: [63:0]=4x Q8.8/INT16, [95:64]=4x INT8, [111:96]=4x INT4
        logic [15:0] rq_mult;
        logic [4:0]  rq_sh;
        logic        rq_relu;
        rq_mult = (vlut[15:0] == 16'd0) ? 16'd1 : vlut[15:0];
        rq_sh   = vlut[20:16];
        rq_relu = vlut[24];
        for (int i = 0; i < 4; i++) begin
          logic signed [31:0] acc_b;
          logic signed [63:0] prod64, rnd64, sh64;
          acc_b = $signed(va[(i*32) +: 32]) + $signed(vb[(i*32) +: 32]);
          if (rq_relu && (acc_b < 32'sd0)) acc_b = 32'sd0;
          prod64 = $signed({{32{acc_b[31]}}, acc_b}) * $signed({48'd0, rq_mult});
          rnd64  = (rq_sh > 5'd0) ? (prod64 + ($signed(64'd1) <<< (rq_sh - 5'd1))) : prod64;
          sh64   = rnd64 >>> rq_sh;
          // 16-bit Q8.8 / INT16 lane
          if (sh64 > 64'sd32767)       res[(i*16) +: 16] = 16'h7FFF;
          else if (sh64 < -64'sd32768) res[(i*16) +: 16] = 16'h8000;
          else                         res[(i*16) +: 16] = sh64[15:0];
          // 8-bit INT8 lane
          if (sh64 > 64'sd127)         res[(64 + i*8) +: 8] = 8'h7F;
          else if (sh64 < -64'sd128)   res[(64 + i*8) +: 8] = 8'h80;
          else                         res[(64 + i*8) +: 8] = sh64[7:0];
          // 4-bit INT4 lane
          if (sh64 > 64'sd7)           res[(96 + i*4) +: 4] = 4'h7;
          else if (sh64 < -64'sd8)     res[(96 + i*4) +: 4] = 4'h8;
          else                         res[(96 + i*4) +: 4] = sh64[3:0];
        end
      end
      mlu_pkg::OP_BANG_VCONV_Q2I8: begin
        // 8x Q8.8 INT16 in va -> 8x INT8 in [63:0] & 8x INT4 in [95:64]
        logic [15:0] q_mult;
        logic [4:0]  q_sh;
        q_mult = (vlut[15:0] == 16'd0) ? 16'd1 : vlut[15:0];
        q_sh   = vlut[20:16];
        for (int i = 0; i < 8; i++) begin
          logic signed [47:0] p48, r48, s48;
          p48 = $signed({{32{va[i*16+15]}}, va[(i*16) +: 16]}) * $signed({32'd0, q_mult});
          r48 = (q_sh > 5'd0) ? (p48 + ($signed(48'd1) <<< (q_sh - 5'd1))) : p48;
          s48 = r48 >>> q_sh;
          if (s48 > 48'sd127)        res[(i*8) +: 8] = 8'h7F;
          else if (s48 < -48'sd128)  res[(i*8) +: 8] = 8'h80;
          else                       res[(i*8) +: 8] = s48[7:0];
          if (s48 > 48'sd7)          res[(64 + i*4) +: 4] = 4'h7;
          else if (s48 < -48'sd8)    res[(64 + i*4) +: 4] = 4'h8;
          else                       res[(64 + i*4) +: 4] = s48[3:0];
        end
      end
      mlu_pkg::OP_BANG_VCONV_I82Q: begin
        // 8x INT8 in va[63:0] -> 8x Q8.8 INT16 in [127:0] via (x * mult) >>> shift
        logic [15:0] d_mult;
        logic [4:0]  d_sh;
        d_mult = (vlut[15:0] == 16'd0) ? 16'd256 : vlut[15:0];
        d_sh   = vlut[20:16];
        for (int i = 0; i < 8; i++) begin
          logic signed [31:0] xi, prod32;
          xi     = $signed({{24{va[i*8+7]}}, va[(i*8) +: 8]});
          prod32 = (xi * $signed({16'd0, d_mult})) >>> d_sh;
          res[(i*16) +: 16] = sat_s16(prod32);
        end
      end
      default: res = va;
    endcase
    calc_s2_vec = res;
  endfunction

  // ---------------------------------------------------------------------------
  // 5. Sequential Pipeline Control & Output Register Stage
  // ---------------------------------------------------------------------------
  logic [127:0] s2_vec_res;
  assign s2_vec_res = calc_s2_vec(op_q, prec_q, a_q, b_q, lut_q, s1_exp_q,
                                  s1_l_new_q, s1_rsqrt_q, s1_dyn_scale_q);

  mlu_pkg::mlu_inst_t dec_cmd;
  assign dec_cmd = cmd_inst_i;

  logic _unused_cmd_bits;
  assign _unused_cmd_bits = ^{dec_cmd.engine, dec_cmd.sparse_mode, dec_cmd.src_space,
                              dec_cmd.dst_space, dec_cmd.dep_mask, dec_cmd.dst_addr,
                              dec_cmd.src0_addr, dec_cmd.src1_or_strd[15:1], dec_cmd.len_or_dims};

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

endmodule : mlu_vfu_sfu_pipe
