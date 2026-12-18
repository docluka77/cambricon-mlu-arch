#!/usr/bin/env python3
"""Independent PyTorch + NumPy + Fixed-Point Bit-Exact Verifier for Multi-Stream
DMA -> TFU MatMul -> PCS Ring AllReduce -> SRAM Readback traces.
"""
import sys
import numpy as np
import torch


def unpack_i8_le(hex_str: str) -> np.ndarray:
    val = int(hex_str, 16)
    arr = np.empty(8, dtype=np.int64)
    for k in range(8):
        b = (val >> (8 * k)) & 0xFF
        arr[k] = b - 256 if b >= 128 else b
    return arr


def sign_ext_34(v: int) -> int:
    v &= (1 << 34) - 1
    return v - (1 << 34) if (v & (1 << 33)) else v


def verify_trace(path: str) -> int:
    seen_jobs = set()
    total_jobs = 0
    total_partials = 0
    total_lanes = 0

    with open(path, "r", encoding="utf-8") as f:
        for lineno, raw in enumerate(f, 1):
            raw = raw.strip()
            if not raw:
                continue
            parts = raw.split()
            if parts[0] != "JOB":
                continue
            # Format: JOB jid slot epoch tag w_hex bias x[0..7] partials[4*8] results[4*8]
            if len(parts) != 7 + 8 + 32 + 32:
                raise ValueError(f"Line {lineno}: unexpected column count {len(parts)}")
            jid = int(parts[1])
            slot = int(parts[2])
            epoch = int(parts[3])
            w_hex = parts[5]
            bias = int(parts[6])
            x_hexes = parts[7:15]
            rtl_partials = [int(v) for v in parts[15:47]]
            rtl_results = [int(v) for v in parts[47:79]]

            if jid in seen_jobs:
                raise AssertionError(f"Duplicate job completion detected: job={jid}")
            seen_jobs.add(jid)

            # 1. NumPy reference
            w_np = unpack_i8_le(w_hex)                         # [8]
            x_np = np.stack([unpack_i8_le(h) for h in x_hexes])  # [8, 8]

            # 2. Independent PyTorch reference
            w_t = torch.tensor(w_np, dtype=torch.int64)
            x_t = torch.tensor(x_np, dtype=torch.int64)

            gold_partials_np = np.zeros((4, 8), dtype=np.int64)
            gold_partials_pt = torch.zeros((4, 8), dtype=torch.int64)
            for r in range(4):
                sl = slice(2 * r, 2 * r + 2)
                b_r = bias if r == 0 else 0
                gold_partials_np[r] = (x_np[:, sl] * w_np[sl]).sum(axis=1) + b_r
                gold_partials_pt[r] = (x_t[:, sl] * w_t[sl]).sum(dim=1) + b_r

            assert np.array_equal(gold_partials_np, gold_partials_pt.numpy()), "PyTorch/NumPy internal mismatch"

            # Check DMA -> TFU per-rank, per-lane, per-bit partials
            for r in range(4):
                for j in range(8):
                    got = rtl_partials[r * 8 + j]
                    exp = int(gold_partials_np[r, j])
                    if got != exp:
                        raise AssertionError(
                            f"DMA->TFU partial mismatch job={jid} slot={slot} ep={epoch} "
                            f"rank={r} lane={j}: got={got} exp={exp}"
                        )
                    total_partials += 1

            # Check Ring AllReduce + SRAM ECC Readback per-rank, per-lane, per-bit
            gold_sum_pt = gold_partials_pt.sum(dim=0)
            gold_sum_np = gold_partials_np.sum(axis=0)
            assert np.array_equal(gold_sum_np, gold_sum_pt.numpy())

            for r in range(4):
                for j in range(8):
                    got = rtl_results[r * 8 + j]
                    exp = sign_ext_34(int(gold_sum_np[j]))
                    if got != exp:
                        raise AssertionError(
                            f"AllReduce->SRAM readback mismatch job={jid} slot={slot} ep={epoch} "
                            f"rank={r} lane={j}: got={got} exp={exp}"
                        )
                    # Cross-rank consistency check
                    if got != rtl_results[j]:
                        raise AssertionError(
                            f"Cross-rank divergence job={jid} rank={r} lane={j}: "
                            f"r{r}={got} r0={rtl_results[j]}"
                        )
                    total_lanes += 1
            total_jobs += 1

    if total_jobs == 0:
        raise AssertionError("No JOB records found in trace file!")
    if seen_jobs != set(range(total_jobs)):
        raise AssertionError(f"Non-contiguous job IDs: count={total_jobs} min={min(seen_jobs)} max={max(seen_jobs)}")

    print(
        f"GOLDEN_PYTORCH_NUMPY_PASS: file={path} jobs={total_jobs} "
        f"dma_tfu_partials={total_partials} sram_readback_lanes={total_lanes} bit_exact=100%"
    )
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: verify_collectives_golden.py <trace1.txt> [trace2.txt ...]", file=sys.stderr)
        sys.exit(2)
    for p in sys.argv[1:]:
        verify_trace(p)
