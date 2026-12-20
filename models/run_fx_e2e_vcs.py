#!/usr/bin/env python3
"""Automated PyTorch torch.fx -> Cambricon BANG ISA End-to-End Compiler Suite.

Compiles 3 unmodified native PyTorch nn.Module architectures via torch.fx:
  1. FXResMLPNet   : Residual Skip-Connection MLP (Linear+ReLU -> Linear + Skip VADD -> ReLU -> Linear)
  2. FXConvPoolNet : 2D CNN (Conv2d 3x3 + ReLU + MaxPool2d 2x2 VMAX + Flatten + Linear)
  3. FXSwiGLUFFN   : LLaMA-Style Gated SwiGLU Block (down_proj(F.silu(gate(x)) * up(x)))

Each bundle emits 128-bit BANG ISA imem.hex + gdram.hex + bit-exact golden.json
ready for direct Synopsys VCS RTL execution on mlu_programmable_soc.
"""
import argparse
import json
import os
import sys
import torch
import torch.nn as nn
import torch.nn.functional as F

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if REPO_ROOT not in sys.path:
    sys.path.insert(0, REPO_ROOT)

from compiler.mlu_fx_frontend import compile_torch_module


class FXResMLPNet(nn.Module):
    """Residual Skip-Connection MLP exercising FusedLinearReLU + Hardware Residual VADD."""

    def __init__(self):
        super().__init__()
        self.fc1 = nn.Linear(32, 32)
        self.fc2 = nn.Linear(32, 32)
        self.fc3 = nn.Linear(32, 8, bias=False)

    def forward(self, x):
        h = F.relu(self.fc1(x))
        h = self.fc2(h) + x
        h = F.relu(h)
        return self.fc3(h)


class FXConvPoolNet(nn.Module):
    """Native PyTorch 2D CNN exercising FusedConv2dReLU (Im2Col) + Hardware MaxPool2d (VMAX) + Linear."""

    def __init__(self):
        super().__init__()
        self.net = nn.Sequential(
            nn.Conv2d(4, 8, kernel_size=3, stride=1, padding=0),
            nn.ReLU(),
            nn.MaxPool2d(kernel_size=2),
            nn.Flatten(),
            nn.Linear(8, 8, bias=False),
        )

    def forward(self, x):
        return self.net(x)


class FXSwiGLUFFN(nn.Module):
    """Native PyTorch LLaMA SwiGLU Gated-MLP exercising automatic F.silu(gate)*up -> OP_BANG_SWIGLU fusion."""

    def __init__(self):
        super().__init__()
        self.gate_proj = nn.Linear(32, 16, bias=False)
        self.up_proj = nn.Linear(32, 16, bias=False)
        self.down_proj = nn.Linear(16, 8, bias=False)

    def forward(self, x):
        return self.down_proj(F.silu(self.gate_proj(x)) * self.up_proj(x))


def build_all_fx_models(out_root: str) -> dict:
    os.makedirs(out_root, exist_ok=True)
    summary = {}

    # 1. Train FXResMLPNet in PyTorch on 8-class structured synthetic task, then auto-compile via torch.fx!
    torch.manual_seed(77)
    centers = torch.randn(8, 32) * 1.5
    xs, ys = [], []
    for c in range(8):
        for _ in range(24):
            xs.append(centers[c] + torch.randn(32) * 0.4)
            ys.append(c)
    X_tr = torch.stack(xs)
    Y_tr = torch.tensor(ys, dtype=torch.long)

    m_res = FXResMLPNet()
    opt = torch.optim.Adam(m_res.parameters(), lr=0.03)
    for _ in range(200):
        opt.zero_grad()
        loss = F.cross_entropy(m_res(X_tr), Y_tr)
        loss.backward()
        opt.step()

    r1 = compile_torch_module(m_res, X_tr[5 * 24 + 3].unsqueeze(0), os.path.join(out_root, "fx_resmlp"), "fx_resmlp")
    summary["fx_resmlp"] = {
        "fx_frontend": r1["golden"]["fx_frontend"],
        "pytorch_reference": r1["golden"]["pytorch_reference"],
        "compiler_stats": r1["golden"]["compiler_stats"],
    }

    # 2. Native PyTorch FXConvPoolNet
    torch.manual_seed(88)
    m_cnn = FXConvPoolNet()
    x_img = torch.randn(1, 4, 4, 4) * 1.2
    r2 = compile_torch_module(m_cnn, x_img, os.path.join(out_root, "fx_convpool"), "fx_convpool")
    summary["fx_convpool"] = {
        "fx_frontend": r2["golden"]["fx_frontend"],
        "pytorch_reference": r2["golden"]["pytorch_reference"],
        "compiler_stats": r2["golden"]["compiler_stats"],
    }

    # 3. Native PyTorch FXSwiGLUFFN (LLaMA Gated FFN -> hardware OP_BANG_SWIGLU!)
    torch.manual_seed(99)
    m_swi = FXSwiGLUFFN()
    with torch.no_grad():
        for p in m_swi.parameters():
            p.mul_(1.5)
    x_ffn = torch.randn(1, 32) * 0.9
    r3 = compile_torch_module(m_swi, x_ffn, os.path.join(out_root, "fx_swiglu_ffn"), "fx_swiglu_ffn")
    summary["fx_swiglu_ffn"] = {
        "fx_frontend": r3["golden"]["fx_frontend"],
        "pytorch_reference": r3["golden"]["pytorch_reference"],
        "compiler_stats": r3["golden"]["compiler_stats"],
    }

    print("FX_FRONTEND_BUILD_ALL_OK:", json.dumps(summary, indent=2))
    return summary


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", type=str, required=True, help="Output directory for compiled FX BANG bundles")
    args = ap.parse_args()
    build_all_fx_models(args.build)


if __name__ == "__main__":
    main()
