#!/usr/bin/env python3
"""Real AI Model Training/Construction, BANG ISA Compilation, and Bit-Exact
Hardware GDRAM vs PyTorch/NumPy/Fixed-Point Verifier.

Models:
  1. mlp_3layer        : PyTorch-trained 3-layer MLP (32 -> 16 -> 16 -> 8) INT8
  2. cnn_2d            : Real 2D CNN (Conv2D 3x3 + Bias + ReLU + 2x2 MaxPool + FC)
  3. quant_int4        : Cambricon-Q Mixed INT4 (64->16) + INT8 (16->8) Quantized Net
  4. transformer_4chip : 4-Chip Megatron Tensor-Parallel Transformer Decoder Layer
                         (RMSNorm -> QKV -> RoPE -> Softmax Attn -> O-Proj ->
                          PCS AllReduce#1 -> Residual -> RMSNorm -> SwiGLU ->
                          Down-Proj -> PCS AllReduce#2 -> Residual)
"""
import argparse
import json
import math
import os
import sys
import numpy as np
import torch
import torch.nn as nn

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if REPO_ROOT not in sys.path:
    sys.path.insert(0, REPO_ROOT)

from compiler.mlu_compiler import compile_mlp, compile_cnn, compile_quant_int4
from compiler.mlu_transformer_compiler import compile_distributed_transformer_4chip
from compiler.mlu_fixed_ref import unpack_s32_words, unpack_s16_words, unpack_i8_words


def _choose_requant_shift(max_abs_acc: int, target_max: int = 96) -> tuple:
    """Pick integer shift so max_abs_acc >> shift fits cleanly inside [-target_max, target_max]."""
    sh = 0
    while (max_abs_acc >> sh) > target_max and sh < 20:
        sh += 1
    return 1, sh


def build_mlp_3layer(out_dir: str) -> dict:
    """Train a genuine 3-layer MLP in PyTorch, quantize to INT8, and compile to BANG ISA."""
    torch.manual_seed(42)
    np.random.seed(42)

    # Synthetic 8-class structured dataset (32-dim features, 256 samples)
    centers = torch.randn(8, 32) * 1.4
    xs, ys = [], []
    for c in range(8):
        for _ in range(32):
            xs.append(centers[c] + torch.randn(32) * 0.45)
            ys.append(c)
    X_train = torch.stack(xs)
    Y_train = torch.tensor(ys, dtype=torch.long)

    model = nn.Sequential(
        nn.Linear(32, 16),
        nn.ReLU(),
        nn.Linear(16, 16),
        nn.ReLU(),
        nn.Linear(16, 8),
    )
    opt = torch.optim.Adam(model.parameters(), lr=0.03)
    loss_fn = nn.CrossEntropyLoss()
    for _ in range(250):
        opt.zero_grad()
        loss = loss_fn(model(X_train), Y_train)
        loss.backward()
        opt.step()

    with torch.no_grad():
        fp32_preds = model(X_train).argmax(dim=1)
        fp32_acc = (fp32_preds == Y_train).float().mean().item()

        # Select test sample (class 3) and quantize activations & weights symmetrically
        sample_idx = 3 * 32 + 5
        x_fp = X_train[sample_idx]
        fp32_logits = model(x_fp.unsqueeze(0)).squeeze(0).numpy()

        def q_i8(t: torch.Tensor):
            mx = float(t.abs().max().item())
            sc = max(mx / 100.0, 1e-6)
            q = torch.clamp(torch.round(t / sc), -127, 127).to(torch.int8).numpy()
            return q, sc

        x_i8, sx = q_i8(x_fp)
        w1, sw1 = q_i8(model[0].weight)
        b1 = np.round(model[0].bias.numpy() / (sx * sw1)).astype(np.int32)
        acc1 = (w1.astype(np.int64) @ x_i8.astype(np.int64)) + b1
        m1, sh1 = _choose_requant_shift(int(np.abs(acc1).max()), 96)
        s1_out = sx * sw1 * (2 ** sh1) / m1

        w2, sw2 = q_i8(model[2].weight)
        b2 = np.round(model[2].bias.numpy() / (s1_out * sw2)).astype(np.int32)
        a1_sim = np.clip(np.maximum(acc1, 0) >> sh1, -128, 127).astype(np.int8)
        acc2 = (w2.astype(np.int64) @ a1_sim.astype(np.int64)) + b2
        m2, sh2 = _choose_requant_shift(int(np.abs(acc2).max()), 96)
        s2_out = s1_out * sw2 * (2 ** sh2) / m2

        w3, sw3 = q_i8(model[4].weight)
        b3 = np.zeros(8, dtype=np.int32)  # Raw INT32 logits check

    layers = [
        {"name": "fc1", "weight": w1, "bias": b1, "mult": m1, "shift": sh1, "relu": True},
        {"name": "fc2", "weight": w2, "bias": b2, "mult": m2, "shift": sh2, "relu": True},
        {"name": "fc3", "weight": w3, "bias": b3, "mult": 0,  "shift": 0,   "relu": False},
    ]
    bundle = compile_mlp(out_dir, x_i8, layers)
    with open(bundle["golden"], "r", encoding="utf-8") as f:
        g = json.load(f)
    hw_logits = np.array(g["checkpoints"]["fc3_acc_i32"]["values"], dtype=np.float64)
    fp_pred = int(np.argmax(fp32_logits))
    hw_pred = int(np.argmax(hw_logits))
    cos_sim = float(np.dot(fp32_logits, hw_logits) / (np.linalg.norm(fp32_logits) * np.linalg.norm(hw_logits) + 1e-9))
    g["pytorch_reference"] = {
        "train_fp32_accuracy": round(fp32_acc, 4),
        "true_label": int(Y_train[sample_idx].item()),
        "fp32_pred": fp_pred,
        "hw_int8_pred": hw_pred,
        "logits_cosine_sim": round(cos_sim, 5),
    }
    with open(bundle["golden"], "w", encoding="utf-8") as f:
        json.dump(g, f, indent=2)
    return g["pytorch_reference"]


def build_cnn_2d(out_dir: str) -> dict:
    """Construct real PyTorch 2D CNN (Conv2d 3x3 + ReLU + MaxPool2d 2x2 + Linear),
    quantize & compile to BANG ISA, and verify numerical agreement with PyTorch!
    """
    torch.manual_seed(101)
    rng = np.random.default_rng(101)
    img_i8 = rng.integers(-40, 41, size=(4, 4, 4), dtype=np.int8)
    conv_w = rng.integers(-16, 17, size=(8, 3, 3, 4), dtype=np.int8)
    conv_b = rng.integers(-64, 65, size=(8,), dtype=np.int32)
    fc_w = rng.integers(-16, 17, size=(8, 8), dtype=np.int8)
    fc_b = np.zeros(8, dtype=np.int32)

    # Independent PyTorch Conv2d + ReLU + MaxPool2d + Linear check
    with torch.no_grad():
        x_pt = torch.tensor(img_i8, dtype=torch.float32).permute(2, 0, 1).unsqueeze(0)  # [1,4,4,4]
        w_pt = torch.tensor(conv_w, dtype=torch.float32).permute(0, 3, 1, 2)            # [8,4,3,3]
        b_pt = torch.tensor(conv_b, dtype=torch.float32)
        c_out = torch.nn.functional.conv2d(x_pt, w_pt, b_pt)
        max_acc = int(c_out.abs().max().item())
        cm, csh = _choose_requant_shift(max_acc, 90)
        # Replicate rounding shift + ReLU + MaxPool2d in PyTorch
        c_rq = torch.floor((torch.relu(c_out) * cm + (1 << (csh - 1))) / (1 << csh)).clamp(-128, 127)
        p_out = torch.nn.functional.max_pool2d(c_rq, kernel_size=2).reshape(8)
        fc_pt = (torch.tensor(fc_w, dtype=torch.float32) @ p_out).numpy()

    bundle = compile_cnn(out_dir, img_i8, conv_w, conv_b, cm, csh, fc_w, fc_b)
    with open(bundle["golden"], "r", encoding="utf-8") as f:
        g = json.load(f)
    hw_fc = np.array(g["checkpoints"]["fc_logits_i32"]["values"], dtype=np.int64)
    pt_fc = np.round(fc_pt).astype(np.int64)
    assert np.array_equal(hw_fc, pt_fc), f"PyTorch CNN vs Fixed-Point mismatch: {hw_fc} vs {pt_fc}"
    g["pytorch_reference"] = {"pytorch_exact_match": True, "conv_shift": csh, "fc_logits": pt_fc.tolist()}
    with open(bundle["golden"], "w", encoding="utf-8") as f:
        json.dump(g, f, indent=2)
    return g["pytorch_reference"]


def build_quant_int4(out_dir: str) -> dict:
    """Build & verify Cambricon-Q INT4 (64->16) + INT8 (16->8) Quantized Network."""
    rng = np.random.default_rng(202)
    x_i4 = rng.integers(-8, 8, size=(64,), dtype=np.int8)
    w1_i4 = rng.integers(-8, 8, size=(16, 64), dtype=np.int8)
    b1_i32 = rng.integers(-32, 33, size=(16,), dtype=np.int32)
    w2_i8 = rng.integers(-24, 25, size=(8, 16), dtype=np.int8)
    b2_i32 = np.zeros(8, dtype=np.int32)

    with torch.no_grad():
        acc1 = torch.tensor(w1_i4, dtype=torch.int64) @ torch.tensor(x_i4, dtype=torch.int64) + torch.tensor(b1_i32, dtype=torch.int64)
        m1, sh1 = _choose_requant_shift(int(acc1.abs().max().item()), 90)
        a1 = ((torch.clamp(acc1, min=0) * m1 + (1 << (sh1 - 1))) >> sh1).clamp(-128, 127)
        pt_logits = (torch.tensor(w2_i8, dtype=torch.int64) @ a1).numpy()

    bundle = compile_quant_int4(out_dir, x_i4, w1_i4, b1_i32, m1, sh1, w2_i8, b2_i32)
    with open(bundle["golden"], "r", encoding="utf-8") as f:
        g = json.load(f)
    hw_logits = np.array(g["checkpoints"]["l2_logits_i32"]["values"], dtype=np.int64)
    assert np.array_equal(hw_logits, pt_logits), f"PyTorch INT4 mismatch: {hw_logits} vs {pt_logits}"
    g["pytorch_reference"] = {"pytorch_exact_match": True, "rq1_shift": sh1, "l2_logits": pt_logits.tolist()}
    with open(bundle["golden"], "w", encoding="utf-8") as f:
        json.dump(g, f, indent=2)
    return g["pytorch_reference"]


def build_transformer_4chip(out_dir: str) -> dict:
    """Build 4-Chip Megatron Tensor-Parallel Transformer Decoder Layer and cross-check
    fixed-point hardware pipeline against an independent PyTorch reference model!
    """
    rng = np.random.default_rng(303)
    T, D = 4, 32
    x_q88 = rng.integers(-384, 385, size=(T, D), dtype=np.int16)     # [-1.5, +1.5] in Q8.8
    gamma1 = rng.integers(200, 312, size=(D,), dtype=np.int16)       # ~[0.78, 1.22] in Q8.8
    gamma2 = rng.integers(200, 312, size=(D,), dtype=np.int16)

    # Real sinusoidal RoPE frequencies for positions t=0..3, 4 complex pairs
    rope_lut = []
    for t in range(T):
        pairs = []
        for k in range(4):
            theta = t / (10.0 ** (2.0 * k / 8.0))
            c = int(round(math.cos(theta) * 256.0))
            s = int(round(math.sin(theta) * 256.0))
            pairs.append((max(-256, min(256, c)), max(-256, min(256, s))))
        rope_lut.append(pairs)

    wq = rng.integers(-12, 13, size=(D, D), dtype=np.int8)
    wk = rng.integers(-12, 13, size=(D, D), dtype=np.int8)
    wv = rng.integers(-12, 13, size=(D, D), dtype=np.int8)
    wo = rng.integers(-12, 13, size=(D, D), dtype=np.int8)
    wgate = rng.integers(-12, 13, size=(D, D), dtype=np.int8)
    wup = rng.integers(-12, 13, size=(D, D), dtype=np.int8)
    wdown = rng.integers(-12, 13, size=(D, D), dtype=np.int8)

    bundles = compile_distributed_transformer_4chip(
        out_dir, x_q88, gamma1, gamma2, rope_lut,
        wq, wk, wv, wo, wgate, wup, wdown,
    )

    # Independent PyTorch floating-point check of the distributed Transformer layer
    with torch.no_grad():
        x_f = torch.tensor(x_q88, dtype=torch.float32) / 256.0
        g1_f = torch.tensor(gamma1, dtype=torch.float32) / 256.0
        g2_f = torch.tensor(gamma2, dtype=torch.float32) / 256.0

        def pt_rmsnorm8(x_t, g_t):
            xr = x_t.view(T, 4, 8)
            rms = torch.sqrt((xr * xr).mean(dim=-1, keepdim=True) + 1.0 / 256.0)
            return (xr / rms).view(T, D) * g_t

        def pt_rope8(h_t):
            out = h_t.clone()
            for t in range(T):
                for k in range(4):
                    c = rope_lut[t][k][0] / 256.0
                    s = rope_lut[t][k][1] / 256.0
                    x0, x1 = h_t[t, 2 * k].item(), h_t[t, 2 * k + 1].item()
                    out[t, 2 * k] = x0 * c - x1 * s
                    out[t, 2 * k + 1] = x0 * s + x1 * c
            return out

        n1 = pt_rmsnorm8(x_f, g1_f)
        # Match quantization scaling factors used in compiler
        # rms1 -> i8 (*16), GEMM (*1), qkv shift 2 (/4 -> in Q8.8 = *16/4 / 256)
        o_acc = torch.zeros(T, D)
        for r in range(4):
            q_r = pt_rope8((n1 * 16.0) @ torch.tensor(wq[r * 8:(r + 1) * 8], dtype=torch.float32).T / (4.0 * 256.0))
            k_r = pt_rope8((n1 * 16.0) @ torch.tensor(wk[r * 8:(r + 1) * 8], dtype=torch.float32).T / (4.0 * 256.0))
            v_r = (n1 * 16.0) @ torch.tensor(wv[r * 8:(r + 1) * 8], dtype=torch.float32).T / (4.0 * 256.0)
            sc = ((q_r * 16.0) @ (k_r * 16.0).T) / (4.0 * 256.0)
            p_r = torch.softmax(sc, dim=-1)
            ctx_r = p_r @ v_r
            o_acc += (ctx_r * 16.0) @ torch.tensor(wo[:, r * 8:(r + 1) * 8], dtype=torch.float32).T / (8.0 * 256.0)
        h1_f = x_f + o_acc
        n2 = pt_rmsnorm8(h1_f, g2_f)
        d_acc = torch.zeros(T, D)
        for r in range(4):
            gt = (n2 * 16.0) @ torch.tensor(wgate[r * 8:(r + 1) * 8], dtype=torch.float32).T / (4.0 * 256.0)
            up = (n2 * 16.0) @ torch.tensor(wup[r * 8:(r + 1) * 8], dtype=torch.float32).T / (4.0 * 256.0)
            sw = torch.nn.functional.silu(gt) * up
            d_acc += (sw * 16.0) @ torch.tensor(wdown[:, r * 8:(r + 1) * 8], dtype=torch.float32).T / (8.0 * 256.0)
        y_fp = (h1_f + d_acc).reshape(-1).numpy()

    with open(bundles["rank0"]["golden"], "r", encoding="utf-8") as f:
        g0 = json.load(f)
    y_hw = np.array(g0["checkpoints"]["final_y"]["values"], dtype=np.float64) / 256.0
    cos_sim = float(np.dot(y_fp, y_hw) / (np.linalg.norm(y_fp) * np.linalg.norm(y_hw) + 1e-9))
    max_abs_err = float(np.abs(y_fp - y_hw).max())
    summary = {
        "fp32_vs_fixed_cosine_sim": round(cos_sim, 5),
        "fp32_vs_fixed_max_abs_err": round(max_abs_err, 5),
        "rank0_insts": g0["compiler_stats"]["num_instructions"],
    }
    for r in range(4):
        gp = bundles[f"rank{r}"]["golden"]
        with open(gp, "r", encoding="utf-8") as f:
            gr = json.load(f)
        gr["pytorch_reference"] = summary
        with open(gp, "w", encoding="utf-8") as f:
            json.dump(gr, f, indent=2)
    return summary


def verify_gdram_dump(golden_path: str, dump_hex_path: str) -> dict:
    """Bit-exact per-layer, per-operator, per-lane verifier against RTL GDRAM dump."""
    with open(golden_path, "r", encoding="utf-8") as f:
        golden = json.load(f)
    raw_lines = []
    with open(dump_hex_path, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if s:
                raw_lines.append(s)

    checked_lanes = 0
    checked_layers = 0
    for cname, cp in golden["checkpoints"].items():
        w_start = cp["gdram_byte_addr"] >> 3
        n_w = cp["num_words"]
        slice_raw = raw_lines[w_start:w_start + n_w]
        if len(slice_raw) < n_w:
            raise AssertionError(f"{cname}: short dump {len(slice_raw)} < {n_w}")
        slice_w = []
        for wi, s in enumerate(slice_raw):
            if any(c in "xXzZ" for c in s):
                raise AssertionError(
                    f"X_DETECTED model={golden['model']} layer={cname} word={w_start + wi}: raw={s}"
                )
            slice_w.append(int(s, 16))
        dtype = cp["dtype"]
        if dtype == "int32":
            got = unpack_s32_words(slice_w)
        elif dtype == "int16":
            got = unpack_s16_words(slice_w)
        elif dtype == "int8":
            got = unpack_i8_words(slice_w)
        else:
            raise ValueError(f"Unknown dtype {dtype}")
        exp = cp["values"]
        assert len(got) >= len(exp), f"{cname}: short slice {len(got)} < {len(exp)}"
        got = got[:len(exp)]
        if got != exp:
            for idx, (gv, ev) in enumerate(zip(got, exp)):
                if gv != ev:
                    raise AssertionError(
                        f"BIT_MISMATCH model={golden['model']} layer={cname} lane={idx}: "
                        f"rtl={gv} (0x{gv & 0xFFFFFFFF:x}) exp={ev} (0x{ev & 0xFFFFFFFF:x})"
                    )
        checked_lanes += len(exp)
        checked_layers += 1

    res = {
        "model": golden["model"],
        "rank": golden.get("rank", 0),
        "layers_verified": checked_layers,
        "lanes_verified": checked_lanes,
        "bit_exact": True,
        "pytorch_ref": golden.get("pytorch_reference", {}),
    }
    print(f"MODEL_BIT_EXACT_PASS: {json.dumps(res)}")
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", type=str, default="", help="Build all 4 models into directory")
    ap.add_argument("--verify", nargs=2, metavar=("GOLDEN_JSON", "GDRAM_DUMP_HEX"))
    args = ap.parse_args()

    if args.build:
        os.makedirs(args.build, exist_ok=True)
        r_mlp = build_mlp_3layer(os.path.join(args.build, "mlp_3layer"))
        r_cnn = build_cnn_2d(os.path.join(args.build, "cnn_2d"))
        r_q4 = build_quant_int4(os.path.join(args.build, "quant_int4"))
        r_tf = build_transformer_4chip(os.path.join(args.build, "transformer_4chip"))
        print("BUILD_ALL_MODELS_OK:", json.dumps({
            "mlp_3layer": r_mlp,
            "cnn_2d": r_cnn,
            "quant_int4": r_q4,
            "transformer_4chip": r_tf,
        }, indent=2))
    elif args.verify:
        verify_gdram_dump(args.verify[0], args.verify[1])
    else:
        ap.print_help()
        sys.exit(2)


if __name__ == "__main__":
    main()
