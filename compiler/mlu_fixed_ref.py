"""Bit-Exact Fixed-Point Operator Reference Library matching Cambricon MLU RTL:
  - rtl/mlu_tfu_fractal_mac.sv (INT8 & INT4 tiled GEMM)
  - rtl/mlu_vfu_sfu_pipe.sv (VADD, VSUB, VMUL, VRELU, VMAX, VREQUANT,
    VCONV_Q2I8, VCONV_I82Q, RMSNORM with exact 48-entry ROM, ROPE,
    SOFTMAX with 6-segment PWL exp, SWIGLU with PWL sigmoid, QUANT_STAT)
  - rtl/mlu_programmable_soc.sv (4-chip Collective INT32 & Q8.8 sat16)
"""
from typing import List, Tuple
import numpy as np

# Exact 48-entry RMSNorm inverse-sqrt ROM from rtl/mlu_vfu_sfu_pipe.sv
_RMS_ROM = [
    (65536, 1957), (63579, 1791), (61788, 1648), (60140, 1523),
    (58617, 1412), (57205, 1316), (55889, 1228), (54661, 1151),
    (53510, 1081), (52429, 1018), (51411,  961), (50450,  909),
    (49541,  862), (48679,  818), (47861,  779), (47082,  741),
    (46341,  708), (45633,  676), (44957,  647), (44310,  619),
    (43691,  595), (43096,  571), (42525,  548), (41977,  528),
    (41449,  509), (40940,  490), (40450,  473), (39977,  457),
    (39520,  442), (39078,  427), (38651,  413), (38238,  401),
    (37837,  388), (37449,  376), (37073,  365), (36708,  355),
    (36353,  345), (36008,  335), (35673,  326), (35347,  317),
    (35030,  308), (34722,  301), (34421,  293), (34128,  285),
    (33843,  279), (33564,  272), (33292,  265), (33027,  259),
]


def sat_s16(v: int) -> int:
    if v > 32767:
        return 32767
    if v < -32768:
        return -32768
    return int(v)


def sat_s8(v: int) -> int:
    if v > 127:
        return 127
    if v < -128:
        return -128
    return int(v)


def sat_s4(v: int) -> int:
    if v > 7:
        return 7
    if v < -8:
        return -8
    return int(v)


def s32(v: int) -> int:
    v &= 0xFFFFFFFF
    return v - 0x100000000 if (v & 0x80000000) else v


def s16(v: int) -> int:
    v &= 0xFFFF
    return v - 0x10000 if (v & 0x8000) else v


def s8(v: int) -> int:
    v &= 0xFF
    return v - 0x100 if (v & 0x80) else v


def s4(v: int) -> int:
    v &= 0xF
    return v - 0x10 if (v & 0x8) else v


def arshift(val: int, sh: int) -> int:
    """SystemVerilog signed arithmetic right shift (>>>)."""
    if sh <= 0:
        return val
    return val >> sh


def c_div_trunc0(a: int, b: int) -> int:
    """SystemVerilog signed integer division truncating toward zero."""
    if b == 0:
        return 0
    sign = -1 if ((a < 0) ^ (b < 0)) else 1
    return sign * (abs(a) // abs(b))


# ---------------------------------------------------------------------------
# Bit Packing / Unpacking Helpers (64-bit GDRAM/SRAM/NRAM words)
# ---------------------------------------------------------------------------
def pack_i8_word64(vals: List[int]) -> int:
    assert len(vals) <= 8
    w = 0
    for i, v in enumerate(vals):
        w |= (int(v) & 0xFF) << (i * 8)
    return w


def pack_i4_word64(vals: List[int]) -> int:
    assert len(vals) <= 16
    w = 0
    for i, v in enumerate(vals):
        w |= (int(v) & 0xF) << (i * 4)
    return w


def pack_s16_word64(vals: List[int]) -> int:
    assert len(vals) <= 4
    w = 0
    for i, v in enumerate(vals):
        w |= (int(v) & 0xFFFF) << (i * 16)
    return w


def pack_s32_word64(vals: List[int]) -> int:
    assert len(vals) <= 2
    w = 0
    for i, v in enumerate(vals):
        w |= (int(v) & 0xFFFFFFFF) << (i * 32)
    return w


def pack_i8_row256(vec32: List[int]) -> Tuple[int, int, int, int]:
    padded = list(vec32) + [0] * (32 - len(vec32))
    return tuple(pack_i8_word64(padded[b * 8:(b + 1) * 8]) for b in range(4))


def pack_i4_row256(vec64: List[int]) -> Tuple[int, int, int, int]:
    padded = list(vec64) + [0] * (64 - len(vec64))
    return tuple(pack_i4_word64(padded[b * 16:(b + 1) * 16]) for b in range(4))


def pack_s16_vec8(vec8: List[int]) -> Tuple[int, int]:
    assert len(vec8) == 8
    return pack_s16_word64(vec8[:4]), pack_s16_word64(vec8[4:8])


def pack_s32_vec4(vec4: List[int]) -> Tuple[int, int]:
    assert len(vec4) == 4
    return pack_s32_word64(vec4[:2]), pack_s32_word64(vec4[2:4])


def unpack_s32_words(words: List[int]) -> List[int]:
    out = []
    for w in words:
        out.append(s32(w & 0xFFFFFFFF))
        out.append(s32((w >> 32) & 0xFFFFFFFF))
    return out


def unpack_s16_words(words: List[int]) -> List[int]:
    out = []
    for w in words:
        for k in range(4):
            out.append(s16((w >> (16 * k)) & 0xFFFF))
    return out


def unpack_i8_words(words: List[int]) -> List[int]:
    out = []
    for w in words:
        for k in range(8):
            out.append(s8((w >> (8 * k)) & 0xFF))
    return out


def unpack_i4_words(words: List[int]) -> List[int]:
    out = []
    for w in words:
        for k in range(16):
            out.append(s4((w >> (4 * k)) & 0xF))
    return out


# ---------------------------------------------------------------------------
# Bit-Exact VFU / SFU Operators (100% RTL Parity with rtl/mlu_vfu_sfu_pipe.sv)
# ---------------------------------------------------------------------------
def ref_vadd(a8: List[int], b8: List[int]) -> List[int]:
    return [sat_s16(s16(a8[i]) + s16(b8[i])) for i in range(8)]


def ref_vsub(a8: List[int], b8: List[int]) -> List[int]:
    return [sat_s16(s16(a8[i]) - s16(b8[i])) for i in range(8)]


def ref_vmul(a8: List[int], b8: List[int]) -> List[int]:
    return [sat_s16(arshift(s16(a8[i]) * s16(b8[i]), 8)) for i in range(8)]


def ref_vrelu(a8: List[int]) -> List[int]:
    return [0 if s16(a8[i]) < 0 else sat_s16(s16(a8[i])) for i in range(8)]


def ref_vmax(a8: List[int], b8: List[int]) -> List[int]:
    return [s16(a8[i]) if s16(a8[i]) >= s16(b8[i]) else s16(b8[i]) for i in range(8)]


def ref_pwl_exp_q88(d32: int) -> int:
    if d32 >= 0:
        y = 256
    elif d32 >= -256:
        y = 256 + arshift(162 * d32, 8)
    elif d32 >= -512:
        y = 94 + arshift(59 * (d32 + 256), 8)
    elif d32 >= -768:
        y = 35 + arshift(22 * (d32 + 512), 8)
    elif d32 >= -1024:
        y = 13 + arshift(8 * (d32 + 768), 8)
    elif d32 >= -1536:
        y = 5 + arshift(2 * (d32 + 1024), 8)
    else:
        y = 1
    return max(1, min(256, y))


def ref_pwl_sigmoid_q88(g_q88: int) -> int:
    g32 = s16(g_q88)
    ag = -g32 if g32 < 0 else g32
    if ag <= 256:
        pos = 128 + arshift(60 * ag, 8)
    elif ag <= 512:
        pos = 188 + arshift(38 * (ag - 256), 8)
    elif ag <= 1024:
        pos = 226 + arshift(25 * (ag - 512), 9)
    else:
        pos = 256
    return sat_s16((256 - pos) if g32 < 0 else pos)


def ref_softmax(a8: List[int]) -> List[int]:
    a = [s16(x) for x in a8]
    m = max(a)
    exps = [ref_pwl_exp_q88(x - m) for x in a]
    denom = max(1, sum(exps))
    return [min(256, (e << 8) // denom) for e in exps]


def ref_rope(a8: List[int], cos_sin_pairs: List[Tuple[int, int]]) -> List[int]:
    """cos_sin_pairs: 4 pairs of (cos_q88, sin_q88)."""
    out = [0] * 8
    for k in range(4):
        x0, x1 = s16(a8[2 * k]), s16(a8[2 * k + 1])
        c, sn = s16(cos_sin_pairs[k][0]), s16(cos_sin_pairs[k][1])
        out[2 * k] = sat_s16(arshift(x0 * c - x1 * sn, 8))
        out[2 * k + 1] = sat_s16(arshift(x0 * sn + x1 * c, 8))
    return out


def ref_rms_gain_q16(variance_q16: int) -> int:
    v = variance_q16 & 0xFFFFFFFF
    msb = 0
    for i in range(31):
        if (v >> i) & 1:
            msb = i
    half_exp = arshift(msb - 16, 1)
    if half_exp < 0:
        mantissa = (v << (-2 * half_exp)) & 0xFFFFFFFF
    else:
        mantissa = (v >> (2 * half_exp)) & 0xFFFFFFFF
    interval = ((mantissa >> 12) - 16) & 0x3F
    if interval < 48:
        base_c, slope_c = _RMS_ROM[interval]
    else:
        base_c, slope_c = 32768, 0
    interp = (slope_c * (mantissa & 0xFFF) + 2048) & 0xFFFFFF
    base_gain = (base_c - (interp >> 12)) & 0x1FFFFF
    if half_exp <= 0:
        return (base_gain << (-half_exp)) & 0x1FFFFF
    return ((base_gain + (1 << (half_exp - 1))) >> half_exp) & 0x1FFFFF


def ref_rmsnorm(a8: List[int], gamma8: List[int]) -> List[int]:
    sq_sum = 0
    for x in a8:
        ax = abs(s16(x)) & 0xFFFF
        sq_sum += ax * ax
    mean_sq = ((sq_sum >> 3) + 256) & 0xFFFFFFFF
    rsqrt = ref_rms_gain_q16(mean_sq)
    out = []
    for i in range(8):
        nx = arshift(s16(a8[i]) * rsqrt, 16)
        out.append(sat_s16(arshift(nx * s16(gamma8[i]), 8)))
    return out


def ref_swiglu(gate8: List[int], up8: List[int]) -> List[int]:
    out = []
    for i in range(8):
        g = s16(gate8[i])
        u = s16(up8[i])
        silu = arshift(g * ref_pwl_sigmoid_q88(g), 8)
        out.append(sat_s16(arshift(silu * u, 8)))
    return out


def ref_vrequant(acc4: List[int], bias4: List[int], mult: int, shift: int, relu: bool = False) -> Tuple[List[int], List[int], List[int]]:
    """Returns (q88_4, i8_4, i4_4) matching OP_BANG_VREQUANT bit-for-bit."""
    m = 1 if (mult & 0xFFFF) == 0 else (mult & 0xFFFF)
    sh = shift & 0x1F
    q16, q8, q4 = [], [], []
    for i in range(4):
        ab = s32(s32(acc4[i]) + s32(bias4[i]))
        if relu and ab < 0:
            ab = 0
        prod = ab * m
        rnd = (prod + (1 << (sh - 1))) if sh > 0 else prod
        val = arshift(rnd, sh)
        q16.append(sat_s16(val))
        q8.append(sat_s8(val))
        q4.append(sat_s4(val))
    return q16, q8, q4


def ref_vconv_q2i8(a8: List[int], mult: int, shift: int) -> Tuple[List[int], List[int]]:
    """Returns (i8_8, i4_8) matching OP_BANG_VCONV_Q2I8 bit-for-bit."""
    m = 1 if (mult & 0xFFFF) == 0 else (mult & 0xFFFF)
    sh = shift & 0x1F
    q8, q4 = [], []
    for i in range(8):
        p = s16(a8[i]) * m
        r = (p + (1 << (sh - 1))) if sh > 0 else p
        v = arshift(r, sh)
        q8.append(sat_s8(v))
        q4.append(sat_s4(v))
    return q8, q4


def ref_vconv_i82q(i8_8: List[int], mult: int = 256, shift: int = 0) -> List[int]:
    m = 256 if (mult & 0xFFFF) == 0 else (mult & 0xFFFF)
    sh = shift & 0x1F
    return [sat_s16(arshift(s8(i8_8[i]) * m, sh)) for i in range(8)]


def ref_gemm_int(x_vec: np.ndarray, w_mat: np.ndarray) -> np.ndarray:
    """Bit-exact INT32 dot product matching TFU INT8/INT4 MAC tree."""
    return (w_mat.astype(np.int64) @ x_vec.astype(np.int64)).astype(np.int32)
