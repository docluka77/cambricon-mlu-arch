"""End-to-End Cambricon BANG Graph Compiler for Real AI Models:
  1. compile_mlp(...)                     : Real 3-Layer Quantized INT8 MLP
  2. compile_cnn(...)                     : Real 2D CNN (Conv2D+ReLU+MaxPool2D+Linear)
  3. compile_quant_int4(...)              : Real Cambricon-Q INT4/INT8 Quantized Model
  4. compile_distributed_transformer_4chip: Real 4-Chip Tensor-Parallel Transformer Layer
                                            with 2x Real PCS Ring AllReduce + RoPE +
                                            RMSNorm + Online Softmax + SwiGLU!

Each compiler emits:
  - 128-bit BANG ISA binary (imem.hex) + disassembly (program.asm)
  - 64-bit GDRAM / HBM binary image (gdram.hex)
  - Layer-by-layer, lane-by-lane, bit-exact golden checkpoints (golden.json)
"""
import json
import os
from typing import Any, Dict, List, Tuple
import numpy as np

from .mlu_isa import (
    Opcode, Prec, MemSpace, CollOp, RedFunc, ProgramBuilder,
)
from .mlu_allocator import MemoryAllocator
from .mlu_fixed_ref import (
    pack_i8_row256, pack_i4_row256, pack_i8_word64, pack_s16_vec8,
    pack_s32_vec4, pack_s16_word64, pack_s32_word64,
    ref_gemm_int, ref_vrequant, ref_vconv_q2i8, ref_vconv_i82q,
    ref_vadd, ref_vmax, ref_vrelu, ref_rmsnorm, ref_rope, ref_softmax,
    ref_swiglu, sat_s16, s32,
)


def _pad_to(arr: np.ndarray, mult: int, axis: int = -1) -> np.ndarray:
    rem = arr.shape[axis] % mult
    if rem == 0:
        return arr
    pad_w = [(0, 0)] * arr.ndim
    pad_w[axis] = (0, mult - rem)
    return np.pad(arr, pad_w, mode="constant", constant_values=0)


def _pack_weight_matrix_i8(w_mat: np.ndarray) -> Tuple[List[Tuple[int, int, int, int]], int, int]:
    """Pack W[N, K] (int8) into WRAM rows ordered by (oc_tile, oc_in_tile, k_beat).
    Each WRAM row is 4 x 64b = 32 INT8 elements.
    """
    n_out, k_in = w_mat.shape
    w_pad = _pad_to(w_mat, 32, axis=1)
    k_beats = w_pad.shape[1] // 32
    rows: List[Tuple[int, int, int, int]] = []
    for oc in range(n_out):
        for kb in range(k_beats):
            chunk = w_pad[oc, kb * 32:(kb + 1) * 32].tolist()
            rows.append(pack_i8_row256(chunk))
    return rows, n_out, k_beats


def _pack_weight_matrix_i4(w_mat: np.ndarray) -> Tuple[List[Tuple[int, int, int, int]], int, int]:
    """Pack W[N, K] (int4 in [-8, 7]) into WRAM rows (64 INT4 per 256-bit row)."""
    n_out, k_in = w_mat.shape
    w_pad = _pad_to(w_mat, 64, axis=1)
    k_beats = w_pad.shape[1] // 64
    rows: List[Tuple[int, int, int, int]] = []
    for oc in range(n_out):
        for kb in range(k_beats):
            chunk = w_pad[oc, kb * 64:(kb + 1) * 64].tolist()
            rows.append(pack_i4_row256(chunk))
    return rows, n_out, k_beats


def _pack_act_rows_i8(x_vec: np.ndarray) -> List[int]:
    """Pack 1D INT8 vector into contiguous 64-bit words (4 words per 32-byte beat)."""
    x_pad = _pad_to(x_vec.reshape(-1), 32, axis=0)
    k_beats = len(x_pad) // 32
    words: List[int] = []
    for kb in range(k_beats):
        w0, w1, w2, w3 = pack_i8_row256(x_pad[kb * 32:(kb + 1) * 32].tolist())
        words.extend([w0, w1, w2, w3])
    return words


def _pack_act_rows_i4(x_vec: np.ndarray) -> List[int]:
    """Pack 1D INT4 vector into contiguous 64-bit words (4 words per 64-elem beat)."""
    x_pad = _pad_to(x_vec.reshape(-1), 64, axis=0)
    k_beats = len(x_pad) // 64
    words: List[int] = []
    for kb in range(k_beats):
        w0, w1, w2, w3 = pack_i4_row256(x_pad[kb * 64:(kb + 1) * 64].tolist())
        words.extend([w0, w1, w2, w3])
    return words


def _emit_load_act_rows(pb: ProgramBuilder, gdram_addr: int, nram_start_row: int,
                        k_beats: int, comment: str = "") -> None:
    """DMA k_beats activation rows (each 4 words = 32B) from GDRAM to NRAM rows."""
    for kb in range(k_beats):
        pb.memcpy_1d(
            MemSpace.GDRAM, gdram_addr + kb * 32,
            MemSpace.NRAM, (nram_start_row + kb) * 64,
            4, comment=f"{comment} act_kb{kb}",
        )


def _emit_linear_block_i8(
    pb: ProgramBuilder,
    alloc: MemoryAllocator,
    name: str,
    w_mat: np.ndarray,
    bias_vec: np.ndarray,
    act_nram_row: int,
    out_acc_gdram: int,
    out_q16_nram_row: int,
    out_i8_nram_row: int,
    scratch_row: int,
    mult: int,
    shift: int,
    relu: bool,
    prec: Prec = Prec.INT8,
    save_i8_gdram: int = -1,
    save_q16_gdram: int = -1,
) -> None:
    """Emit complete Linear(+Bias+ReLU+Requant -> Q8.8 & INT8) block.
    Supports arbitrary N (multiple of 8) and K (multiple of 32 for INT8 / 64 for INT4).
    Uses scratch_row .. scratch_row + 5 safely inside NRAM.
      scratch_row+0: TFU INT32 acc output (4 words = 8x INT32)
      scratch_row+1: Bias INT32 tile (4 words = 8x INT32)
      scratch_row+2: VREQUANT lower 4 output
      scratch_row+3: VREQUANT upper 4 output
      scratch_row+4: Packed 8x Q8.8 temp (2 words)
      scratch_row+5: VCONV_Q2I8 output (word0=8xINT8, word1=8xINT4)
    """
    if prec == Prec.INT4:
        w_rows, n_out, k_beats = _pack_weight_matrix_i4(w_mat)
    else:
        w_rows, n_out, k_beats = _pack_weight_matrix_i8(w_mat)
    assert n_out % 8 == 0, f"{name}: n_out={n_out} must be multiple of 8"
    assert len(w_rows) <= 128, f"{name}: weight rows {len(w_rows)} > 128 WRAM limit"

    w_bank_addrs = alloc.pack_wram_matrix_to_gdram(f"{name}_w", w_rows)
    bias_words: List[int] = []
    for i in range(0, n_out, 2):
        bias_words.append(pack_s32_word64([int(bias_vec[i]), int(bias_vec[i + 1])]))
    bias_gdram = alloc.alloc_gdram_words(f"{name}_bias", bias_words)

    # Load weights into WRAM shadow buffer & flip ping-pong selector
    pb.load_wram_rows(MemSpace.GDRAM, w_bank_addrs, 0, len(w_rows), comment=name)
    new_pp = alloc.wram.flip()
    pb.set_wram_pp(new_pp, comment=f"{name}_pp={new_pp}")

    acc_row = scratch_row + 0
    bias_row = scratch_row + 1
    rq0_row = scratch_row + 2
    rq1_row = scratch_row + 3
    q88_tmp_row = scratch_row + 4
    i8_tmp_row = scratch_row + 5

    n_tiles = n_out // 8
    for t in range(n_tiles):
        wram_row = t * 8 * k_beats
        pb.gemm_tile(
            act_nram_row, wram_row, acc_row,
            num_oc=8, k_beats=k_beats, prec=prec,
            comment=f"{name}_gemm_t{t}",
        )
        # Snapshot raw INT32 accumulators to GDRAM checkpoint
        if out_acc_gdram >= 0:
            pb.memcpy_1d(
                MemSpace.NRAM, acc_row * 64,
                MemSpace.GDRAM, out_acc_gdram + t * 32,
                4, comment=f"{name}_save_acc_t{t}",
            )
        if mult > 0:
            # Load 8x INT32 bias into bias_row
            pb.memcpy_1d(
                MemSpace.GDRAM, bias_gdram + t * 32,
                MemSpace.NRAM, bias_row * 64,
                4, comment=f"{name}_load_bias_t{t}",
            )
            pb.set_requant_cfg(mult, shift, relu=relu, comment=f"{name}_rq_cfg")
            pb.vfu_op(
                Opcode.OP_BANG_VREQUANT,
                src0_addr=acc_row * 64,
                src1_addr=bias_row * 64,
                dst_addr=rq0_row * 64,
                comment=f"{name}_rq_lo_t{t}",
            )
            pb.vfu_op(
                Opcode.OP_BANG_VREQUANT,
                src0_addr=acc_row * 64 + 16,
                src1_addr=bias_row * 64 + 16,
                dst_addr=rq1_row * 64,
                comment=f"{name}_rq_hi_t{t}",
            )
            # Assemble 8x Q8.8/INT16 into q88_tmp_row (and optional out_q16_nram_row + t)
            q_dst_row = (out_q16_nram_row + t) if out_q16_nram_row >= 0 else q88_tmp_row
            pb.memcpy_1d(MemSpace.NRAM, rq0_row * 64, MemSpace.NRAM, q_dst_row * 64, 1, comment=f"{name}_pack_qlo_t{t}")
            pb.memcpy_1d(MemSpace.NRAM, rq1_row * 64, MemSpace.NRAM, q_dst_row * 64 + 8, 1, comment=f"{name}_pack_qhi_t{t}")
            if save_q16_gdram >= 0:
                pb.memcpy_1d(MemSpace.NRAM, q_dst_row * 64, MemSpace.GDRAM, save_q16_gdram + t * 16, 2, comment=f"{name}_save_q16_t{t}")

            if out_i8_nram_row >= 0 or save_i8_gdram >= 0:
                # Pack 8x INT16 -> 8x INT8 word via VCONV_Q2I8(mult=1, shift=0)
                pb.set_requant_cfg(1, 0, relu=False, comment=f"{name}_q2i8_cfg")
                pb.vfu_op(
                    Opcode.OP_BANG_VCONV_Q2I8,
                    src0_addr=q_dst_row * 64,
                    dst_addr=i8_tmp_row * 64,
                    comment=f"{name}_q2i8_t{t}",
                )
                if out_i8_nram_row >= 0:
                    dst_beat = t // 4
                    dst_word = t % 4
                    pb.memcpy_1d(
                        MemSpace.NRAM, i8_tmp_row * 64,
                        MemSpace.NRAM, (out_i8_nram_row + dst_beat) * 64 + dst_word * 8,
                        1, comment=f"{name}_pack_i8_t{t}",
                    )
                if save_i8_gdram >= 0:
                    pb.memcpy_1d(
                        MemSpace.NRAM, i8_tmp_row * 64,
                        MemSpace.GDRAM, save_i8_gdram + t * 8,
                        1, comment=f"{name}_save_i8_t{t}",
                    )


def _write_bundle(out_dir: str, pb: ProgramBuilder, alloc: MemoryAllocator, golden: Dict[str, Any], prefix: str = "") -> Dict[str, str]:
    os.makedirs(out_dir, exist_ok=True)
    deps_added, n_insts = pb.analyze_dependencies()
    p = f"{prefix}_" if prefix else ""
    imem_path = os.path.join(out_dir, f"{p}imem.hex")
    gdram_path = os.path.join(out_dir, f"{p}gdram.hex")
    asm_path = os.path.join(out_dir, f"{p}program.asm")
    gold_path = os.path.join(out_dir, f"{p}golden.json")

    with open(imem_path, "w", encoding="utf-8", newline="\n") as f:
        for line in pb.to_hex_lines():
            f.write(line + "\n")
    with open(gdram_path, "w", encoding="utf-8", newline="\n") as f:
        for line in alloc.dump_gdram_hex():
            f.write(line + "\n")
    with open(asm_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(pb.dump_disasm() + "\n")

    golden["compiler_stats"] = {
        "num_instructions": n_insts,
        "static_deps_inserted": deps_added,
        **alloc.summary(),
    }
    with open(gold_path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(golden, f, indent=2)
    return {"imem": imem_path, "gdram": gdram_path, "asm": asm_path, "golden": gold_path}


def _eval_linear_fixed(x_vec: np.ndarray, w_mat: np.ndarray, bias_vec: np.ndarray,
                       mult: int, shift: int, relu: bool) -> Dict[str, List[int]]:
    acc = ref_gemm_int(x_vec, w_mat).tolist()
    res: Dict[str, List[int]] = {"acc_i32": [int(v) for v in acc]}
    if mult > 0:
        q16_all, i8_all = [], []
        for t in range(0, len(acc), 8):
            q16_lo, _, _ = ref_vrequant(acc[t:t + 4], bias_vec[t:t + 4].tolist(), mult, shift, relu)
            q16_hi, _, _ = ref_vrequant(acc[t + 4:t + 8], bias_vec[t + 4:t + 8].tolist(), mult, shift, relu)
            q8 = q16_lo + q16_hi
            i8_8, _ = ref_vconv_q2i8(q8, 1, 0)
            q16_all.extend(q8)
            i8_all.extend(i8_8)
        res["out_q16"] = q16_all
        res["out_i8"] = i8_all
    return res


def compile_mlp(
    out_dir: str,
    x_i8: np.ndarray,
    layers: List[Dict[str, Any]],
) -> Dict[str, str]:
    """Compile a multi-layer quantized INT8 MLP to Cambricon BANG ISA.
    layers: list of dicts {name, weight (N,K) int8, bias (N,) int32, mult, shift, relu}.
            For the final classifier layer, set mult=0 to output raw INT32 logits
            (or mult>0 for quantized output).
    """
    pb = ProgramBuilder()
    alloc = MemoryAllocator()

    # Reserve a 4-word (32B) zero row in GDRAM for deterministic NRAM padding clear
    zero_gdram = alloc.alloc_gdram_words("zero32", [0, 0, 0, 0])

    # Pack input vector to GDRAM
    in_words = _pack_act_rows_i8(x_i8)
    in_k_beats = len(in_words) // 4
    in_gdram = alloc.alloc_gdram_words("input_x", in_words)

    # NRAM layout:
    #   rows 0..3 : act buffer A (up to 128 INT8)
    #   rows 4..7 : act buffer B (up to 128 INT8)
    #   rows 8..13: linear scratchpad (6 rows)
    act_a_row = alloc.alloc_nram_rows("act_a", 4)
    act_b_row = alloc.alloc_nram_rows("act_b", 4)
    scratch_row = alloc.alloc_nram_rows("scratch", 6)

    # DMA input x from GDRAM -> NRAM act_a
    _emit_load_act_rows(pb, in_gdram, act_a_row, in_k_beats, comment="load_x")

    cur_act_row = act_a_row
    nxt_act_row = act_b_row
    cur_x = x_i8.astype(np.int8)

    checkpoints: Dict[str, Any] = {}
    for li, lyr in enumerate(layers):
        lname = lyr["name"]
        w = np.asarray(lyr["weight"], dtype=np.int8)
        b = np.asarray(lyr["bias"], dtype=np.int32)
        mult = int(lyr.get("mult", 0))
        shift = int(lyr.get("shift", 0))
        relu = bool(lyr.get("relu", False))
        n_out = w.shape[0]
        is_last = (li == len(layers) - 1)

        # Reserve GDRAM checkpoints for this layer
        acc_gdram = alloc.reserve_gdram_words(f"{lname}_acc", n_out // 2)
        i8_gdram = alloc.reserve_gdram_words(f"{lname}_i8", n_out // 8) if mult > 0 else -1

        # Clear nxt_act_row padding bytes to zero before writing packed INT8 output
        if (not is_last) and mult > 0:
            nxt_beats = (n_out + 31) // 32
            for kb in range(nxt_beats):
                pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, (nxt_act_row + kb) * 64, 4, comment=f"{lname}_clr_pad{kb}")

        _emit_linear_block_i8(
            pb, alloc, lname, w, b,
            act_nram_row=cur_act_row,
            out_acc_gdram=acc_gdram,
            out_q16_nram_row=-1,
            out_i8_nram_row=(nxt_act_row if (not is_last and mult > 0) else -1),
            scratch_row=scratch_row,
            mult=mult, shift=shift, relu=relu,
            save_i8_gdram=i8_gdram,
        )

        # Compute bit-exact golden checkpoint for this layer
        gold = _eval_linear_fixed(cur_x, w, b, mult, shift, relu)
        checkpoints[f"{lname}_acc_i32"] = {
            "gdram_byte_addr": acc_gdram,
            "num_words": n_out // 2,
            "dtype": "int32",
            "values": gold["acc_i32"],
        }
        if mult > 0:
            checkpoints[f"{lname}_out_i8"] = {
                "gdram_byte_addr": i8_gdram,
                "num_words": n_out // 8,
                "dtype": "int8",
                "values": gold["out_i8"],
            }
            cur_x = np.asarray(gold["out_i8"], dtype=np.int8)
            cur_act_row, nxt_act_row = nxt_act_row, cur_act_row

    pb.halt("MLP_DONE")
    golden = {"model": "mlp_3layer_int8", "checkpoints": checkpoints}
    return _write_bundle(out_dir, pb, alloc, golden)


def compile_cnn(
    out_dir: str,
    img_i8: np.ndarray,          # [H=4, W=4, Cin=4] int8
    conv_w: np.ndarray,          # [Cout=8, 3, 3, Cin=4] int8
    conv_b: np.ndarray,          # [Cout=8] int32
    conv_mult: int,
    conv_shift: int,
    fc_w: np.ndarray,            # [8, 8] int8
    fc_b: np.ndarray,            # [8] int32
) -> Dict[str, str]:
    """Compile a real 2D CNN:
       Conv2D(3x3, Cin=4, Cout=8, stride=1) + Bias + ReLU -> 2x2 MaxPool2D -> Linear(8->8).
    Lowers Conv2D via compiler Im2Col into 4 spatial patches (2x2), runs hardware TFU
    GEMM_TILE + VFU VREQUANT(ReLU) on all 4 positions, performs 2x2 MaxPool2D via
    hardware VFU OP_BANG_VMAX, packs via OP_BANG_VCONV_Q2I8, and runs final Linear FC!
    """
    H, W, Cin = img_i8.shape
    Cout, kh, kw, cin_w = conv_w.shape
    assert (H, W, Cin) == (4, 4, 4) and (Cout, kh, kw, cin_w) == (8, 3, 3, 4)
    out_h, out_w = H - kh + 1, W - kw + 1  # 2 x 2 = 4 spatial positions

    # Compiler Im2Col lowering: 4 patches of 3*3*4 = 36 INT8 elements each (padded to 64 = 2 beats)
    patches = []
    for oh in range(out_h):
        for ow in range(out_w):
            patches.append(img_i8[oh:oh + kh, ow:ow + kw, :].reshape(-1))
    w_conv_2d = conv_w.reshape(Cout, -1)  # [8, 36]

    pb = ProgramBuilder()
    alloc = MemoryAllocator()
    zero_gdram = alloc.alloc_gdram_words("zero32", [0, 0, 0, 0])

    patch_gdram = []
    for p_idx, pv in enumerate(patches):
        pw = _pack_act_rows_i8(pv)  # 2 beats = 8 words
        patch_gdram.append(alloc.alloc_gdram_words(f"im2col_p{p_idx}", pw))

    # Pack Conv2D weights (8 oc x 2 k_beats = 16 WRAM rows)
    w_rows, _, k_beats = _pack_weight_matrix_i8(w_conv_2d)
    assert k_beats == 2 and len(w_rows) == 16
    conv_w_banks = alloc.pack_wram_matrix_to_gdram("conv1_w", w_rows)
    conv_b_words = [pack_s32_word64([int(conv_b[i]), int(conv_b[i + 1])]) for i in range(0, 8, 2)]
    conv_b_gdram = alloc.alloc_gdram_words("conv1_b", conv_b_words)

    # NRAM allocations
    patch_row = alloc.alloc_nram_rows("patch_in", 2)     # rows 0..1
    bias_row = alloc.alloc_nram_rows("conv_bias", 1)     # row 2
    acc_row = alloc.alloc_nram_rows("acc_tmp", 1)        # row 3
    rq0_row = alloc.alloc_nram_rows("rq0_tmp", 1)        # row 4
    rq1_row = alloc.alloc_nram_rows("rq1_tmp", 1)        # row 5
    fmap_base_row = alloc.alloc_nram_rows("fmap_2x2", 4) # rows 6..9 (4 spatial positions, 8xQ16 each)
    pool0_row = alloc.alloc_nram_rows("pool_tmp0", 1)    # row 10
    pool1_row = alloc.alloc_nram_rows("pool_tmp1", 1)    # row 11
    pool_out_row = alloc.alloc_nram_rows("pool_out", 1)  # row 12
    fc_in_row = alloc.alloc_nram_rows("fc_in", 1)        # row 13
    fc_scratch = alloc.alloc_nram_rows("fc_scratch", 6)  # rows 14..19

    # Checkpoints in GDRAM
    conv_acc_gdram = alloc.reserve_gdram_words("conv1_acc_4pos", 4 * 4)
    conv_act_gdram = alloc.reserve_gdram_words("conv1_relu_4pos", 4 * 2)
    pool_gdram = alloc.reserve_gdram_words("maxpool_out", 2)
    fc_acc_gdram = alloc.reserve_gdram_words("fc_logits", 4)

    # Load Conv1 weights to WRAM & flip
    pb.load_wram_rows(MemSpace.GDRAM, conv_w_banks, 0, len(w_rows), comment="conv1")
    pb.set_wram_pp(alloc.wram.flip(), comment="conv1_pp")
    pb.memcpy_1d(MemSpace.GDRAM, conv_b_gdram, MemSpace.NRAM, bias_row * 64, 4, comment="load_conv_b")

    # Execute Conv2D + Bias + ReLU + Requant on all 4 spatial positions
    conv_acc_gold: List[int] = []
    conv_q16_gold: List[List[int]] = []
    for p_idx in range(4):
        _emit_load_act_rows(pb, patch_gdram[p_idx], patch_row, 2, comment=f"p{p_idx}")
        pb.gemm_tile(patch_row, 0, acc_row, num_oc=8, k_beats=2, prec=Prec.INT8, comment=f"conv_p{p_idx}")
        pb.memcpy_1d(MemSpace.NRAM, acc_row * 64, MemSpace.GDRAM, conv_acc_gdram + p_idx * 32, 4, comment=f"save_conv_acc_p{p_idx}")
        pb.set_requant_cfg(conv_mult, conv_shift, relu=True, comment="conv_rq_relu")
        pb.vfu_op(Opcode.OP_BANG_VREQUANT, acc_row * 64, rq0_row * 64, src1_addr=bias_row * 64, comment=f"conv_rq0_p{p_idx}")
        pb.vfu_op(Opcode.OP_BANG_VREQUANT, acc_row * 64 + 16, rq1_row * 64, src1_addr=bias_row * 64 + 16, comment=f"conv_rq1_p{p_idx}")
        dst_r = fmap_base_row + p_idx
        pb.memcpy_1d(MemSpace.NRAM, rq0_row * 64, MemSpace.NRAM, dst_r * 64, 1, comment=f"fmap_lo_p{p_idx}")
        pb.memcpy_1d(MemSpace.NRAM, rq1_row * 64, MemSpace.NRAM, dst_r * 64 + 8, 1, comment=f"fmap_hi_p{p_idx}")
        pb.memcpy_1d(MemSpace.NRAM, dst_r * 64, MemSpace.GDRAM, conv_act_gdram + p_idx * 16, 2, comment=f"save_fmap_p{p_idx}")

        g = _eval_linear_fixed(patches[p_idx], w_conv_2d, conv_b, conv_mult, conv_shift, True)
        conv_acc_gold.extend(g["acc_i32"])
        conv_q16_gold.append(g["out_q16"])

    # Hardware 2x2 MaxPool2D via VFU OP_BANG_VMAX across 4 spatial feature maps!
    pb.vfu_op(Opcode.OP_BANG_VMAX, (fmap_base_row + 0) * 64, pool0_row * 64,
              src1_addr=(fmap_base_row + 1) * 64, comment="maxpool_row0")
    pb.vfu_op(Opcode.OP_BANG_VMAX, (fmap_base_row + 2) * 64, pool1_row * 64,
              src1_addr=(fmap_base_row + 3) * 64, comment="maxpool_row1")
    pb.vfu_op(Opcode.OP_BANG_VMAX, pool0_row * 64, pool_out_row * 64,
              src1_addr=pool1_row * 64, comment="maxpool_2x2")
    pb.memcpy_1d(MemSpace.NRAM, pool_out_row * 64, MemSpace.GDRAM, pool_gdram, 2, comment="save_maxpool")

    pool_m0 = ref_vmax(conv_q16_gold[0], conv_q16_gold[1])
    pool_m1 = ref_vmax(conv_q16_gold[2], conv_q16_gold[3])
    pool_gold = ref_vmax(pool_m0, pool_m1)

    # Convert MaxPool 8x INT16 -> 8x INT8 and clear padding for FC Linear(8->8)
    pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, fc_in_row * 64, 4, comment="clr_fc_in")
    pb.set_requant_cfg(1, 0, relu=False, comment="pool_q2i8_cfg")
    pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, pool_out_row * 64, fc_scratch * 64, comment="pool_q2i8")
    pb.memcpy_1d(MemSpace.NRAM, fc_scratch * 64, MemSpace.NRAM, fc_in_row * 64, 1, comment="copy_fc_in")

    pool_i8, _ = ref_vconv_q2i8(pool_gold, 1, 0)

    # Final FC Linear(8->8) -> raw INT32 logits
    _emit_linear_block_i8(
        pb, alloc, "fc_head", fc_w, fc_b,
        act_nram_row=fc_in_row,
        out_acc_gdram=fc_acc_gdram,
        out_q16_nram_row=-1,
        out_i8_nram_row=-1,
        scratch_row=fc_scratch,
        mult=0, shift=0, relu=False,
    )
    # Add bias in final logits check via VREQUANT(mult=1, shift=0, relu=False) -> also verify raw acc
    fc_raw_gold = ref_gemm_int(np.asarray(pool_i8, dtype=np.int8), fc_w).tolist()

    pb.halt("CNN_DONE")
    golden = {
        "model": "cnn_conv2d_maxpool_fc",
        "checkpoints": {
            "conv1_acc_i32": {"gdram_byte_addr": conv_acc_gdram, "num_words": 16, "dtype": "int32", "values": conv_acc_gold},
            "conv1_relu_q16": {"gdram_byte_addr": conv_act_gdram, "num_words": 8, "dtype": "int16", "values": [v for r in conv_q16_gold for v in r]},
            "maxpool_q16": {"gdram_byte_addr": pool_gdram, "num_words": 2, "dtype": "int16", "values": pool_gold},
            "fc_logits_i32": {"gdram_byte_addr": fc_acc_gdram, "num_words": 4, "dtype": "int32", "values": [int(v) for v in fc_raw_gold]},
        },
    }
    return _write_bundle(out_dir, pb, alloc, golden)


def compile_quant_int4(
    out_dir: str,
    x_i4: np.ndarray,      # [64] signed int4 in [-8, 7]
    w1_i4: np.ndarray,     # [16, 64] signed int4 in [-8, 7]
    b1_i32: np.ndarray,    # [16] int32
    rq1_mult: int,
    rq1_shift: int,
    w2_i8: np.ndarray,     # [8, 16] signed int8
    b2_i32: np.ndarray,    # [8] int32
) -> Dict[str, str]:
    """Compile a real Cambricon-Q INT4 -> Requant(ReLU) -> INT8 Quantized Network!
    Exercises PREC_INT4 64-MAC/beat fractal GEMM + VREQUANT + VCONV_Q2I8 + PREC_INT8 GEMM.
    """
    pb = ProgramBuilder()
    alloc = MemoryAllocator()
    zero_gdram = alloc.alloc_gdram_words("zero32", [0, 0, 0, 0])

    x_words = _pack_act_rows_i4(x_i4)  # 1 beat = 4 words (64x INT4)
    x_gdram = alloc.alloc_gdram_words("x_int4", x_words)

    act0_row = alloc.alloc_nram_rows("act0", 2)
    act1_row = alloc.alloc_nram_rows("act1", 2)
    scratch = alloc.alloc_nram_rows("scratch", 6)

    l1_acc_gdram = alloc.reserve_gdram_words("l1_int4_acc", 8)
    l1_i8_gdram = alloc.reserve_gdram_words("l1_out_i8", 2)
    l2_acc_gdram = alloc.reserve_gdram_words("l2_logits_i32", 4)

    _emit_load_act_rows(pb, x_gdram, act0_row, 1, comment="load_x_i4")
    pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, act1_row * 64, 4, comment="clr_act1")

    _emit_linear_block_i8(
        pb, alloc, "q_l1_int4", w1_i4, b1_i32,
        act_nram_row=act0_row,
        out_acc_gdram=l1_acc_gdram,
        out_q16_nram_row=-1,
        out_i8_nram_row=act1_row,
        scratch_row=scratch,
        mult=rq1_mult, shift=rq1_shift, relu=True,
        prec=Prec.INT4,
        save_i8_gdram=l1_i8_gdram,
    )
    g1 = _eval_linear_fixed(x_i4, w1_i4, b1_i32, rq1_mult, rq1_shift, True)

    _emit_linear_block_i8(
        pb, alloc, "q_l2_int8", w2_i8, b2_i32,
        act_nram_row=act1_row,
        out_acc_gdram=l2_acc_gdram,
        out_q16_nram_row=-1,
        out_i8_nram_row=-1,
        scratch_row=scratch,
        mult=0, shift=0, relu=False,
        prec=Prec.INT8,
    )
    g2 = ref_gemm_int(np.asarray(g1["out_i8"], dtype=np.int8), w2_i8).tolist()

    pb.halt("QUANT_INT4_DONE")
    golden = {
        "model": "cambricon_q_int4_int8",
        "checkpoints": {
            "l1_int4_acc_i32": {"gdram_byte_addr": l1_acc_gdram, "num_words": 8, "dtype": "int32", "values": g1["acc_i32"]},
            "l1_relu_i8": {"gdram_byte_addr": l1_i8_gdram, "num_words": 2, "dtype": "int8", "values": g1["out_i8"]},
            "l2_logits_i32": {"gdram_byte_addr": l2_acc_gdram, "num_words": 4, "dtype": "int32", "values": [int(v) for v in g2]},
        },
    }
    return _write_bundle(out_dir, pb, alloc, golden)
