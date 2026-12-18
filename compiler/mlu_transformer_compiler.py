"""4-Chip Megatron Tensor-Parallel Transformer Decoder Layer Compiler.
Compiles a complete Transformer Decoder Layer onto 4 programmable Cambricon MLU
chips (mlu_4chip_programmable_system) connected by real 4-node PCS Ring links:
  1. Pre-Attention RMSNorm (OP_BANG_RMSNORM) + Q2I8 pack
  2. Column-Parallel Q / K / V Projections (OP_BANG_GEMM_TILE)
  3. Hardware Rotary Position Embedding (OP_BANG_ROPE with per-token LUT)
  4. Dynamic Self-Attention (Q@K^T -> OP_BANG_SOFTMAX -> P@V via hardware bcast+VMUL+VADD)
  5. Row-Parallel O-Proj (OP_BANG_GEMM_TILE) -> Cluster Shared SRAM
  6. REAL 4-Chip PCS Ring AllReduce #1 (OP_MPU_ALLREDUCE, INT32 SUM, 128 elems)
  7. Requant + Residual Add #1 (OP_BANG_VREQUANT + OP_BANG_VADD)
  8. Post-Attention RMSNorm + Column-Parallel Gate/Up + Hardware SwiGLU (OP_BANG_SWIGLU)
  9. Row-Parallel Down-Proj -> REAL 4-Chip PCS Ring AllReduce #2 -> Residual Add #2 -> HALT
"""
import json
import os
from typing import Any, Dict, List, Tuple
import numpy as np

from .mlu_isa import (
    Opcode, Prec, MemSpace, CollOp, RedFunc, ProgramBuilder,
)
from .mlu_allocator import MemoryAllocator
from .mlu_compiler import _pack_weight_matrix_i8, _write_bundle
from .mlu_fixed_ref import (
    pack_i8_row256, pack_s16_vec8, pack_s32_word64,
    ref_gemm_int, ref_vrequant, ref_vconv_q2i8, ref_vadd, ref_vmul,
    ref_rmsnorm, ref_rope, ref_softmax, ref_swiglu, s32,
)


def _pack_q88_matrix(mat_q88: np.ndarray) -> List[int]:
    """Pack [T, D] (D multiple of 8) int16 Q8.8 into 64-bit words (2 words per 8 elems)."""
    words: List[int] = []
    T, D = mat_q88.shape
    assert D % 8 == 0
    for t in range(T):
        for g in range(0, D, 8):
            w0, w1 = pack_s16_vec8(mat_q88[t, g:g + 8].tolist())
            words.extend([w0, w1])
    return words


def _pack_q88_vec(vec_q88: np.ndarray) -> List[int]:
    words: List[int] = []
    assert len(vec_q88) % 8 == 0
    for g in range(0, len(vec_q88), 8):
        w0, w1 = pack_s16_vec8(vec_q88[g:g + 8].tolist())
        words.extend([w0, w1])
    return words


def _eval_requant_8(acc8: List[int], mult: int, shift: int) -> List[int]:
    qlo, _, _ = ref_vrequant(acc8[:4], [0, 0, 0, 0], mult, shift, False)
    qhi, _, _ = ref_vrequant(acc8[4:8], [0, 0, 0, 0], mult, shift, False)
    return qlo + qhi


def _emit_rq8_to_q88(pb: ProgramBuilder, acc_row: int, zero_row: int,
                     rq0_row: int, rq1_row: int, dst_row: int,
                     mult: int, shift: int, tag: str) -> None:
    pb.set_requant_cfg(mult, shift, relu=False, comment=f"{tag}_rqcfg")
    pb.vfu_op(Opcode.OP_BANG_VREQUANT, acc_row * 64, rq0_row * 64,
              src1_addr=zero_row * 64, comment=f"{tag}_rq0")
    pb.vfu_op(Opcode.OP_BANG_VREQUANT, acc_row * 64 + 16, rq1_row * 64,
              src1_addr=zero_row * 64, comment=f"{tag}_rq1")
    pb.memcpy_1d(MemSpace.NRAM, rq0_row * 64, MemSpace.NRAM, dst_row * 64, 1, comment=f"{tag}_qlo")
    pb.memcpy_1d(MemSpace.NRAM, rq1_row * 64, MemSpace.NRAM, dst_row * 64 + 8, 1, comment=f"{tag}_qhi")


def compile_distributed_transformer_4chip(
    out_dir: str,
    x_q88: np.ndarray,                 # [T=4, D=32] int16 Q8.8
    gamma1_q88: np.ndarray,            # [32] int16 Q8.8
    gamma2_q88: np.ndarray,            # [32] int16 Q8.8
    rope_lut: List[List[Tuple[int, int]]],  # [T=4][4 pairs of (cos, sin) Q8.8]
    wq_full: np.ndarray,               # [32, 32] int8 -> sharded [4][8, 32]
    wk_full: np.ndarray,               # [32, 32] int8 -> sharded [4][8, 32]
    wv_full: np.ndarray,               # [32, 32] int8 -> sharded [4][8, 32]
    wo_full: np.ndarray,               # [32, 32] int8 -> sharded [4][32, 8]
    wgate_full: np.ndarray,            # [32, 32] int8 -> sharded [4][8, 32]
    wup_full: np.ndarray,              # [32, 32] int8 -> sharded [4][8, 32]
    wdown_full: np.ndarray,            # [32, 32] int8 -> sharded [4][32, 8]
    scales: Dict[str, Tuple[int, int]] = None,
) -> Dict[str, Any]:
    """Compile complete 4-chip tensor-parallel Transformer layer and generate
    bit-exact golden checkpoints for all 4 ranks (verified identical after AllReduces).
    """
    T, D = x_q88.shape
    assert (T, D) == (4, 32)
    if scales is None:
        scales = {
            "qkv":   (1, 2),   # INT32 -> Q8.8
            "score": (1, 2),   # Q@K^T INT32 -> Q8.8 logits
            "oproj": (1, 3),   # AllReduce INT32 -> Q8.8
            "ffn":   (1, 2),   # Gate/Up INT32 -> Q8.8
            "down":  (1, 3),   # AllReduce INT32 -> Q8.8
        }

    # -------------------------------------------------------------------------
    # 1. Bit-Exact Distributed Golden Computation Across All 4 Ranks
    # -------------------------------------------------------------------------
    rms1_q88 = np.zeros((T, D), dtype=np.int16)
    rms1_i8 = np.zeros((T, D), dtype=np.int8)
    for t in range(T):
        for g in range(4):
            n8 = ref_rmsnorm(x_q88[t, g * 8:(g + 1) * 8].tolist(), gamma1_q88[g * 8:(g + 1) * 8].tolist())
            rms1_q88[t, g * 8:(g + 1) * 8] = n8
            i8_8, _ = ref_vconv_q2i8(n8, 1, 4)
            rms1_i8[t, g * 8:(g + 1) * 8] = i8_8

    q_rope_all = np.zeros((4, T, 8), dtype=np.int16)
    k_rope_all = np.zeros((4, T, 8), dtype=np.int16)
    v_q88_all = np.zeros((4, T, 8), dtype=np.int16)
    attn_p_all = np.zeros((4, T, 8), dtype=np.int16)
    ctx_q88_all = np.zeros((4, T, 8), dtype=np.int16)
    o_partial_all = np.zeros((4, T, D), dtype=np.int32)

    for r in range(4):
        wq_r = wq_full[r * 8:(r + 1) * 8, :]
        wk_r = wk_full[r * 8:(r + 1) * 8, :]
        wv_r = wv_full[r * 8:(r + 1) * 8, :]
        wo_r = wo_full[:, r * 8:(r + 1) * 8]

        q_i8_r = np.zeros((T, 8), dtype=np.int8)
        k_i8_r = np.zeros((T, 8), dtype=np.int8)
        for t in range(T):
            q_q = _eval_requant_8(ref_gemm_int(rms1_i8[t], wq_r).tolist(), *scales["qkv"])
            k_q = _eval_requant_8(ref_gemm_int(rms1_i8[t], wk_r).tolist(), *scales["qkv"])
            v_q = _eval_requant_8(ref_gemm_int(rms1_i8[t], wv_r).tolist(), *scales["qkv"])
            qr = ref_rope(q_q, rope_lut[t])
            kr = ref_rope(k_q, rope_lut[t])
            q_rope_all[r, t] = qr
            k_rope_all[r, t] = kr
            v_q88_all[r, t] = v_q
            q_i8_r[t], _ = ref_vconv_q2i8(qr, 1, 4)
            k_i8_r[t], _ = ref_vconv_q2i8(kr, 1, 4)

        for t in range(T):
            # Score[t, 0..3] = Q_rot_i8[t] @ K_rot_i8[0..3]^T
            s4 = ref_gemm_int(q_i8_r[t], k_i8_r).tolist()  # [4]
            s4_q, _, _ = ref_vrequant(s4, [0, 0, 0, 0], *scales["score"], False)
            # Pad upper 4 lanes with -32000 for 8-lane hardware softmax
            s8_q = s4_q + [-32000, -32000, -32000, -32000]
            p8_q = ref_softmax(s8_q)
            attn_p_all[r, t] = p8_q
            # Quantize P[t, 0..3] to INT8 (>> 1 so 256 -> 127), then hardware bcast via E_j * 2 -> Q8.8
            p8_i8, _ = ref_vconv_q2i8(p8_q, 1, 1)  # P_i8 in [0..127]
            ctx_acc = [0] * 8
            for j in range(T):
                # E_j selects p8_i8[j] into 8 lanes; requant(mult=2, shift=0) restores Q8.8 scale
                pbcast = _eval_requant_8([int(p8_i8[j])] * 8, 2, 0)
                prod = ref_vmul(pbcast, v_q88_all[r, j].tolist())
                ctx_acc = ref_vadd(ctx_acc, prod)
            ctx_q88_all[r, t] = ctx_acc
            ctx_i8, _ = ref_vconv_q2i8(ctx_acc, 1, 4)
            o_partial_all[r, t] = ref_gemm_int(np.asarray(ctx_i8, dtype=np.int8), wo_r)

    # Real 4-Chip PCS Ring AllReduce #1 (exact signed INT32 sum across 4 ranks)
    ar1_full = np.sum(o_partial_all.astype(np.int64), axis=0).astype(np.int32)  # [T, 32]
    h1_q88 = np.zeros((T, D), dtype=np.int16)
    rms2_q88 = np.zeros((T, D), dtype=np.int16)
    rms2_i8 = np.zeros((T, D), dtype=np.int8)
    for t in range(T):
        for g in range(4):
            oq = _eval_requant_8(ar1_full[t, g * 8:(g + 1) * 8].tolist(), *scales["oproj"])
            h1 = ref_vadd(x_q88[t, g * 8:(g + 1) * 8].tolist(), oq)
            h1_q88[t, g * 8:(g + 1) * 8] = h1
            n2 = ref_rmsnorm(h1, gamma2_q88[g * 8:(g + 1) * 8].tolist())
            rms2_q88[t, g * 8:(g + 1) * 8] = n2
            i8_2, _ = ref_vconv_q2i8(n2, 1, 4)
            rms2_i8[t, g * 8:(g + 1) * 8] = i8_2

    swiglu_all = np.zeros((4, T, 8), dtype=np.int16)
    down_partial_all = np.zeros((4, T, D), dtype=np.int32)
    for r in range(4):
        wg_r = wgate_full[r * 8:(r + 1) * 8, :]
        wu_r = wup_full[r * 8:(r + 1) * 8, :]
        wd_r = wdown_full[:, r * 8:(r + 1) * 8]
        for t in range(T):
            gq = _eval_requant_8(ref_gemm_int(rms2_i8[t], wg_r).tolist(), *scales["ffn"])
            uq = _eval_requant_8(ref_gemm_int(rms2_i8[t], wu_r).tolist(), *scales["ffn"])
            sw = ref_swiglu(gq, uq)
            swiglu_all[r, t] = sw
            sw_i8, _ = ref_vconv_q2i8(sw, 1, 4)
            down_partial_all[r, t] = ref_gemm_int(np.asarray(sw_i8, dtype=np.int8), wd_r)

    # Real 4-Chip PCS Ring AllReduce #2
    ar2_full = np.sum(down_partial_all.astype(np.int64), axis=0).astype(np.int32)
    final_y_q88 = np.zeros((T, D), dtype=np.int16)
    for t in range(T):
        for g in range(4):
            dq = _eval_requant_8(ar2_full[t, g * 8:(g + 1) * 8].tolist(), *scales["down"])
            final_y_q88[t, g * 8:(g + 1) * 8] = ref_vadd(h1_q88[t, g * 8:(g + 1) * 8].tolist(), dq)

    # -------------------------------------------------------------------------
    # 2. Emit Per-Rank BANG ISA Binaries + GDRAM Images + Golden Checkpoints
    # -------------------------------------------------------------------------
    # Constant broadcast selector matrices E_j[8, 32] (1 at col j, 0 elsewhere)
    e_sel_rows: List[Tuple[int, int, int, int]] = []
    for j in range(T):
        vec = [0] * 32
        vec[j] = 1
        row = pack_i8_row256(vec)
        for _ in range(8):
            e_sel_rows.append(row)  # 8 identical rows -> broadcasts element j to 8 lanes!

    bundles = {}
    for r in range(4):
        pb = ProgramBuilder(max_imem=2048)
        alloc = MemoryAllocator(gdram_words=8192, sram_words=2048, nram_rows=128, wram_rows=128)

        # Constants & Inputs in GDRAM
        zero_gdram = alloc.alloc_gdram_words("zero32", [0, 0, 0, 0])
        neg_mask_gdram = alloc.alloc_gdram_words("neg_mask", [pack_s16_vec8([-32000] * 8)[0]])
        x_gdram = alloc.alloc_gdram_words("x_q88", _pack_q88_matrix(x_q88))
        g1_gdram = alloc.alloc_gdram_words("gamma1", _pack_q88_vec(gamma1_q88))
        g2_gdram = alloc.alloc_gdram_words("gamma2", _pack_q88_vec(gamma2_q88))

        # Pack Sharded Weights to GDRAM (WRAM bank-organized)
        wq_rows, _, _ = _pack_weight_matrix_i8(wq_full[r * 8:(r + 1) * 8, :])
        wk_rows, _, _ = _pack_weight_matrix_i8(wk_full[r * 8:(r + 1) * 8, :])
        wv_rows, _, _ = _pack_weight_matrix_i8(wv_full[r * 8:(r + 1) * 8, :])
        qkv_e_banks = alloc.pack_wram_matrix_to_gdram("qkv_e_w", wq_rows + wk_rows + wv_rows + e_sel_rows)  # 56 rows

        wo_rows, _, _ = _pack_weight_matrix_i8(wo_full[:, r * 8:(r + 1) * 8])  # 32 rows
        wo_banks = alloc.pack_wram_matrix_to_gdram("wo_w", wo_rows)

        wg_rows, _, _ = _pack_weight_matrix_i8(wgate_full[r * 8:(r + 1) * 8, :])
        wu_rows, _, _ = _pack_weight_matrix_i8(wup_full[r * 8:(r + 1) * 8, :])
        wd_rows, _, _ = _pack_weight_matrix_i8(wdown_full[:, r * 8:(r + 1) * 8])
        ffn_banks = alloc.pack_wram_matrix_to_gdram("ffn_w", wg_rows + wu_rows + wd_rows)  # 48 rows

        # Reserve GDRAM checkpoints
        cp_rms1 = alloc.reserve_gdram_words("cp_rms1", T * 8)
        cp_qrope = alloc.reserve_gdram_words("cp_qrope", T * 2)
        cp_krope = alloc.reserve_gdram_words("cp_krope", T * 2)
        cp_attnp = alloc.reserve_gdram_words("cp_attnp", T * 2)
        cp_ctx = alloc.reserve_gdram_words("cp_ctx", T * 2)
        cp_ar1 = alloc.reserve_gdram_words("cp_ar1", T * 16)
        cp_h1 = alloc.reserve_gdram_words("cp_h1", T * 8)
        cp_swi = alloc.reserve_gdram_words("cp_swi", T * 2)
        cp_ar2 = alloc.reserve_gdram_words("cp_ar2", T * 16)
        cp_y = alloc.reserve_gdram_words("cp_y", T * 8)

        # Shared SRAM buffers for the 2 real 4-chip PCS AllReduces (128 INT32 = 512 bytes each)
        sram_ar1_src = alloc.alloc_sram_bytes("ar1_src", 512)
        sram_ar1_dst = alloc.alloc_sram_bytes("ar1_dst", 512)
        sram_ar2_src = alloc.alloc_sram_bytes("ar2_src", 512)
        sram_ar2_dst = alloc.alloc_sram_bytes("ar2_dst", 512)

        # NRAM row allocation (128 rows total — well within budget!)
        zero_row = alloc.alloc_nram_rows("zero_row", 1)       # 0
        va_row = alloc.alloc_nram_rows("va_row", 1)           # 1
        vb_row = alloc.alloc_nram_rows("vb_row", 1)           # 2
        acc_row = alloc.alloc_nram_rows("acc_row", 1)         # 3
        rq0_row = alloc.alloc_nram_rows("rq0_row", 1)         # 4
        rq1_row = alloc.alloc_nram_rows("rq1_row", 1)         # 5
        tmp_row = alloc.alloc_nram_rows("tmp_row", 1)         # 6
        tmp2_row = alloc.alloc_nram_rows("tmp2_row", 1)       # 7
        rms_i8_rows = alloc.alloc_nram_rows("rms_i8", T)      # 8..11
        q_i8_rows = alloc.alloc_nram_rows("q_i8", T)          # 12..15
        k_i8_rows = alloc.alloc_nram_rows("k_i8", T)          # 16..19
        v_q_rows = alloc.alloc_nram_rows("v_q", T)            # 20..23
        p_i8_rows = alloc.alloc_nram_rows("p_i8", T)          # 24..27
        ctx_i8_rows = alloc.alloc_nram_rows("ctx_i8", T)      # 28..31
        swi_i8_rows = alloc.alloc_nram_rows("swi_i8", T)      # 32..35
        ctx_acc_row = alloc.alloc_nram_rows("ctx_acc", 1)     # 36

        # Initialize zero_row once
        pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, zero_row * 64, 4, comment="init_zero")

        # --- Stage 1: Pre-Attn RMSNorm + Q2I8 pack ---
        for t in range(T):
            for g in range(4):
                pb.memcpy_1d(MemSpace.GDRAM, x_gdram + (t * 4 + g) * 16, MemSpace.NRAM, va_row * 64, 2, comment=f"ld_x_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.GDRAM, g1_gdram + g * 16, MemSpace.NRAM, vb_row * 64, 2, comment=f"ld_g1_g{g}")
                pb.vfu_op(Opcode.OP_BANG_RMSNORM, va_row * 64, tmp_row * 64, src1_addr=vb_row * 64, comment=f"rms1_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, tmp_row * 64, MemSpace.GDRAM, cp_rms1 + (t * 4 + g) * 16, 2, comment=f"sv_rms1_t{t}_g{g}")
                pb.set_requant_cfg(1, 4, relu=False, comment="q2i8_sh4")
                pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, tmp_row * 64, tmp2_row * 64, comment=f"rms1_i8_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, tmp2_row * 64, MemSpace.NRAM, (rms_i8_rows + t) * 64 + g * 8, 1, comment=f"pk_rms1_t{t}_g{g}")

        # --- Stage 2 & 3: Load QKV+E weights -> Column-Parallel Q/K/V -> Hardware RoPE ---
        pb.load_wram_rows(MemSpace.GDRAM, qkv_e_banks, 0, 56, comment="qkv_e")
        pb.set_wram_pp(alloc.wram.flip(), comment="pp_qkv_e")

        for t in range(T):
            # Program per-token RoPE (cos, sin) LUT via OP_SET_CFG
            for k in range(4):
                c16, s16 = rope_lut[t][k]
                pb.set_vfu_lut_word(k, (c16 & 0xFFFF) | ((s16 & 0xFFFF) << 16), comment=f"rope_t{t}_k{k}")

            # Q proj + RoPE + Q2I8
            pb.gemm_tile(rms_i8_rows + t, 0, acc_row, num_oc=8, k_beats=1, comment=f"q_t{t}")
            _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, va_row, *scales["qkv"], f"q_t{t}")
            for k in range(4):
                c16, s16 = rope_lut[t][k]
                pb.set_vfu_lut_word(k, (c16 & 0xFFFF) | ((s16 & 0xFFFF) << 16), comment=f"rope_q_t{t}_k{k}")
            pb.vfu_op(Opcode.OP_BANG_ROPE, va_row * 64, tmp_row * 64, comment=f"qrope_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp_row * 64, MemSpace.GDRAM, cp_qrope + t * 16, 2, comment=f"sv_qr_t{t}")
            pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, (q_i8_rows + t) * 64, 4, comment=f"clr_qi8_t{t}")
            pb.set_requant_cfg(1, 4, relu=False, comment="q_i8_sh4")
            pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, tmp_row * 64, tmp2_row * 64, comment=f"qi8_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp2_row * 64, MemSpace.NRAM, (q_i8_rows + t) * 64, 1, comment=f"st_qi8_t{t}")

            # K proj + RoPE + Q2I8
            pb.gemm_tile(rms_i8_rows + t, 8, acc_row, num_oc=8, k_beats=1, comment=f"k_t{t}")
            _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, va_row, *scales["qkv"], f"k_t{t}")
            for k in range(4):
                c16, s16 = rope_lut[t][k]
                pb.set_vfu_lut_word(k, (c16 & 0xFFFF) | ((s16 & 0xFFFF) << 16), comment=f"rope_k_t{t}_k{k}")
            pb.vfu_op(Opcode.OP_BANG_ROPE, va_row * 64, tmp_row * 64, comment=f"krope_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp_row * 64, MemSpace.GDRAM, cp_krope + t * 16, 2, comment=f"sv_kr_t{t}")
            pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, (k_i8_rows + t) * 64, 4, comment=f"clr_ki8_t{t}")
            pb.set_requant_cfg(1, 4, relu=False, comment="k_i8_sh4")
            pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, tmp_row * 64, tmp2_row * 64, comment=f"ki8_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp2_row * 64, MemSpace.NRAM, (k_i8_rows + t) * 64, 1, comment=f"st_ki8_t{t}")

            # V proj -> v_q_rows + t
            pb.gemm_tile(rms_i8_rows + t, 16, acc_row, num_oc=8, k_beats=1, comment=f"v_t{t}")
            _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, v_q_rows + t, *scales["qkv"], f"v_t{t}")

        # --- Stage 4A: Load dynamic K_rot_i8[0..3] into Shadow WRAM -> Score -> Online Softmax ---
        for t in range(T):
            pb.memcpy_1d(MemSpace.NRAM, (k_i8_rows + t) * 64, MemSpace.WRAM, t * 8, 1, comment=f"k2wram_b0_t{t}")
            for b in range(1, 4):
                pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.WRAM, b * 1024 + t * 8, 1, comment=f"k2wram_b{b}_t{t}")
        pb.set_wram_pp(alloc.wram.flip(), comment="pp_k_score")

        for t in range(T):
            pb.gemm_tile(q_i8_rows + t, 0, acc_row, num_oc=4, k_beats=1, comment=f"score_t{t}")
            pb.set_requant_cfg(*scales["score"], relu=False, comment=f"sc_rq_t{t}")
            pb.vfu_op(Opcode.OP_BANG_VREQUANT, acc_row * 64, rq0_row * 64, src1_addr=zero_row * 64, comment=f"sc_q_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, rq0_row * 64, MemSpace.NRAM, va_row * 64, 1, comment=f"sc_lo_t{t}")
            pb.memcpy_1d(MemSpace.GDRAM, neg_mask_gdram, MemSpace.NRAM, va_row * 64 + 8, 1, comment=f"sc_hi_t{t}")
            pb.vfu_op(Opcode.OP_BANG_SOFTMAX, va_row * 64, tmp_row * 64, comment=f"smax_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp_row * 64, MemSpace.GDRAM, cp_attnp + t * 16, 2, comment=f"sv_p_t{t}")
            pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, (p_i8_rows + t) * 64, 4, comment=f"clr_pi8_t{t}")
            pb.set_requant_cfg(1, 1, relu=False, comment="p_q2i8_sh1")
            pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, tmp_row * 64, tmp2_row * 64, comment=f"pi8_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp2_row * 64, MemSpace.NRAM, (p_i8_rows + t) * 64, 1, comment=f"st_pi8_t{t}")

        # --- Stage 4B: Flip back to QKV+E WRAM (still resident!) -> Context = sum_j P[t,j] * V[j] ---
        pb.set_wram_pp(alloc.wram.flip(), comment="pp_restore_e")
        for t in range(T):
            pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, ctx_acc_row * 64, 2, comment=f"clr_ctx_t{t}")
            for j in range(T):
                # Hardware scalar broadcast of P[t,j] to 8 lanes using E_j at WRAM row 24 + j*8
                pb.gemm_tile(p_i8_rows + t, 24 + j * 8, acc_row, num_oc=8, k_beats=1, comment=f"bcast_p_t{t}_j{j}")
                _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, va_row, 2, 0, f"bp_t{t}_j{j}")
                pb.vfu_op(Opcode.OP_BANG_VMUL, va_row * 64, tmp_row * 64, src1_addr=(v_q_rows + j) * 64, comment=f"pv_mul_t{t}_j{j}")
                pb.vfu_op(Opcode.OP_BANG_VADD, ctx_acc_row * 64, ctx_acc_row * 64, src1_addr=tmp_row * 64, comment=f"pv_add_t{t}_j{j}")
            pb.memcpy_1d(MemSpace.NRAM, ctx_acc_row * 64, MemSpace.GDRAM, cp_ctx + t * 16, 2, comment=f"sv_ctx_t{t}")
            pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, (ctx_i8_rows + t) * 64, 4, comment=f"clr_ctxi8_t{t}")
            pb.set_requant_cfg(1, 4, relu=False, comment="ctx_q2i8_sh4")
            pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, ctx_acc_row * 64, tmp2_row * 64, comment=f"ctxi8_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp2_row * 64, MemSpace.NRAM, (ctx_i8_rows + t) * 64, 1, comment=f"st_ctxi8_t{t}")

        # --- Stage 5: Row-Parallel O-Proj -> Shared SRAM ---
        pb.load_wram_rows(MemSpace.GDRAM, wo_banks, 0, 32, comment="wo")
        pb.set_wram_pp(alloc.wram.flip(), comment="pp_wo")
        for t in range(T):
            for g in range(4):
                pb.gemm_tile(ctx_i8_rows + t, g * 8, acc_row, num_oc=8, k_beats=1, comment=f"wo_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, acc_row * 64, MemSpace.SRAM, sram_ar1_src + (t * 4 + g) * 32, 4, comment=f"o2sram_t{t}_g{g}")

        # --- Stage 6: REAL 4-Chip PCS Ring AllReduce #1 (128x INT32) ---
        pb.collective(CollOp.ALLREDUCE, sram_ar1_src, sram_ar1_dst, num_elems=128,
                      red_func=RedFunc.SUM, q88_mode=False, comment="PCS_ALLREDUCE_1_ATTN")

        # --- Stage 7 & 8A: Snapshot AR1 -> Requant + Residual Add #1 -> Post-Attn RMSNorm ---
        for t in range(T):
            for g in range(4):
                pb.memcpy_1d(MemSpace.SRAM, sram_ar1_dst + (t * 4 + g) * 32, MemSpace.NRAM, acc_row * 64, 4, comment=f"ld_ar1_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, acc_row * 64, MemSpace.GDRAM, cp_ar1 + (t * 4 + g) * 32, 4, comment=f"sv_ar1_t{t}_g{g}")
                _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, va_row, *scales["oproj"], f"oq_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.GDRAM, x_gdram + (t * 4 + g) * 16, MemSpace.NRAM, vb_row * 64, 2, comment=f"ld_res1_t{t}_g{g}")
                pb.vfu_op(Opcode.OP_BANG_VADD, va_row * 64, tmp_row * 64, src1_addr=vb_row * 64, comment=f"res1_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, tmp_row * 64, MemSpace.GDRAM, cp_h1 + (t * 4 + g) * 16, 2, comment=f"sv_h1_t{t}_g{g}")
                # Post-Attn RMSNorm
                pb.memcpy_1d(MemSpace.GDRAM, g2_gdram + g * 16, MemSpace.NRAM, vb_row * 64, 2, comment=f"ld_g2_g{g}")
                pb.vfu_op(Opcode.OP_BANG_RMSNORM, tmp_row * 64, va_row * 64, src1_addr=vb_row * 64, comment=f"rms2_t{t}_g{g}")
                pb.set_requant_cfg(1, 4, relu=False, comment="rms2_sh4")
                pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, va_row * 64, tmp2_row * 64, comment=f"rms2_i8_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, tmp2_row * 64, MemSpace.NRAM, (rms_i8_rows + t) * 64 + g * 8, 1, comment=f"pk_rms2_t{t}_g{g}")

        # --- Stage 8B & 9: Gate/Up + Hardware SwiGLU + Row-Parallel Down-Proj -> PCS AllReduce #2 ---
        pb.load_wram_rows(MemSpace.GDRAM, ffn_banks, 0, 48, comment="ffn_all")
        pb.set_wram_pp(alloc.wram.flip(), comment="pp_ffn")
        for t in range(T):
            pb.gemm_tile(rms_i8_rows + t, 0, acc_row, num_oc=8, k_beats=1, comment=f"gate_t{t}")
            _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, va_row, *scales["ffn"], f"gate_t{t}")
            pb.gemm_tile(rms_i8_rows + t, 8, acc_row, num_oc=8, k_beats=1, comment=f"up_t{t}")
            _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, vb_row, *scales["ffn"], f"up_t{t}")
            pb.vfu_op(Opcode.OP_BANG_SWIGLU, va_row * 64, tmp_row * 64, src1_addr=vb_row * 64, comment=f"swiglu_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp_row * 64, MemSpace.GDRAM, cp_swi + t * 16, 2, comment=f"sv_swi_t{t}")
            pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, (swi_i8_rows + t) * 64, 4, comment=f"clr_swii8_t{t}")
            pb.set_requant_cfg(1, 4, relu=False, comment="swi_sh4")
            pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, tmp_row * 64, tmp2_row * 64, comment=f"swii8_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, tmp2_row * 64, MemSpace.NRAM, (swi_i8_rows + t) * 64, 1, comment=f"st_swii8_t{t}")
            # Row-Parallel Down-Proj (WRAM rows 16..47) -> Shared SRAM
            for g in range(4):
                pb.gemm_tile(swi_i8_rows + t, 16 + g * 8, acc_row, num_oc=8, k_beats=1, comment=f"down_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, acc_row * 64, MemSpace.SRAM, sram_ar2_src + (t * 4 + g) * 32, 4, comment=f"d2sram_t{t}_g{g}")

        # --- Stage 9B: REAL 4-Chip PCS Ring AllReduce #2 (128x INT32) ---
        pb.collective(CollOp.ALLREDUCE, sram_ar2_src, sram_ar2_dst, num_elems=128,
                      red_func=RedFunc.SUM, q88_mode=False, comment="PCS_ALLREDUCE_2_FFN")

        # --- Stage 9C: Snapshot AR2 -> Requant + Residual Add #2 -> Final Transformer Output Y ---
        for t in range(T):
            for g in range(4):
                pb.memcpy_1d(MemSpace.SRAM, sram_ar2_dst + (t * 4 + g) * 32, MemSpace.NRAM, acc_row * 64, 4, comment=f"ld_ar2_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, acc_row * 64, MemSpace.GDRAM, cp_ar2 + (t * 4 + g) * 32, 4, comment=f"sv_ar2_t{t}_g{g}")
                _emit_rq8_to_q88(pb, acc_row, zero_row, rq0_row, rq1_row, va_row, *scales["down"], f"dq_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.GDRAM, cp_h1 + (t * 4 + g) * 16, MemSpace.NRAM, vb_row * 64, 2, comment=f"ld_h1_t{t}_g{g}")
                pb.vfu_op(Opcode.OP_BANG_VADD, va_row * 64, tmp_row * 64, src1_addr=vb_row * 64, comment=f"res2_t{t}_g{g}")
                pb.memcpy_1d(MemSpace.NRAM, tmp_row * 64, MemSpace.GDRAM, cp_y + (t * 4 + g) * 16, 2, comment=f"sv_y_t{t}_g{g}")

        pb.halt(f"TRANSFORMER_RANK{r}_DONE")

        golden_r = {
            "model": "distributed_4chip_transformer_layer",
            "rank": r,
            "checkpoints": {
                "rms1_q88":  {"gdram_byte_addr": cp_rms1,  "num_words": T * 8,  "dtype": "int16", "values": rms1_q88.reshape(-1).tolist()},
                "q_rope":    {"gdram_byte_addr": cp_qrope, "num_words": T * 2,  "dtype": "int16", "values": q_rope_all[r].reshape(-1).tolist()},
                "k_rope":    {"gdram_byte_addr": cp_krope, "num_words": T * 2,  "dtype": "int16", "values": k_rope_all[r].reshape(-1).tolist()},
                "attn_prob": {"gdram_byte_addr": cp_attnp, "num_words": T * 2,  "dtype": "int16", "values": attn_p_all[r].reshape(-1).tolist()},
                "attn_ctx":  {"gdram_byte_addr": cp_ctx,   "num_words": T * 2,  "dtype": "int16", "values": ctx_q88_all[r].reshape(-1).tolist()},
                "ar1_i32":   {"gdram_byte_addr": cp_ar1,   "num_words": T * 16, "dtype": "int32", "values": ar1_full.reshape(-1).tolist()},
                "h1_q88":    {"gdram_byte_addr": cp_h1,    "num_words": T * 8,  "dtype": "int16", "values": h1_q88.reshape(-1).tolist()},
                "swiglu":    {"gdram_byte_addr": cp_swi,   "num_words": T * 2,  "dtype": "int16", "values": swiglu_all[r].reshape(-1).tolist()},
                "ar2_i32":   {"gdram_byte_addr": cp_ar2,   "num_words": T * 16, "dtype": "int32", "values": ar2_full.reshape(-1).tolist()},
                "final_y":   {"gdram_byte_addr": cp_y,     "num_words": T * 8,  "dtype": "int16", "values": final_y_q88.reshape(-1).tolist()},
            },
        }
        bundles[f"rank{r}"] = _write_bundle(out_dir, pb, alloc, golden_r, prefix=f"rank{r}")
    return bundles
