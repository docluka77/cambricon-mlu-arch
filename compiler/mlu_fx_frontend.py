"""Automated PyTorch torch.fx -> Cambricon BANG ISA Compiler Frontend.

Takes any unmodified PyTorch nn.Module built from supported ops:
  - nn.Linear / F.linear
  - nn.Conv2d (3x3 spatial Im2Col lowering)
  - nn.ReLU / F.relu / Tensor.relu
  - nn.MaxPool2d (2x2 hardware VFU OP_BANG_VMAX reduction)
  - nn.Flatten / torch.flatten
  - Residual skip-connection add (operator.add / torch.add -> OP_BANG_VADD)
  - SwiGLU gated FFN (F.silu(gate) * up -> fused hardware OP_BANG_SWIGLU)

Compilation Pipeline:
  Pass 1: torch.fx.symbolic_trace + FP32 activation calibration interpreter
  Pass 2: Graph-level operator fusion (Linear+ReLU, Conv2d+ReLU, SiLU*Mul->SwiGLU)
  Pass 3: Automatic PTQ INT8/Q8.8 scale alignment & (mult, shift) derivation
  Pass 4: Static NRAM/WRAM/GDRAM allocation + 128-bit BANG ISA codegen &
          bit-exact golden checkpoint emission for Synopsys VCS RTL verification.
"""
from dataclasses import dataclass, field
import json
import operator
import os
from typing import Any, Dict, List, Optional, Tuple

import numpy as np
import torch
import torch.fx as fx
import torch.nn as nn
import torch.nn.functional as F

from .mlu_allocator import MemoryAllocator
from .mlu_compiler import (
    _emit_linear_block_i8,
    _emit_load_act_rows,
    _eval_linear_fixed,
    _pack_act_rows_i8,
    _pack_weight_matrix_i8,
    _write_bundle,
)
from .mlu_fixed_ref import (
    pack_s32_word64,
    ref_gemm_int,
    ref_swiglu,
    ref_vadd,
    ref_vconv_q2i8,
    ref_vmax,
    ref_vrelu,
    ref_vrequant,
)
from .mlu_isa import MemSpace, Opcode, Prec, ProgramBuilder


class _CalibInterpreter(fx.Interpreter):
    """Run FP32 calibration pass over FX GraphModule, recording per-node stats."""

    def __init__(self, gm: fx.GraphModule):
        super().__init__(gm)
        self.node_outputs: Dict[str, torch.Tensor] = {}
        self.node_absmax: Dict[str, float] = {}

    def run_node(self, n: fx.Node) -> Any:
        res = super().run_node(n)
        if isinstance(res, torch.Tensor):
            t = res.detach().float()
            self.node_outputs[n.name] = t
            self.node_absmax[n.name] = float(t.abs().max().item())
        return res


@dataclass
class BangIRNode:
    op: str
    name: str
    inputs: List[str]
    module: Optional[nn.Module] = None
    attrs: Dict[str, Any] = field(default_factory=dict)


def _is_relu_node(node: fx.Node, modules: Dict[str, nn.Module]) -> bool:
    if node.op == "call_module" and isinstance(modules[str(node.target)], nn.ReLU):
        return True
    if node.op == "call_function" and node.target in (F.relu, torch.relu):
        return True
    if node.op == "call_method" and node.target == "relu":
        return True
    return False


def _is_silu_node(node: fx.Node, modules: Dict[str, nn.Module]) -> bool:
    if node.op == "call_module" and isinstance(modules[str(node.target)], nn.SiLU):
        return True
    if node.op == "call_function" and node.target in (F.silu, torch.nn.functional.silu):
        return True
    return False


def _is_flatten_node(node: fx.Node, modules: Dict[str, nn.Module]) -> bool:
    if node.op == "call_module" and isinstance(modules[str(node.target)], nn.Flatten):
        return True
    if node.op == "call_function" and node.target is torch.flatten:
        return True
    if node.op == "call_method" and node.target in ("flatten", "view", "reshape"):
        return True
    return False


def _is_add_node(node: fx.Node) -> bool:
    return (node.op == "call_function" and node.target in (operator.add, torch.add)) or (
        node.op == "call_method" and node.target == "add"
    )


def _is_mul_node(node: fx.Node) -> bool:
    return (node.op == "call_function" and node.target in (operator.mul, torch.mul)) or (
        node.op == "call_method" and node.target == "mul"
    )


def _fuse_fx_graph(gm: fx.GraphModule) -> Tuple[List[BangIRNode], str, Dict[str, int]]:
    """Pass 2: Lower torch.fx GraphModule into fused Cambricon BANG IR."""
    modules = dict(gm.named_modules())
    nodes = list(gm.graph.nodes)
    consumed: set = set()
    alias: Dict[str, str] = {}
    deferred_silu: Dict[str, str] = {}
    ir: List[BangIRNode] = []
    stats = {
        "fx_raw_nodes": len(nodes),
        "fused_linear_relu": 0,
        "fused_conv2d_relu": 0,
        "fused_swiglu": 0,
        "residual_adds": 0,
        "maxpool2d_ops": 0,
    }

    def resolve(n: fx.Node) -> str:
        cur = n.name
        while cur in alias:
            cur = alias[cur]
        return cur

    output_name = ""
    for node in nodes:
        if node.name in consumed:
            continue

        if node.op == "placeholder":
            ir.append(BangIRNode(op="input", name=node.name, inputs=[]))
            continue

        if node.op == "output":
            arg0 = node.args[0]
            output_name = resolve(arg0) if isinstance(arg0, fx.Node) else str(arg0)
            continue

        if _is_flatten_node(node, modules):
            src = resolve(node.args[0])
            alias[node.name] = src
            continue

        # Linear (+ optional fused ReLU)
        if node.op == "call_module" and isinstance(modules[str(node.target)], nn.Linear):
            mod = modules[str(node.target)]
            src = resolve(node.args[0])
            users = list(node.users.keys())
            if len(users) == 1 and _is_relu_node(users[0], modules):
                relu_n = users[0]
                consumed.add(relu_n.name)
                alias[relu_n.name] = node.name
                ir.append(BangIRNode(op="linear", name=node.name, inputs=[src], module=mod, attrs={"relu": True}))
                stats["fused_linear_relu"] += 1
            else:
                ir.append(BangIRNode(op="linear", name=node.name, inputs=[src], module=mod, attrs={"relu": False}))
            continue

        # Conv2d (+ optional fused ReLU)
        if node.op == "call_module" and isinstance(modules[str(node.target)], nn.Conv2d):
            mod = modules[str(node.target)]
            src = resolve(node.args[0])
            users = list(node.users.keys())
            if len(users) == 1 and _is_relu_node(users[0], modules):
                relu_n = users[0]
                consumed.add(relu_n.name)
                alias[relu_n.name] = node.name
                ir.append(BangIRNode(op="conv2d", name=node.name, inputs=[src], module=mod, attrs={"relu": True}))
                stats["fused_conv2d_relu"] += 1
            else:
                ir.append(BangIRNode(op="conv2d", name=node.name, inputs=[src], module=mod, attrs={"relu": False}))
            continue

        # MaxPool2d
        if (node.op == "call_module" and isinstance(modules[str(node.target)], nn.MaxPool2d)) or (
            node.op == "call_function" and node.target is F.max_pool2d
        ):
            src = resolve(node.args[0])
            ir.append(BangIRNode(op="maxpool2d", name=node.name, inputs=[src]))
            stats["maxpool2d_ops"] += 1
            continue

        # Defer SiLU when its sole user is Mul; emit fused OP_BANG_SWIGLU at the Mul node
        # so both gate_proj and up_proj strictly precede SwiGLU in topological order!
        if _is_silu_node(node, modules):
            users = list(node.users.keys())
            if len(users) == 1 and _is_mul_node(users[0]):
                deferred_silu[node.name] = resolve(node.args[0])
                continue

        if _is_mul_node(node):
            a0, a1 = node.args[0], node.args[1]
            if isinstance(a0, fx.Node) and a0.name in deferred_silu:
                gate_src = deferred_silu[a0.name]
                up_src = resolve(a1)
                ir.append(BangIRNode(op="swiglu", name=node.name, inputs=[gate_src, up_src]))
                stats["fused_swiglu"] += 1
                continue
            if isinstance(a1, fx.Node) and a1.name in deferred_silu:
                gate_src = deferred_silu[a1.name]
                up_src = resolve(a0)
                ir.append(BangIRNode(op="swiglu", name=node.name, inputs=[gate_src, up_src]))
                stats["fused_swiglu"] += 1
                continue

        # Residual Add (+ optional fused ReLU)
        if _is_add_node(node):
            lhs, rhs = resolve(node.args[0]), resolve(node.args[1])
            users = list(node.users.keys())
            if len(users) == 1 and _is_relu_node(users[0], modules):
                relu_n = users[0]
                consumed.add(relu_n.name)
                alias[relu_n.name] = node.name
                ir.append(BangIRNode(op="add", name=node.name, inputs=[lhs, rhs], attrs={"relu": True}))
            else:
                ir.append(BangIRNode(op="add", name=node.name, inputs=[lhs, rhs], attrs={"relu": False}))
            stats["residual_adds"] += 1
            continue

        # Standalone ReLU
        if _is_relu_node(node, modules):
            src = resolve(node.args[0])
            ir.append(BangIRNode(op="relu", name=node.name, inputs=[src]))
            continue

        raise NotImplementedError(f"Unsupported FX node: op={node.op} name={node.name} target={node.target}")

    stats["bang_ir_nodes"] = len(ir)
    return ir, output_name, stats


def _quant_sym_i8(t: np.ndarray, max_q: float = 96.0) -> Tuple[np.ndarray, float]:
    mx = float(np.abs(t).max())
    sc = max(mx / max_q, 1e-6)
    q = np.clip(np.round(t / sc), -127, 127).astype(np.int8)
    return q, sc


def _derive_mult_shift(ratio: float, shift: int = 12) -> Tuple[int, int]:
    """Approximate positive float ratio as mult / 2^shift with 16-bit unsigned mult."""
    sh = shift
    m = int(round(ratio * (1 << sh)))
    while m > 32767 and sh > 0:
        sh -= 1
        m = int(round(ratio * (1 << sh)))
    while m == 0 and sh < 20:
        sh += 1
        m = int(round(ratio * (1 << sh)))
    return max(1, min(65535, m)), sh


@dataclass
class _TensorSlot:
    name: str
    shape: Tuple[int, ...]
    scale: float
    # NRAM storage: either packed INT8 rows (32 elem/row) or Q16 rows (8 elem/row)
    i8_row: int = -1
    q16_row: int = -1
    i8_vals: Optional[np.ndarray] = None
    q16_vals: Optional[np.ndarray] = None


def compile_torch_module(
    model: nn.Module,
    example_input: torch.Tensor,
    out_dir: str,
    model_name: str = "fx_model",
) -> Dict[str, Any]:
    """Trace an unmodified PyTorch nn.Module via torch.fx, fuse operators,
    auto-quantize (PTQ INT8/Q8.8), allocate NRAM/WRAM/GDRAM, and emit
    runnable 128-bit BANG ISA binaries + bit-exact golden checkpoints.
    """
    model = model.eval()
    gm = fx.symbolic_trace(model)
    interp = _CalibInterpreter(gm)
    with torch.no_grad():
        fp32_out = interp.run(example_input).detach().float().reshape(-1).numpy()

    ir_nodes, output_name, fuse_stats = _fuse_fx_graph(gm)

    pb = ProgramBuilder(max_imem=2048)
    alloc = MemoryAllocator(gdram_words=8192, sram_words=2048, nram_rows=128, wram_rows=128)

    # Reserve NRAM row 0 as zero row so every tensor slot has row >= 1 (src1_addr >= 64)
    zero_gdram = alloc.alloc_gdram_words("zero32", [0, 0, 0, 0])
    alloc.alloc_nram_rows("zero_guard_row0", 1)
    scratch_row = alloc.alloc_nram_rows("fx_scratch", 6)

    slots: Dict[str, _TensorSlot] = {}
    checkpoints: Dict[str, Any] = {}

    # Track consumer ops so linear layers know whether downstream needs Q8.8 or residual alignment
    consumers: Dict[str, List[BangIRNode]] = {n.name: [] for n in ir_nodes}
    for n in ir_nodes:
        for inp in n.inputs:
            if inp in consumers:
                consumers[inp].append(n)

    def _clear_nram_rows(row_base: int, n_rows: int, tag: str) -> None:
        for r in range(n_rows):
            pb.memcpy_1d(MemSpace.GDRAM, zero_gdram, MemSpace.NRAM, (row_base + r) * 64, 4, comment=f"{tag}_clr{r}")

    def _ensure_q16_from_i8(slot: _TensorSlot, tag: str) -> None:
        """Promote a packed INT8 tensor slot into 8-lane INT16 (Q16) rows via VCONV_I82Q."""
        if slot.q16_row >= 0:
            return
        assert slot.i8_row >= 0 and slot.i8_vals is not None
        n_elem = int(slot.i8_vals.size)
        n_tiles = (n_elem + 7) // 8
        q_row = alloc.alloc_nram_rows(f"{slot.name}_q16", n_tiles)
        pb.set_requant_cfg(1, 0, relu=False, comment=f"{tag}_i82q_cfg")
        q_vals: List[int] = []
        i8_flat = slot.i8_vals.reshape(-1).tolist()
        for t in range(n_tiles):
            src_beat = t // 4
            src_word = t % 4
            # Copy 1 word (8x INT8) into scratch_row word 0, run VCONV_I82Q(mult=1, shift=0) -> exact INT16!
            pb.memcpy_1d(
                MemSpace.NRAM, (slot.i8_row + src_beat) * 64 + src_word * 8,
                MemSpace.NRAM, scratch_row * 64, 1, comment=f"{tag}_cp_i8_t{t}",
            )
            pb.vfu_op(
                Opcode.OP_BANG_VCONV_I82Q,
                src0_addr=scratch_row * 64,
                dst_addr=(q_row + t) * 64,
                comment=f"{tag}_i82q_t{t}",
            )
            chunk = i8_flat[t * 8:(t + 1) * 8]
            chunk += [0] * (8 - len(chunk))
            q_vals.extend([int(v) for v in chunk])
        slot.q16_row = q_row
        slot.q16_vals = np.asarray(q_vals[:n_elem], dtype=np.int16)

    for idx, node in enumerate(ir_nodes):
        is_last = (node.name == output_name) or (idx == len(ir_nodes) - 1)

        if node.op == "input":
            x_fp = example_input.detach().float().numpy()
            if x_fp.ndim == 4:
                # NCHW -> HWC image stored in GDRAM for Conv2d Im2Col
                x_hwc = np.transpose(x_fp[0], (1, 2, 0))
                x_i8, sx = _quant_sym_i8(x_hwc, max_q=90.0)
                slots[node.name] = _TensorSlot(name=node.name, shape=x_hwc.shape, scale=sx, i8_vals=x_i8)
            else:
                x_1d = x_fp.reshape(-1)
                x_i8, sx = _quant_sym_i8(x_1d, max_q=90.0)
                in_words = _pack_act_rows_i8(x_i8)
                k_beats = len(in_words) // 4
                in_gdram = alloc.alloc_gdram_words(f"{node.name}_x", in_words)
                in_row = alloc.alloc_nram_rows(f"{node.name}_nram", k_beats)
                _emit_load_act_rows(pb, in_gdram, in_row, k_beats, comment=f"load_{node.name}")
                slots[node.name] = _TensorSlot(name=node.name, shape=x_1d.shape, scale=sx, i8_row=in_row, i8_vals=x_i8)
            continue

        if node.op == "linear":
            src = slots[node.inputs[0]]
            mod = node.module
            assert isinstance(mod, nn.Linear)
            w_fp = mod.weight.detach().float().numpy()
            b_fp = mod.bias.detach().float().numpy() if mod.bias is not None else np.zeros(w_fp.shape[0], dtype=np.float32)
            w_i8, sw = _quant_sym_i8(w_fp, max_q=96.0)
            b_i32 = np.round(b_fp / (src.scale * sw)).astype(np.int32)
            n_out = w_i8.shape[0]
            relu = bool(node.attrs.get("relu", False))

            # Determine output representation required by downstream FX consumers
            my_cons = consumers.get(node.name, [])
            feeds_swiglu = any(c.op == "swiglu" for c in my_cons)
            add_cons = [c for c in my_cons if c.op == "add"]
            feeds_add = len(add_cons) > 0

            acc_gdram = alloc.reserve_gdram_words(f"{node.name}_acc", n_out // 2)

            if is_last and not relu:
                # Final classifier/output head: emit exact INT32 logits
                _emit_linear_block_i8(
                    pb, alloc, node.name, w_i8, b_i32,
                    act_nram_row=src.i8_row,
                    out_acc_gdram=acc_gdram,
                    out_q16_nram_row=-1,
                    out_i8_nram_row=-1,
                    scratch_row=scratch_row,
                    mult=0, shift=0, relu=False,
                )
                acc_gold = ref_gemm_int(src.i8_vals, w_i8).tolist()
                checkpoints[f"{node.name}_logits_i32"] = {
                    "gdram_byte_addr": acc_gdram,
                    "num_words": n_out // 2,
                    "dtype": "int32",
                    "values": [int(v) for v in acc_gold],
                }
                slots[node.name] = _TensorSlot(
                    name=node.name, shape=(n_out,), scale=src.scale * sw,
                    q16_vals=np.asarray(acc_gold, dtype=np.int64),
                )
            elif feeds_swiglu:
                # Downstream OP_BANG_SWIGLU requires Q8.8 (scale = 1/256)
                ratio = (src.scale * sw) * 256.0
                mult, shift = _derive_mult_shift(ratio, shift=12)
                out_scale = (src.scale * sw) * (1 << shift) / mult
                q_row = alloc.alloc_nram_rows(f"{node.name}_q88", n_out // 8)
                q_gdram = alloc.reserve_gdram_words(f"{node.name}_q88", n_out // 4)
                _emit_linear_block_i8(
                    pb, alloc, node.name, w_i8, b_i32,
                    act_nram_row=src.i8_row,
                    out_acc_gdram=acc_gdram,
                    out_q16_nram_row=q_row,
                    out_i8_nram_row=-1,
                    scratch_row=scratch_row,
                    mult=mult, shift=shift, relu=relu,
                    save_q16_gdram=q_gdram,
                )
                g = _eval_linear_fixed(src.i8_vals, w_i8, b_i32, mult, shift, relu)
                checkpoints[f"{node.name}_q88"] = {
                    "gdram_byte_addr": q_gdram, "num_words": n_out // 4,
                    "dtype": "int16", "values": g["out_q16"],
                }
                slots[node.name] = _TensorSlot(
                    name=node.name, shape=(n_out,), scale=out_scale,
                    q16_row=q_row, q16_vals=np.asarray(g["out_q16"], dtype=np.int16),
                )
            elif feeds_add:
                # Align linear output scale precisely to the residual skip branch scale!
                add_n = add_cons[0]
                other_name = add_n.inputs[1] if add_n.inputs[0] == node.name else add_n.inputs[0]
                target_scale = slots[other_name].scale
                ratio = (src.scale * sw) / target_scale
                mult, shift = _derive_mult_shift(ratio, shift=12)
                out_scale = target_scale
                q_row = alloc.alloc_nram_rows(f"{node.name}_res_q16", n_out // 8)
                q_gdram = alloc.reserve_gdram_words(f"{node.name}_q16", n_out // 4)
                _emit_linear_block_i8(
                    pb, alloc, node.name, w_i8, b_i32,
                    act_nram_row=src.i8_row,
                    out_acc_gdram=acc_gdram,
                    out_q16_nram_row=q_row,
                    out_i8_nram_row=-1,
                    scratch_row=scratch_row,
                    mult=mult, shift=shift, relu=relu,
                    save_q16_gdram=q_gdram,
                )
                g = _eval_linear_fixed(src.i8_vals, w_i8, b_i32, mult, shift, relu)
                checkpoints[f"{node.name}_q16"] = {
                    "gdram_byte_addr": q_gdram, "num_words": n_out // 4,
                    "dtype": "int16", "values": g["out_q16"],
                }
                slots[node.name] = _TensorSlot(
                    name=node.name, shape=(n_out,), scale=out_scale,
                    q16_row=q_row, q16_vals=np.asarray(g["out_q16"], dtype=np.int16),
                )
            else:
                # Standard hidden Linear(+ReLU) -> requantized INT8
                acc_sim = ref_gemm_int(src.i8_vals, w_i8) + b_i32
                max_acc = max(1, int(np.abs(acc_sim).max()))
                sh = 0
                while (max_acc >> sh) > 96 and sh < 20:
                    sh += 1
                mult, shift = 1, sh
                out_scale = (src.scale * sw) * (1 << shift) / mult
                nxt_beats = (n_out + 31) // 32
                i8_row = alloc.alloc_nram_rows(f"{node.name}_i8", nxt_beats)
                _clear_nram_rows(i8_row, nxt_beats, node.name)
                i8_gdram = alloc.reserve_gdram_words(f"{node.name}_i8", n_out // 8)
                _emit_linear_block_i8(
                    pb, alloc, node.name, w_i8, b_i32,
                    act_nram_row=src.i8_row,
                    out_acc_gdram=acc_gdram,
                    out_q16_nram_row=-1,
                    out_i8_nram_row=i8_row,
                    scratch_row=scratch_row,
                    mult=mult, shift=shift, relu=relu,
                    save_i8_gdram=i8_gdram,
                )
                g = _eval_linear_fixed(src.i8_vals, w_i8, b_i32, mult, shift, relu)
                checkpoints[f"{node.name}_out_i8"] = {
                    "gdram_byte_addr": i8_gdram, "num_words": n_out // 8,
                    "dtype": "int8", "values": g["out_i8"],
                }
                slots[node.name] = _TensorSlot(
                    name=node.name, shape=(n_out,), scale=out_scale,
                    i8_row=i8_row, i8_vals=np.asarray(g["out_i8"], dtype=np.int8),
                )
            continue

        if node.op == "add":
            # Residual skip-connection add via hardware VFU OP_BANG_VADD (+ optional OP_BANG_VRELU)
            lhs = slots[node.inputs[0]]
            rhs = slots[node.inputs[1]]
            _ensure_q16_from_i8(lhs, f"{node.name}_lhs")
            _ensure_q16_from_i8(rhs, f"{node.name}_rhs")
            n_elem = int(lhs.q16_vals.size)
            n_tiles = n_elem // 8
            relu = bool(node.attrs.get("relu", False))
            out_q_row = alloc.alloc_nram_rows(f"{node.name}_q16", n_tiles)
            nxt_beats = (n_elem + 31) // 32
            out_i8_row = alloc.alloc_nram_rows(f"{node.name}_i8", nxt_beats)
            _clear_nram_rows(out_i8_row, nxt_beats, node.name)
            q_gdram = alloc.reserve_gdram_words(f"{node.name}_q16", n_tiles * 2)
            i8_gdram = alloc.reserve_gdram_words(f"{node.name}_i8", n_elem // 8)

            # Determine safe right shift so residual sum fits [-127, 127] when converting to INT8
            sum_sim = lhs.q16_vals.astype(np.int32) + rhs.q16_vals.astype(np.int32)
            if relu:
                sum_sim = np.maximum(sum_sim, 0)
            sh_i8 = 0
            while (int(np.abs(sum_sim).max()) >> sh_i8) > 100 and sh_i8 < 8:
                sh_i8 += 1

            q_gold_all: List[int] = []
            i8_gold_all: List[int] = []
            for t in range(n_tiles):
                add_dst = scratch_row if relu else (out_q_row + t)
                pb.vfu_op(
                    Opcode.OP_BANG_VADD,
                    src0_addr=(lhs.q16_row + t) * 64,
                    src1_addr=(rhs.q16_row + t) * 64,
                    dst_addr=add_dst * 64,
                    comment=f"{node.name}_vadd_t{t}",
                )
                if relu:
                    pb.vfu_op(
                        Opcode.OP_BANG_VRELU,
                        src0_addr=scratch_row * 64,
                        dst_addr=(out_q_row + t) * 64,
                        comment=f"{node.name}_vrelu_t{t}",
                    )
                pb.memcpy_1d(MemSpace.NRAM, (out_q_row + t) * 64, MemSpace.GDRAM, q_gdram + t * 16, 2, comment=f"{node.name}_save_q_t{t}")
                pb.set_requant_cfg(1, sh_i8, relu=False, comment=f"{node.name}_q2i8_cfg")
                pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, src0_addr=(out_q_row + t) * 64, dst_addr=(scratch_row + 1) * 64, comment=f"{node.name}_q2i8_t{t}")
                dst_beat = t // 4
                dst_word = t % 4
                pb.memcpy_1d(MemSpace.NRAM, (scratch_row + 1) * 64, MemSpace.NRAM, (out_i8_row + dst_beat) * 64 + dst_word * 8, 1, comment=f"{node.name}_pack_i8_t{t}")
                pb.memcpy_1d(MemSpace.NRAM, (scratch_row + 1) * 64, MemSpace.GDRAM, i8_gdram + t * 8, 1, comment=f"{node.name}_save_i8_t{t}")

                va = lhs.q16_vals[t * 8:(t + 1) * 8].tolist()
                vb = rhs.q16_vals[t * 8:(t + 1) * 8].tolist()
                vq = ref_vadd(va, vb)
                if relu:
                    vq = ref_vrelu(vq)
                vi8, _ = ref_vconv_q2i8(vq, 1, sh_i8)
                q_gold_all.extend(vq)
                i8_gold_all.extend(vi8)

            checkpoints[f"{node.name}_res_q16"] = {
                "gdram_byte_addr": q_gdram, "num_words": n_tiles * 2,
                "dtype": "int16", "values": q_gold_all,
            }
            checkpoints[f"{node.name}_res_i8"] = {
                "gdram_byte_addr": i8_gdram, "num_words": n_elem // 8,
                "dtype": "int8", "values": i8_gold_all,
            }
            slots[node.name] = _TensorSlot(
                name=node.name, shape=(n_elem,), scale=lhs.scale * (1 << sh_i8),
                i8_row=out_i8_row, q16_row=out_q_row,
                i8_vals=np.asarray(i8_gold_all, dtype=np.int8),
                q16_vals=np.asarray(q_gold_all, dtype=np.int16),
            )
            continue

        if node.op == "swiglu":
            # Fused hardware LLM OP_BANG_SWIGLU(gate_q88, up_q88) -> Q8.8 -> INT8
            gate_s = slots[node.inputs[0]]
            up_s = slots[node.inputs[1]]
            n_elem = int(gate_s.q16_vals.size)
            n_tiles = n_elem // 8
            out_q_row = alloc.alloc_nram_rows(f"{node.name}_sw_q88", n_tiles)
            nxt_beats = (n_elem + 31) // 32
            out_i8_row = alloc.alloc_nram_rows(f"{node.name}_sw_i8", nxt_beats)
            _clear_nram_rows(out_i8_row, nxt_beats, node.name)
            q_gdram = alloc.reserve_gdram_words(f"{node.name}_sw_q88", n_tiles * 2)
            i8_gdram = alloc.reserve_gdram_words(f"{node.name}_sw_i8", n_elem // 8)

            sw_q_all: List[int] = []
            sw_i8_all: List[int] = []
            for t in range(n_tiles):
                pb.vfu_op(
                    Opcode.OP_BANG_SWIGLU,
                    src0_addr=(gate_s.q16_row + t) * 64,
                    src1_addr=(up_s.q16_row + t) * 64,
                    dst_addr=(out_q_row + t) * 64,
                    comment=f"{node.name}_swiglu_t{t}",
                )
                pb.memcpy_1d(MemSpace.NRAM, (out_q_row + t) * 64, MemSpace.GDRAM, q_gdram + t * 16, 2, comment=f"{node.name}_save_q_t{t}")
                # Q8.8 >> 4 -> INT8 (scale = 1/16, range [-8.0, +7.9375])
                pb.set_requant_cfg(1, 4, relu=False, comment=f"{node.name}_q2i8_cfg")
                pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, src0_addr=(out_q_row + t) * 64, dst_addr=(scratch_row + 1) * 64, comment=f"{node.name}_q2i8_t{t}")
                dst_beat = t // 4
                dst_word = t % 4
                pb.memcpy_1d(MemSpace.NRAM, (scratch_row + 1) * 64, MemSpace.NRAM, (out_i8_row + dst_beat) * 64 + dst_word * 8, 1, comment=f"{node.name}_pack_i8_t{t}")
                pb.memcpy_1d(MemSpace.NRAM, (scratch_row + 1) * 64, MemSpace.GDRAM, i8_gdram + t * 8, 1, comment=f"{node.name}_save_i8_t{t}")

                gq = gate_s.q16_vals[t * 8:(t + 1) * 8].tolist()
                uq = up_s.q16_vals[t * 8:(t + 1) * 8].tolist()
                sq = ref_swiglu(gq, uq)
                si8, _ = ref_vconv_q2i8(sq, 1, 4)
                sw_q_all.extend(sq)
                sw_i8_all.extend(si8)

            checkpoints[f"{node.name}_swiglu_q88"] = {
                "gdram_byte_addr": q_gdram, "num_words": n_tiles * 2,
                "dtype": "int16", "values": sw_q_all,
            }
            checkpoints[f"{node.name}_swiglu_i8"] = {
                "gdram_byte_addr": i8_gdram, "num_words": n_elem // 8,
                "dtype": "int8", "values": sw_i8_all,
            }
            slots[node.name] = _TensorSlot(
                name=node.name, shape=(n_elem,), scale=1.0 / 16.0,
                i8_row=out_i8_row, q16_row=out_q_row,
                i8_vals=np.asarray(sw_i8_all, dtype=np.int8),
                q16_vals=np.asarray(sw_q_all, dtype=np.int16),
            )
            continue

        if node.op == "conv2d":
            # Automated 2D Im2Col lowering + hardware TFU GEMM_TILE + VREQUANT(ReLU)
            src = slots[node.inputs[0]]
            mod = node.module
            assert isinstance(mod, nn.Conv2d)
            img_i8 = src.i8_vals  # [H, W, Cin]
            H, W, Cin = img_i8.shape
            w_fp = np.transpose(mod.weight.detach().float().numpy(), (0, 2, 3, 1))  # [Cout, kh, kw, Cin]
            b_fp = mod.bias.detach().float().numpy() if mod.bias is not None else np.zeros(w_fp.shape[0], dtype=np.float32)
            Cout, kh, kw, _ = w_fp.shape
            out_h, out_w = H - kh + 1, W - kw + 1
            n_pos = out_h * out_w
            relu = bool(node.attrs.get("relu", False))

            w_i8, sw = _quant_sym_i8(w_fp, max_q=96.0)
            b_i32 = np.round(b_fp / (src.scale * sw)).astype(np.int32)
            w_2d = w_i8.reshape(Cout, -1)

            patches = []
            patch_gdram = []
            max_acc = 1
            for oh in range(out_h):
                for ow in range(out_w):
                    pv = img_i8[oh:oh + kh, ow:ow + kw, :].reshape(-1)
                    patches.append(pv)
                    patch_gdram.append(alloc.alloc_gdram_words(f"{node.name}_p{oh}_{ow}", _pack_act_rows_i8(pv)))
                    acc_p = ref_gemm_int(pv, w_2d) + b_i32
                    max_acc = max(max_acc, int(np.abs(acc_p).max()))

            sh = 0
            while (max_acc >> sh) > 90 and sh < 20:
                sh += 1
            cm, csh = 1, sh

            w_rows, _, k_beats = _pack_weight_matrix_i8(w_2d)
            w_banks = alloc.pack_wram_matrix_to_gdram(f"{node.name}_w", w_rows)
            b_words = [pack_s32_word64([int(b_i32[i]), int(b_i32[i + 1])]) for i in range(0, Cout, 2)]
            b_gdram = alloc.alloc_gdram_words(f"{node.name}_b", b_words)

            patch_row = alloc.alloc_nram_rows(f"{node.name}_patch", k_beats)
            bias_row = alloc.alloc_nram_rows(f"{node.name}_bias", 1)
            fmap_row = alloc.alloc_nram_rows(f"{node.name}_fmap", n_pos)
            fmap_gdram = alloc.reserve_gdram_words(f"{node.name}_fmap_q16", n_pos * 2)

            pb.load_wram_rows(MemSpace.GDRAM, w_banks, 0, len(w_rows), comment=node.name)
            pb.set_wram_pp(alloc.wram.flip(), comment=f"{node.name}_pp")
            pb.memcpy_1d(MemSpace.GDRAM, b_gdram, MemSpace.NRAM, bias_row * 64, 4, comment=f"{node.name}_load_b")

            fmap_q16_gold: List[List[int]] = []
            for p_idx in range(n_pos):
                _emit_load_act_rows(pb, patch_gdram[p_idx], patch_row, k_beats, comment=f"{node.name}_p{p_idx}")
                pb.gemm_tile(patch_row, 0, scratch_row, num_oc=Cout, k_beats=k_beats, prec=Prec.INT8, comment=f"{node.name}_gemm_p{p_idx}")
                pb.set_requant_cfg(cm, csh, relu=relu, comment=f"{node.name}_rq_cfg")
                pb.vfu_op(Opcode.OP_BANG_VREQUANT, scratch_row * 64, (scratch_row + 2) * 64, src1_addr=bias_row * 64, comment=f"{node.name}_rq0_p{p_idx}")
                pb.vfu_op(Opcode.OP_BANG_VREQUANT, scratch_row * 64 + 16, (scratch_row + 3) * 64, src1_addr=bias_row * 64 + 16, comment=f"{node.name}_rq1_p{p_idx}")
                dst_r = fmap_row + p_idx
                pb.memcpy_1d(MemSpace.NRAM, (scratch_row + 2) * 64, MemSpace.NRAM, dst_r * 64, 1, comment=f"{node.name}_lo_p{p_idx}")
                pb.memcpy_1d(MemSpace.NRAM, (scratch_row + 3) * 64, MemSpace.NRAM, dst_r * 64 + 8, 1, comment=f"{node.name}_hi_p{p_idx}")
                pb.memcpy_1d(MemSpace.NRAM, dst_r * 64, MemSpace.GDRAM, fmap_gdram + p_idx * 16, 2, comment=f"{node.name}_save_p{p_idx}")
                g = _eval_linear_fixed(patches[p_idx], w_2d, b_i32, cm, csh, relu)
                fmap_q16_gold.append(g["out_q16"])

            checkpoints[f"{node.name}_fmap_q16"] = {
                "gdram_byte_addr": fmap_gdram, "num_words": n_pos * 2,
                "dtype": "int16", "values": [v for r in fmap_q16_gold for v in r],
            }
            slots[node.name] = _TensorSlot(
                name=node.name, shape=(out_h, out_w, Cout),
                scale=(src.scale * sw) * (1 << csh) / cm,
                q16_row=fmap_row,
                q16_vals=np.asarray(fmap_q16_gold, dtype=np.int16),
            )
            continue

        if node.op == "maxpool2d":
            # 2x2 Hardware MaxPool2d via VFU OP_BANG_VMAX reduction tree -> packed INT8
            src = slots[node.inputs[0]]
            assert src.q16_row >= 0 and src.q16_vals is not None
            fmap_row = src.q16_row
            pool0_r = alloc.alloc_nram_rows(f"{node.name}_p0", 1)
            pool1_r = alloc.alloc_nram_rows(f"{node.name}_p1", 1)
            pool_q_r = alloc.alloc_nram_rows(f"{node.name}_q16", 1)
            pool_i8_r = alloc.alloc_nram_rows(f"{node.name}_i8", 1)
            _clear_nram_rows(pool_i8_r, 1, node.name)
            pool_gdram = alloc.reserve_gdram_words(f"{node.name}_q16", 2)

            pb.vfu_op(Opcode.OP_BANG_VMAX, (fmap_row + 0) * 64, pool0_r * 64, src1_addr=(fmap_row + 1) * 64, comment=f"{node.name}_r0")
            pb.vfu_op(Opcode.OP_BANG_VMAX, (fmap_row + 2) * 64, pool1_r * 64, src1_addr=(fmap_row + 3) * 64, comment=f"{node.name}_r1")
            pb.vfu_op(Opcode.OP_BANG_VMAX, pool0_r * 64, pool_q_r * 64, src1_addr=pool1_r * 64, comment=f"{node.name}_2x2")
            pb.memcpy_1d(MemSpace.NRAM, pool_q_r * 64, MemSpace.GDRAM, pool_gdram, 2, comment=f"{node.name}_save")
            pb.set_requant_cfg(1, 0, relu=False, comment=f"{node.name}_q2i8_cfg")
            pb.vfu_op(Opcode.OP_BANG_VCONV_Q2I8, pool_q_r * 64, scratch_row * 64, comment=f"{node.name}_q2i8")
            pb.memcpy_1d(MemSpace.NRAM, scratch_row * 64, MemSpace.NRAM, pool_i8_r * 64, 1, comment=f"{node.name}_cp_i8")

            m0 = ref_vmax(src.q16_vals[0].tolist(), src.q16_vals[1].tolist())
            m1 = ref_vmax(src.q16_vals[2].tolist(), src.q16_vals[3].tolist())
            pool_q = ref_vmax(m0, m1)
            pool_i8, _ = ref_vconv_q2i8(pool_q, 1, 0)
            checkpoints[f"{node.name}_pool_q16"] = {
                "gdram_byte_addr": pool_gdram, "num_words": 2,
                "dtype": "int16", "values": pool_q,
            }
            slots[node.name] = _TensorSlot(
                name=node.name, shape=(8,), scale=src.scale,
                i8_row=pool_i8_r, q16_row=pool_q_r,
                i8_vals=np.asarray(pool_i8, dtype=np.int8),
                q16_vals=np.asarray(pool_q, dtype=np.int16),
            )
            continue

        raise NotImplementedError(f"Lowering not implemented for BANG IR op: {node.op}")

    pb.halt(f"{model_name.upper()}_DONE")

    # Compare final hardware fixed-point logits against original FP32 PyTorch nn.Module
    final_slot = slots[output_name]
    hw_out = final_slot.q16_vals.astype(np.float64)
    cos_sim = float(np.dot(fp32_out, hw_out) / (np.linalg.norm(fp32_out) * np.linalg.norm(hw_out) + 1e-12))
    golden = {
        "model": model_name,
        "fx_frontend": {
            "source_module": type(model).__name__,
            **fuse_stats,
        },
        "pytorch_reference": {
            "fp32_pred": int(np.argmax(fp32_out)),
            "hw_int8_pred": int(np.argmax(hw_out)),
            "logits_cosine_sim": round(cos_sim, 5),
            "fp32_logits_sample": [round(float(v), 4) for v in fp32_out[:8]],
            "hw_logits_sample": [int(v) for v in hw_out[:8]],
        },
        "checkpoints": checkpoints,
    }
    bundle = _write_bundle(out_dir, pb, alloc, golden)
    return {"bundle": bundle, "golden": golden}
