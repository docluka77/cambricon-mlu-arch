#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_all_models_and_fx_vcs.sh
# Description: End-to-End Synopsys VCS RTL + Bit-Exact PyTorch/Fixed-Point
#              Verification for ALL 8 Real AI Models:
#                [Baseline 5] mlp_3layer, cnn_2d, quant_int4,
#                             transformer_4chip (Clean + Live Fault Storm)
#                [Phase 3 FX 3] fx_resmlp, fx_convpool, fx_swiglu_ffn
#                               (compiled automatically via torch.fx frontend!)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="${CAM_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
OUT="${1:-$REPO/build/models_and_fx_vcs}"
mkdir -p "$OUT"
cd "$REPO"

echo "=== [1/4] Building Baseline 4 Models + 3 PyTorch FX Auto-Compiled Models ==="
python3 models/build_and_verify_models.py --build "$OUT/models_base"
python3 models/run_fx_e2e_vcs.py --build "$OUT/models_fx"

echo "=== [2/4] Compiling 1-Chip & 4-Chip Programmable SoC in Synopsys VCS ==="
mkdir -p "$OUT/sim1" "$OUT/sim4"
vcs -full64 -sverilog -timescale=1ns/1ps -ntb_opts uvm-1.2 \
  -cc "${VCS_CC:-gcc}" -cpp "${VCS_CXX:-g++}" \
  -top "$(cat uvm_tb/vcs/real_models_1chip/top.txt)" \
  -f uvm_tb/vcs/real_models_1chip/sources.f \
  -o "$OUT/sim1/simv" > "$OUT/sim1/compile.log" 2>&1

vcs -full64 -sverilog -timescale=1ns/1ps -ntb_opts uvm-1.2 \
  -cc "${VCS_CC:-gcc}" -cpp "${VCS_CXX:-g++}" \
  -top "$(cat uvm_tb/vcs/real_models_4chip/top.txt)" \
  -f uvm_tb/vcs/real_models_4chip/sources.f \
  -o "$OUT/sim4/simv" > "$OUT/sim4/compile.log" 2>&1

echo "=== [3/4] Running 6 Single-Chip Models (3 Baseline + 3 PyTorch FX) on VCS RTL ==="
run_1chip() {
  local label="$1"
  local bdir="$2"
  local rdir="$OUT/run_${label}"
  mkdir -p "$rdir"
  "$OUT/sim1/simv" +UVM_TESTNAME=m1_test +UVM_VERBOSITY=UVM_LOW \
    "+MODEL=${label}" \
    "+IMEM=${bdir}/imem.hex" \
    "+GDRAM=${bdir}/gdram.hex" \
    "+DUMP=${rdir}/gdram_dump.hex" > "$rdir/sim.log" 2>&1
  grep -E "MODEL_1CHIP_PASS|UVM_ERROR|UVM_FATAL" "$rdir/sim.log" | tail -n 5
  python3 models/build_and_verify_models.py --verify "${bdir}/golden.json" "${rdir}/gdram_dump.hex"
}

run_1chip mlp_3layer    "$OUT/models_base/mlp_3layer"
run_1chip cnn_2d        "$OUT/models_base/cnn_2d"
run_1chip quant_int4    "$OUT/models_base/quant_int4"
run_1chip fx_resmlp     "$OUT/models_fx/fx_resmlp"
run_1chip fx_convpool   "$OUT/models_fx/fx_convpool"
run_1chip fx_swiglu_ffn "$OUT/models_fx/fx_swiglu_ffn"

echo "=== [4/4] Running 4-Chip Distributed Transformer (Clean + Live Fault Storm) ==="
for mode in clean fault_storm; do
  rdir="$OUT/run_tf4_${mode}"
  mkdir -p "$rdir"
  fmode="0"
  if [ "$mode" = "fault_storm" ]; then
    fmode="1"
  fi
  "$OUT/sim4/simv" +UVM_TESTNAME=m4_test +UVM_VERBOSITY=UVM_LOW \
    "+MODEL_DIR=$OUT/models_base/transformer_4chip" \
    "+DUMP_DIR=${rdir}" "+FAULT_MODE=${fmode}" > "$rdir/sim.log" 2>&1
  grep -E "TRANSFORMER_4CHIP_PASS|UVM_ERROR|UVM_FATAL" "$rdir/sim.log" | tail -n 5
  for r in 0 1 2 3; do
    python3 models/build_and_verify_models.py --verify \
      "$OUT/models_base/transformer_4chip/rank${r}_golden.json" \
      "${rdir}/dump_rank${r}.hex"
  done
done

echo "=== ALL_8_REAL_AND_FX_MODELS_BIT_EXACT_PASS ==="
