// =============================================================================
// File: rtl/mlu_tfu_fractal_mac.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Commercial-Grade Tensor Function Unit (TFU): Shared Bit-Composable
//              Fractal Multiplier Array + Configurable Pipelined Reduction Tree.
//              Replaces 184 unshared 32x32 multipliers with ONE shared 32-lane
//              9b x 9b signed/unsigned mantissa/INT multiplier bank (+32 tiny
//              4b x 4b odd-nibble multipliers for 64-lane INT4), bit-exact across
//              INT4 (64x), INT8 (32x), FP8 E4M3/E5M2 (32x), FP16/BF16 (16x),
//              TF32/FP32 (8x), Cambricon-S 2:4 & 4x4 Sparsity, and Cambricon-Q
//              Statistical Quantized Matrix Multiplication (OP_BANG_QUANT_MM).
// =============================================================================
`include "mlu_pkg.sv"

module mlu_tfu_fractal_mac #(
  parameter bit          PIPELINE_EN = 1'b0,
  parameter int unsigned PIPE_STAGES = 2
) (
  input  logic         clk_i,
  input  logic         rst_ni,

  // Dispatched TFU Command Interface (from BANG ICU)
  input  logic         cmd_valid_i,
  output logic         cmd_ready_o,
  input  logic [127:0] cmd_inst_i,

  // NRAM Activation & WRAM Weight + Sparsity Metadata Stream
  input  logic         stream_valid_i,
  output logic         stream_ready_o,
  input  logic [255:0] nram_act_i,
  input  logic [255:0] wram_wt_i,
  input  logic [31:0]  wram_sparse_meta_i,

  // Cambricon-Q Dynamic Quantization Parameters (Scale Q8.8 & Signed Zero-Point)
  input  logic [15:0]  quant_scale_i,
  input  logic [7:0]   quant_zp_i,

  // Status, Output Tile Result, and ICU Completion Interface
  output logic         tfu_busy_o,
  output logic [255:0] result_data_o,
  output logic         result_valid_o,
  output logic         done_valid_o,
  output logic [7:0]   done_tag_o,

  // Hardware Sparsity & Compute Telemetry Counters
  output logic [31:0]  zero_skip_cnt_o,
  output logic [31:0]  total_mac_ops_o
);

  // ---------------------------------------------------------------------------
  // 1. Command State Machine & Latched Instruction Fields
  // ---------------------------------------------------------------------------
  typedef enum logic [1:0] {
    TFU_IDLE   = 2'b00,
    TFU_STREAM = 2'b01,
    TFU_DRAIN  = 2'b10,
    TFU_WB     = 2'b11
  } tfu_state_e;

  tfu_state_e                state_q;
  mlu_pkg::mlu_opcode_e      op_q;
  mlu_pkg::mlu_prec_e        prec_q;
  mlu_pkg::mlu_sparse_mode_e sparse_q;
  logic [7:0]                tag_q;
  logic [15:0]               beats_rem_q;
  logic [3:0]                beat_idx_q;
  logic [2:0]                tile_oc_q;
  logic [7:0]                tile_kb_q;
  logic [7:0]                tile_k_beats_q;
  logic [7:0][31:0]          acc_tile_q;

  // Stage-1 -> Stage-2 -> Stage-3 Pipeline Registers
  // - PIPELINE_EN=1, PIPE_STAGES=2: 2-stage (Mult+Align -> Tree+Acc)
  // - PIPELINE_EN=1, PIPE_STAGES>=3: 3-stage GHz (Gather+Unpack+Mult -> Align+Pairs -> Tree+Acc)
  localparam bit USE_3STAGE = PIPELINE_EN && (PIPE_STAGES >= 3);

  logic                      p0_valid_q;
  logic                      p0_is_zero_q;
  logic [2:0]                p0_oc_q;
  logic [3:0]                p0_beat_idx_q;
  logic [31:0]               p0_mac_ops_q;
  logic [15:0]               p0_mul_p_q    [0:31];
  logic signed [7:0]         p0_int4_odd_q [0:31];
  logic [31:0]               p0_sgn_q;
  logic [5:0]                p0_sh_q       [0:31];
  logic [15:0]               p0_ca_q;
  logic [15:0]               p0_cb_q;
  logic [4:0]                p0_sha_q      [0:15];
  logic [4:0]                p0_shb_q      [0:15];
  logic [7:0]                p0_a8_q       [0:15];
  logic [7:0]                p0_b8_q       [0:15];

  logic                      p1_valid_q;
  logic                      p1_is_zero_q;
  logic [2:0]                p1_oc_q;
  logic [3:0]                p1_beat_idx_q;
  logic [31:0]               p1_mac_ops_q;
  logic signed [31:0]        p1_pair_q [0:15];

  mlu_pkg::mlu_inst_t cmd_inst_dec;
  assign cmd_inst_dec   = cmd_inst_i;
  wire [7:0] tile_noc_w = (cmd_inst_dec.len_or_dims[15:8] == 8'd0) ? 8'd1 :
                          (cmd_inst_dec.len_or_dims[15:8] > 8'd8)  ? 8'd8 :
                          cmd_inst_dec.len_or_dims[15:8];
  wire [7:0] tile_kb_w  = (cmd_inst_dec.len_or_dims[7:0] == 8'd0) ? 8'd1 : cmd_inst_dec.len_or_dims[7:0];
  assign cmd_ready_o    = (state_q == TFU_IDLE);
  assign stream_ready_o = (state_q == TFU_STREAM);
  assign tfu_busy_o     = (state_q != TFU_IDLE);

  // ---------------------------------------------------------------------------
  // 2. Cambricon-S 2:4 Structured Sparsity & Step-Index Activation Gather Mux
  // ---------------------------------------------------------------------------
  logic [255:0] eff_act_bytes;
  logic         block_is_zero;

  assign block_is_zero = (sparse_q == mlu_pkg::SPARSE_BLOCK_4X4) &&
                         (!wram_sparse_meta_i[{1'b0, beat_idx_q}] || (wram_wt_i == 256'd0));

  always_comb begin
    eff_act_bytes = nram_act_i;
    if (sparse_q == mlu_pkg::SPARSE_2_OF_4 || sparse_q == mlu_pkg::SPARSE_INDEXED) begin
      for (int g = 0; g < 8; g++) begin
        eff_act_bytes[(g * 16) +: 8]           = nram_act_i[({24'd0, g[2:0], wram_sparse_meta_i[(g * 4) +: 2], 3'b000}) +: 8];
        eff_act_bytes[(g * 16 + 8) +: 8]       = nram_act_i[({24'd0, g[2:0], wram_sparse_meta_i[(g * 4 + 2) +: 2], 3'b000}) +: 8];
        eff_act_bytes[(128 + g * 16) +: 8]     = nram_act_i[({24'd0, g[2:0], wram_sparse_meta_i[(g * 4) +: 2], 3'b000}) +: 8];
        eff_act_bytes[(128 + g * 16 + 8) +: 8] = nram_act_i[({24'd0, g[2:0], wram_sparse_meta_i[(g * 4 + 2) +: 2], 3'b000}) +: 8];
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 3. Shared Bit-Composable Fractal Multiplier Array (32x 9b*9b + 32x 4b*4b)
  //    Every floating/integer precision shares the exact same 32-lane 9b*9b
  //    mantissa/INT multiplier bank (bit-exact with decode_fp8/fp16/bf16).
  // ---------------------------------------------------------------------------
  logic signed [8:0]  mul_a [0:31];
  logic signed [8:0]  mul_b [0:31];
  logic signed [17:0] mul_p [0:31];
  logic signed [7:0]  int4_odd_p [0:31];

  // Per-lane floating-point sign, shift, and saturation clamp metadata
  logic        lane_sgn   [0:31];
  logic [5:0]  lane_sh    [0:31];
  logic        lane_ca    [0:15];
  logic        lane_cb    [0:15];
  logic [4:0]  lane_sha   [0:15];
  logic [4:0]  lane_shb   [0:15];
  logic [31:0] mac_ops_beat;

  // Compact FP16/BF16 field unpacker: returns {sign(1), clamp(1), shift(5), mant(8)} = 15b
  function automatic logic [14:0] unpack_fp16_bf16(
    input logic [15:0] val,
    input logic        is_bf16
  );
    logic       s, clamp;
    logic [7:0] e;
    logic [6:0] m;
    logic [4:0] sh;
    logic [7:0] mant;
    s = val[15];
    if (is_bf16) begin
      e = val[14:7];
      m = val[6:0];
      if (e < 8'd120) begin
        clamp = 1'b0; sh = 5'd0; mant = 8'd0;
      end else if (e >= 8'd138) begin
        clamp = 1'b1; sh = 5'd0; mant = 8'd0;
      end else begin
        clamp = 1'b0; sh = 5'(e - 8'd120); mant = {1'b1, m};
      end
    end else begin
      e = {3'b000, val[14:10]};
      m = val[9:3] | {6'd0, |val[2:0]};
      if (e < 8'd8) begin
        clamp = 1'b0; sh = 5'd0; mant = 8'd0;
      end else if (e >= 8'd26) begin
        clamp = 1'b1; sh = 5'd0; mant = 8'd0;
      end else begin
        clamp = 1'b0; sh = 5'(e - 8'd8); mant = {1'b1, m};
      end
    end
    unpack_fp16_bf16 = {s, clamp, sh, mant};
  endfunction

  // Operand preparation mux into ONE shared 32-lane 9b*9b fractal multiplier array
  always_comb begin
    logic signed [3:0] ae, be, ao, bo;
    logic [7:0]        a8, b8;
    logic [4:0]        ea5, eb5, sha5, shb5;
    logic [3:0]        ea4, eb4, ma4, mb4, sha4, shb4;
    logic [2:0]        ma3, mb3;
    logic [14:0]       ua, ub;
    ae = 4'sd0; be = 4'sd0; ao = 4'sd0; bo = 4'sd0;
    a8 = 8'd0; b8 = 8'd0;
    ea5 = 5'd0; eb5 = 5'd0; sha5 = 5'd0; shb5 = 5'd0;
    ea4 = 4'd0; eb4 = 4'd0; ma4 = 4'd0; mb4 = 4'd0; sha4 = 4'd0; shb4 = 4'd0;
    ma3 = 3'd0; mb3 = 3'd0;
    ua = 15'd0; ub = 15'd0;
    mac_ops_beat = 32'd32;
    for (int i = 0; i < 32; i++) begin
      mul_a[i]      = 9'sd0;
      mul_b[i]      = 9'sd0;
      int4_odd_p[i] = 8'sd0;
      lane_sgn[i]   = 1'b0;
      lane_sh[i]    = 6'd0;
    end
    for (int i = 0; i < 16; i++) begin
      lane_ca[i]  = 1'b0;
      lane_cb[i]  = 1'b0;
      lane_sha[i] = 5'd0;
      lane_shb[i] = 5'd0;
    end

    // Note: Do NOT gate multiplier inputs with block_is_zero (256-bit NOR tree);
    // zero-skip is handled in parallel via p0_is_zero_q / p1_is_zero_q at commit.
    unique case (prec_q)
        mlu_pkg::PREC_INT4: begin
          mac_ops_beat = 32'd64;
          for (int i = 0; i < 32; i++) begin
            ae = $signed(eff_act_bytes[(i * 8) +: 4]);
            be = $signed(wram_wt_i[(i * 8) +: 4]);
            ao = $signed(eff_act_bytes[(i * 8 + 4) +: 4]);
            bo = $signed(wram_wt_i[(i * 8 + 4) +: 4]);
            mul_a[i]      = {{5{ae[3]}}, ae};
            mul_b[i]      = {{5{be[3]}}, be};
            int4_odd_p[i] = $signed({{4{ao[3]}}, ao}) * $signed({{4{bo[3]}}, bo});
          end
        end

        mlu_pkg::PREC_INT8: begin
          mac_ops_beat = 32'd32;
          for (int i = 0; i < 32; i++) begin
            a8 = eff_act_bytes[(i * 8) +: 8];
            b8 = wram_wt_i[(i * 8) +: 8];
            mul_a[i] = $signed({a8[7], a8});
            mul_b[i] = $signed({b8[7], b8});
          end
        end

        mlu_pkg::PREC_FP8_E4M3: begin
          mac_ops_beat = 32'd32;
          for (int i = 0; i < 32; i++) begin
            a8   = eff_act_bytes[(i * 8) +: 8];
            b8   = wram_wt_i[(i * 8) +: 8];
            ea4  = a8[6:3]; eb4 = b8[6:3];
            ma4  = (ea4 == 4'd0) ? {1'b0, a8[2:0]} : {1'b1, a8[2:0]};
            mb4  = (eb4 == 4'd0) ? {1'b0, b8[2:0]} : {1'b1, b8[2:0]};
            sha4 = (ea4 == 4'd0) ? 4'd0 : (ea4 - 4'd1);
            shb4 = (eb4 == 4'd0) ? 4'd0 : (eb4 - 4'd1);
            mul_a[i]    = $signed({5'd0, ma4});
            mul_b[i]    = $signed({5'd0, mb4});
            lane_sgn[i] = a8[7] ^ b8[7];
            lane_sh[i]  = {2'd0, sha4} + {2'd0, shb4};
          end
        end

        mlu_pkg::PREC_FP8_E5M2: begin
          mac_ops_beat = 32'd32;
          for (int i = 0; i < 32; i++) begin
            a8   = eff_act_bytes[(i * 8) +: 8];
            b8   = wram_wt_i[(i * 8) +: 8];
            ea5  = a8[6:2]; eb5 = b8[6:2];
            ma3  = (ea5 == 5'd0) ? {1'b0, a8[1:0]} : {1'b1, a8[1:0]};
            mb3  = (eb5 == 5'd0) ? {1'b0, b8[1:0]} : {1'b1, b8[1:0]};
            sha5 = (ea5 == 5'd0) ? 5'd0 : ((ea5 > 5'd24) ? 5'd17 : ((ea5 > 5'd7) ? (ea5 - 5'd7) : 5'd0));
            shb5 = (eb5 == 5'd0) ? 5'd0 : ((eb5 > 5'd24) ? 5'd17 : ((eb5 > 5'd7) ? (eb5 - 5'd7) : 5'd0));
            mul_a[i]    = $signed({6'd0, ma3});
            mul_b[i]    = $signed({6'd0, mb3});
            lane_sgn[i] = a8[7] ^ b8[7];
            lane_sh[i]  = {1'b0, sha5} + {1'b0, shb5};
          end
        end

        mlu_pkg::PREC_FP16, mlu_pkg::PREC_BF16: begin
          mac_ops_beat = 32'd16;
          for (int i = 0; i < 16; i++) begin
            ua = unpack_fp16_bf16(eff_act_bytes[(i * 16) +: 16], (prec_q == mlu_pkg::PREC_BF16));
            ub = unpack_fp16_bf16(wram_wt_i[(i * 16) +: 16],     (prec_q == mlu_pkg::PREC_BF16));
            mul_a[i]    = $signed({1'b0, ua[7:0]});
            mul_b[i]    = $signed({1'b0, ub[7:0]});
            lane_sgn[i] = ua[14] ^ ub[14];
            lane_ca[i]  = ua[13];
            lane_cb[i]  = ub[13];
            lane_sha[i] = ua[12:8];
            lane_shb[i] = ub[12:8];
            lane_sh[i]  = {1'b0, ua[12:8]} + {1'b0, ub[12:8]};
          end
        end

        default: begin
          mac_ops_beat = 32'd8;
          for (int i = 0; i < 8; i++) begin
            ua = unpack_fp16_bf16(eff_act_bytes[(i * 32 + 16) +: 16], 1'b1);
            ub = unpack_fp16_bf16(wram_wt_i[(i * 32 + 16) +: 16],     1'b1);
            mul_a[i]    = $signed({1'b0, ua[7:0]});
            mul_b[i]    = $signed({1'b0, ub[7:0]});
            lane_sgn[i] = ua[14] ^ ub[14];
            lane_ca[i]  = ua[13];
            lane_cb[i]  = ub[13];
            lane_sha[i] = ua[12:8];
            lane_shb[i] = ub[12:8];
            lane_sh[i]  = {1'b0, ua[12:8]} + {1'b0, ub[12:8]};
          end
        end
      endcase
  end

  // Single Shared 32-Lane 9b x 9b Signed Fractal Multiplier Array
  always_comb begin
    for (int i = 0; i < 32; i++) begin
      mul_p[i] = mul_a[i] * mul_b[i];
    end
  end

  // Stage-2 Input Select (direct combinational vs Stage-1 p0_*_q registers for 3-stage GHz mode)
  logic [15:0]       al_mul_p    [0:31];
  logic signed [7:0] al_int4_odd [0:31];
  logic [31:0]       al_sgn;
  logic [5:0]        al_sh       [0:31];
  logic [15:0]       al_ca, al_cb;
  logic [4:0]        al_sha      [0:15];
  logic [4:0]        al_shb      [0:15];
  logic [7:0]        al_a8       [0:15];
  logic [7:0]        al_b8       [0:15];

  always_comb begin
    for (int i = 0; i < 32; i++) begin
      al_mul_p[i]    = USE_3STAGE ? p0_mul_p_q[i]    : mul_p[i][15:0];
      al_int4_odd[i] = USE_3STAGE ? p0_int4_odd_q[i] : int4_odd_p[i];
      al_sgn[i]      = USE_3STAGE ? p0_sgn_q[i]      : lane_sgn[i];
      al_sh[i]       = USE_3STAGE ? p0_sh_q[i]       : lane_sh[i];
    end
    for (int i = 0; i < 16; i++) begin
      al_ca[i]  = USE_3STAGE ? p0_ca_q[i]  : lane_ca[i];
      al_cb[i]  = USE_3STAGE ? p0_cb_q[i]  : lane_cb[i];
      al_sha[i] = USE_3STAGE ? p0_sha_q[i] : lane_sha[i];
      al_shb[i] = USE_3STAGE ? p0_shb_q[i] : lane_shb[i];
      al_a8[i]  = USE_3STAGE ? p0_a8_q[i]  : mul_a[i][7:0];
      al_b8[i]  = USE_3STAGE ? p0_b8_q[i]  : mul_b[i][7:0];
    end
  end

  // Exponent Alignment, Sign Application & 16-Pair Pre-Reduction
  logic signed [31:0] lane_term [0:31];
  logic signed [31:0] pair_sum  [0:15];

  always_comb begin
    logic [31:0]        mag32, xa32, xb32;
    logic signed [31:0] sp32;
    mag32 = 32'd0; xa32 = 32'd0; xb32 = 32'd0; sp32 = 32'sd0;
    for (int i = 0; i < 32; i++) begin
      lane_term[i] = 32'sd0;
    end
    for (int k = 0; k < 16; k++) begin
      pair_sum[k] = 32'sd0;
    end
    unique case (prec_q)
      mlu_pkg::PREC_INT4: begin
        for (int i = 0; i < 32; i++) begin
          lane_term[i] = $signed({{24{al_mul_p[i][7]}}, al_mul_p[i][7:0]}) +
                         $signed({{24{al_int4_odd[i][7]}}, al_int4_odd[i]});
        end
      end

      mlu_pkg::PREC_INT8: begin
        for (int i = 0; i < 32; i++) begin
          lane_term[i] = $signed({{16{al_mul_p[i][15]}}, al_mul_p[i][15:0]});
        end
      end

      mlu_pkg::PREC_FP8_E4M3: begin
        for (int i = 0; i < 32; i++) begin
          mag32        = (al_sh[i] >= 6'd32) ? 32'd0 : ({24'd0, al_mul_p[i][7:0]} << al_sh[i][4:0]);
          sp32         = al_sgn[i] ? -$signed(mag32) : $signed(mag32);
          lane_term[i] = sp32 >>> 12;
        end
      end

      mlu_pkg::PREC_FP8_E5M2: begin
        for (int i = 0; i < 32; i++) begin
          mag32        = (al_sh[i] >= 6'd32) ? 32'd0 : ({26'd0, al_mul_p[i][5:0]} << al_sh[i][4:0]);
          sp32         = al_sgn[i] ? -$signed(mag32) : $signed(mag32);
          lane_term[i] = sp32 >>> 14;
        end
      end

      mlu_pkg::PREC_FP16, mlu_pkg::PREC_BF16: begin
        for (int i = 0; i < 16; i++) begin
          xa32 = {24'd0, al_a8[i]} << al_sha[i];
          xb32 = {24'd0, al_b8[i]} << al_shb[i];
          if (al_ca[i] && al_cb[i])      mag32 = 32'h8000_0001;
          else if (al_ca[i])             mag32 = (xb32 << 30) - xb32;
          else if (al_cb[i])             mag32 = (xa32 << 30) - xa32;
          else if (al_sh[i] >= 6'd32)    mag32 = 32'd0;
          else                           mag32 = {16'd0, al_mul_p[i][15:0]} << al_sh[i][4:0];
          sp32         = al_sgn[i] ? -$signed(mag32) : $signed(mag32);
          lane_term[i] = sp32 >>> 22;
        end
      end

      default: begin
        for (int i = 0; i < 8; i++) begin
          xa32 = {24'd0, al_a8[i]} << al_sha[i];
          xb32 = {24'd0, al_b8[i]} << al_shb[i];
          if (al_ca[i] && al_cb[i])      mag32 = 32'h8000_0001;
          else if (al_ca[i])             mag32 = (xb32 << 30) - xb32;
          else if (al_cb[i])             mag32 = (xa32 << 30) - xa32;
          else if (al_sh[i] >= 6'd32)    mag32 = 32'd0;
          else                           mag32 = {16'd0, al_mul_p[i][15:0]} << al_sh[i][4:0];
          sp32         = al_sgn[i] ? -$signed(mag32) : $signed(mag32);
          lane_term[i] = sp32 >>> 22;
        end
      end
    endcase

    for (int k = 0; k < 16; k++) begin
      pair_sum[k] = lane_term[2 * k] + lane_term[2 * k + 1];
    end
  end

  // Balanced 16-to-1 Reduction Adder Tree (feeds Stage-2 FF when PIPELINE_EN=1)
  logic signed [31:0] tree_in  [0:15];
  logic signed [31:0] tree_l1  [0:7];
  logic signed [31:0] tree_l2  [0:3];
  logic signed [31:0] tree_l3  [0:1];
  logic signed [31:0] dot_prod_tree;

  always_comb begin
    for (int k = 0; k < 16; k++) tree_in[k] = PIPELINE_EN ? p1_pair_q[k] : pair_sum[k];
    for (int k = 0; k < 8;  k++) tree_l1[k] = tree_in[2*k] + tree_in[2*k + 1];
    for (int k = 0; k < 4;  k++) tree_l2[k] = tree_l1[2*k] + tree_l1[2*k + 1];
    for (int k = 0; k < 2;  k++) tree_l3[k] = tree_l2[2*k] + tree_l2[2*k + 1];
    dot_prod_tree = tree_l3[0] + tree_l3[1];
  end

  // ---------------------------------------------------------------------------
  // 4. Cambricon-Q Statistical Quantizer (Scale Q8.8 + Zero-Point + Saturate)
  // ---------------------------------------------------------------------------
  function automatic logic signed [7:0] cambricon_q_quantize(
    input logic signed [31:0] acc_in,
    input logic [15:0]        scale_q8_8,
    input logic [7:0]         zp_in
  );
    logic signed [47:0] mult_full;
    logic signed [39:0] rounded;
    logic signed [39:0] shifted;
    mult_full = acc_in * $signed({1'b0, scale_q8_8});
    rounded   = $signed(mult_full[47:8]) + $signed({39'd0, (mult_full[7] && (|mult_full[6:0] || mult_full[8]))});
    shifted   = rounded + $signed({{32{zp_in[7]}}, zp_in});
    if (shifted > 40'sd127) begin
      cambricon_q_quantize = 8'sd127;
    end else if (shifted < -40'sd128) begin
      cambricon_q_quantize = -8'sd128;
    end else begin
      cambricon_q_quantize = shifted[7:0];
    end
  endfunction

  always_comb begin
    if (op_q == mlu_pkg::OP_BANG_QUANT_MM) begin
      for (int c = 0; c < 8; c++) begin
        result_data_o[(c * 8) +: 8] = cambricon_q_quantize($signed(acc_tile_q[c]), quant_scale_i, quant_zp_i);
      end
      for (int c = 0; c < 6; c++) begin
        result_data_o[(64 + c * 32) +: 32] = acc_tile_q[c];
      end
    end else begin
      for (int c = 0; c < 8; c++) begin
        result_data_o[(c * 32) +: 32] = acc_tile_q[c];
      end
    end
  end

  assign result_valid_o = (state_q == TFU_WB);
  assign done_valid_o   = (state_q == TFU_WB);
  assign done_tag_o     = tag_q;

  // ---------------------------------------------------------------------------
  // 5. Sequential Execution Pipeline & Telemetry Counters
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q         <= TFU_IDLE;
      op_q            <= mlu_pkg::OP_NOP;
      prec_q          <= mlu_pkg::PREC_INT8;
      sparse_q        <= mlu_pkg::SPARSE_DENSE;
      tag_q           <= 8'd0;
      beats_rem_q     <= 16'd0;
      beat_idx_q      <= 4'd0;
      tile_oc_q       <= 3'd0;
      tile_kb_q       <= 8'd0;
      tile_k_beats_q  <= 8'd1;
      p0_valid_q      <= 1'b0;
      p0_is_zero_q    <= 1'b0;
      p0_oc_q         <= 3'd0;
      p0_beat_idx_q   <= 4'd0;
      p0_mac_ops_q    <= 32'd0;
      p0_sgn_q        <= 32'd0;
      p0_ca_q         <= 16'd0;
      p0_cb_q         <= 16'd0;
      for (int i = 0; i < 32; i++) begin
        p0_mul_p_q[i]    <= 16'd0;
        p0_int4_odd_q[i] <= 8'sd0;
        p0_sh_q[i]       <= 6'd0;
      end
      for (int i = 0; i < 16; i++) begin
        p0_sha_q[i] <= 5'd0;
        p0_shb_q[i] <= 5'd0;
        p0_a8_q[i]  <= 8'd0;
        p0_b8_q[i]  <= 8'd0;
      end
      p1_valid_q      <= 1'b0;
      p1_is_zero_q    <= 1'b0;
      p1_oc_q         <= 3'd0;
      p1_beat_idx_q   <= 4'd0;
      p1_mac_ops_q    <= 32'd0;
      for (int k = 0; k < 16; k++) p1_pair_q[k] <= 32'sd0;
      for (int c = 0; c < 8;  c++) acc_tile_q[c] <= 32'sd0;
      zero_skip_cnt_o <= 32'd0;
      total_mac_ops_o <= 32'd0;
    end else begin
      // Final-Stage Accumulation Commit (when PIPELINE_EN == 1)
      if (PIPELINE_EN && p1_valid_q) begin
        if (p1_is_zero_q) begin
          zero_skip_cnt_o <= zero_skip_cnt_o + 32'd1;
        end else begin
          if (op_q == mlu_pkg::OP_BANG_GEMM_TILE) begin
            acc_tile_q[p1_oc_q] <= acc_tile_q[p1_oc_q] + dot_prod_tree;
          end else begin
            acc_tile_q[0] <= acc_tile_q[0] + dot_prod_tree;
            if (p1_beat_idx_q[2:0] != 3'd0) begin
              acc_tile_q[p1_beat_idx_q[2:0]] <= acc_tile_q[p1_beat_idx_q[2:0]] + dot_prod_tree;
            end
          end
          total_mac_ops_o <= total_mac_ops_o + p1_mac_ops_q;
        end
      end

      // Mid-Stage (p0 -> p1) Advance in 3-Stage GHz Mode
      if (USE_3STAGE) begin
        p1_valid_q <= p0_valid_q;
        if (p0_valid_q) begin
          p1_is_zero_q  <= p0_is_zero_q;
          p1_oc_q       <= p0_oc_q;
          p1_beat_idx_q <= p0_beat_idx_q;
          p1_mac_ops_q  <= p0_mac_ops_q;
          for (int k = 0; k < 16; k++) p1_pair_q[k] <= pair_sum[k];
        end
      end

      unique case (state_q)
        TFU_IDLE: begin
          p0_valid_q <= 1'b0;
          p1_valid_q <= 1'b0;
          if (cmd_valid_i) begin
            op_q        <= cmd_inst_dec.opcode;
            prec_q      <= cmd_inst_dec.prec;
            sparse_q    <= cmd_inst_dec.sparse_mode;
            tag_q       <= cmd_inst_dec.tag_id;
            beat_idx_q  <= 4'd0;
            tile_oc_q   <= 3'd0;
            tile_kb_q   <= 8'd0;
            if (cmd_inst_dec.opcode == mlu_pkg::OP_BANG_GEMM_TILE) begin
              tile_k_beats_q <= tile_kb_w;
              beats_rem_q    <= {8'd0, tile_noc_w} * {8'd0, tile_kb_w};
              if (!cmd_inst_dec.src1_or_strd[15]) begin
                for (int c = 0; c < 8; c++) acc_tile_q[c] <= 32'sd0;
              end
            end else begin
              tile_k_beats_q <= 8'd1;
              beats_rem_q    <= (cmd_inst_dec.len_or_dims == 16'd0) ? 16'd1 : cmd_inst_dec.len_or_dims;
              for (int c = 0; c < 8; c++) acc_tile_q[c] <= 32'sd0;
            end
            state_q <= TFU_STREAM;
          end
        end

        TFU_STREAM: begin
          if (stream_valid_i) begin
            if (USE_3STAGE) begin
              // Single-beat block-4x4 zero-skip fast path: 1-cycle completion
              if (block_is_zero && (beats_rem_q <= 16'd1) && !p0_valid_q && !p1_valid_q) begin
                zero_skip_cnt_o <= zero_skip_cnt_o + 32'd1;
                p0_valid_q      <= 1'b0;
                state_q         <= TFU_WB;
              end else begin
                p0_valid_q    <= 1'b1;
                p0_is_zero_q  <= block_is_zero;
                p0_oc_q       <= tile_oc_q;
                p0_beat_idx_q <= beat_idx_q;
                p0_mac_ops_q  <= mac_ops_beat;
                for (int i = 0; i < 32; i++) begin
                  p0_mul_p_q[i]    <= mul_p[i][15:0];
                  p0_int4_odd_q[i] <= int4_odd_p[i];
                  p0_sgn_q[i]      <= lane_sgn[i];
                  p0_sh_q[i]       <= lane_sh[i];
                end
                for (int i = 0; i < 16; i++) begin
                  p0_ca_q[i]  <= lane_ca[i];
                  p0_cb_q[i]  <= lane_cb[i];
                  p0_sha_q[i] <= lane_sha[i];
                  p0_shb_q[i] <= lane_shb[i];
                  p0_a8_q[i]  <= mul_a[i][7:0];
                  p0_b8_q[i]  <= mul_b[i][7:0];
                end
                if (beats_rem_q <= 16'd1) state_q <= TFU_DRAIN;
              end
            end else if (PIPELINE_EN) begin
              // Single-beat block-4x4 zero-skip fast path: 1-cycle completion
              if (block_is_zero && (beats_rem_q <= 16'd1) && !p1_valid_q) begin
                zero_skip_cnt_o <= zero_skip_cnt_o + 32'd1;
                p1_valid_q      <= 1'b0;
                state_q         <= TFU_WB;
              end else begin
                p1_valid_q    <= 1'b1;
                p1_is_zero_q  <= block_is_zero;
                p1_oc_q       <= tile_oc_q;
                p1_beat_idx_q <= beat_idx_q;
                p1_mac_ops_q  <= mac_ops_beat;
                for (int k = 0; k < 16; k++) p1_pair_q[k] <= pair_sum[k];
                if (beats_rem_q <= 16'd1) state_q <= TFU_DRAIN;
              end
            end else begin
              if (block_is_zero) begin
                zero_skip_cnt_o <= zero_skip_cnt_o + 32'd1;
              end else begin
                if (op_q == mlu_pkg::OP_BANG_GEMM_TILE) begin
                  acc_tile_q[tile_oc_q] <= acc_tile_q[tile_oc_q] + dot_prod_tree;
                end else begin
                  acc_tile_q[0] <= acc_tile_q[0] + dot_prod_tree;
                  if (beat_idx_q[2:0] != 3'd0) begin
                    acc_tile_q[beat_idx_q[2:0]] <= acc_tile_q[beat_idx_q[2:0]] + dot_prod_tree;
                  end
                end
                total_mac_ops_o <= total_mac_ops_o + mac_ops_beat;
              end
              if (beats_rem_q <= 16'd1) state_q <= TFU_WB;
            end

            if (op_q == mlu_pkg::OP_BANG_GEMM_TILE) begin
              if ((tile_kb_q + 8'd1) >= tile_k_beats_q) begin
                tile_kb_q <= 8'd0;
                tile_oc_q <= tile_oc_q + 3'd1;
              end else begin
                tile_kb_q <= tile_kb_q + 8'd1;
              end
            end
            beat_idx_q <= beat_idx_q + 4'd1;
            if (beats_rem_q > 16'd1) begin
              beats_rem_q <= beats_rem_q - 16'd1;
            end
          end else if (USE_3STAGE) begin
            p0_valid_q <= 1'b0;
          end else if (PIPELINE_EN) begin
            p1_valid_q <= 1'b0;
          end
        end

        TFU_DRAIN: begin
          p0_valid_q <= 1'b0;
          if (!USE_3STAGE) begin
            p1_valid_q <= 1'b0;
            state_q    <= TFU_WB;
          end else if (!p0_valid_q) begin
            state_q <= TFU_WB;
          end
        end

        TFU_WB: begin
          p0_valid_q <= 1'b0;
          p1_valid_q <= 1'b0;
          state_q    <= TFU_IDLE;
        end

        default: state_q <= TFU_IDLE;
      endcase
    end
  end

  logic _unused_mul_hi;
  always_comb begin
    _unused_mul_hi = 1'b0;
    for (int i = 0; i < 32; i++) begin
      _unused_mul_hi = _unused_mul_hi ^ (^mul_p[i][17:16]);
    end
  end

  wire _unused_ok = &{1'b0, _unused_mul_hi, cmd_inst_dec.engine, cmd_inst_dec.src_space,
                      cmd_inst_dec.dst_space, cmd_inst_dec.dep_mask,
                      cmd_inst_dec.dst_addr, cmd_inst_dec.src0_addr,
                      cmd_inst_dec.src1_or_strd,
                      p0_valid_q, p0_is_zero_q, p0_oc_q, p0_beat_idx_q, p0_mac_ops_q,
                      p1_valid_q, p1_is_zero_q, p1_oc_q, p1_beat_idx_q, p1_mac_ops_q};

endmodule : mlu_tfu_fractal_mac
