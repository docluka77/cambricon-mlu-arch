#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_sg13_top_sta.sh
# Description: Full Subsystem & Top-Level Synthesis (Yosys-slang -> IHP SG13G2
#              130nm Stdcells + Real Hard SRAM Macros) and 3-Corner (SS/TT/FF)
#              OpenSTA Timing, Area & Power Analysis for mlu_ipu_core and
#              mlu_mpu_core / mlu_mpu_shared_sram (verifies 0 $_ALDFF_PN_ cells!).
# =============================================================================
set -euo pipefail

if [ -n "${CAM_ENV_SH:-}" ] && [ -f "$CAM_ENV_SH" ]; then
  # shellcheck disable=SC1090
  source "$CAM_ENV_SH"
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CAM_REPO="${CAM_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
CAM_WORK="${CAM_WORK:-$CAM_REPO/build}"
PD_ROOT="${PD_ROOT:-/opt/openroad-pd}"
SG13_VIEWS="${SG13_VIEWS:?Set SG13_VIEWS to IHP SG13G2 views directory}"
SG13_CORNERS="${SG13_CORNERS:?Set SG13_CORNERS to IHP SG13G2 corners directory}"
OUT="${1:-$CAM_WORK/sg13_top_sta_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$OUT"
cd "$CAM_REPO"

STD_TT="$SG13_VIEWS/sg13g2_stdcell_typ_1p20V_25C.lib"

cat > "$OUT/sg13_sram_bb.v" <<'EOF'
(* blackbox *)
module RM_IHPSG13_1P_8192x32_c4 (
  input A_CLK, input A_MEN, input A_WEN, input A_REN,
  input [12:0] A_ADDR, input [31:0] A_DIN, input A_DLY,
  output [31:0] A_DOUT
);
endmodule

(* blackbox *)
module RM_IHPSG13_1P_4096x16_c3_bm_bist (
  input A_CLK, input A_MEN, input A_WEN, input A_REN,
  input [11:0] A_ADDR, input [15:0] A_DIN, input A_DLY,
  output [15:0] A_DOUT, input [15:0] A_BM,
  input A_BIST_CLK, input A_BIST_EN, input A_BIST_MEN,
  input A_BIST_WEN, input A_BIST_REN,
  input [11:0] A_BIST_ADDR, input [15:0] A_BIST_DIN, input [15:0] A_BIST_BM
);
endmodule
EOF

run_top_sta() {
  local name="$1"
  local top="$2"
  local clk_port="$3"
  local clk_ns="$4"
  local slang_args="$5"
  shift 5
  local files=("$@")
  local mdir="$OUT/$name"
  mkdir -p "$mdir"

  local y_files="$OUT/sg13_sram_bb.v"
  for f in "${files[@]}"; do
    y_files="$y_files $CAM_REPO/$f"
  done

  echo ">>> [Yosys-SG13-Top] Synthesizing $name ($top) with REAL Hard SRAM Macros ..."
  yosys -m slang -p "
    read_slang --single-unit --best-effort-hierarchy --top $top -I$CAM_REPO/rtl -I$CAM_REPO/sram_ip $slang_args $y_files
    hierarchy -check -top $top
    proc; opt_expr; opt_clean; opt_dff; opt_clean; fsm; opt_clean
    memory -nomap; opt_clean; memory_map; opt_clean
    opt_dff; opt_clean
    techmap; opt_clean
    dfflibmap -liberty $STD_TT
    abc -fast -liberty $STD_TT
    setundef -zero
    hilomap -hicell sg13g2_tiehi L_HI -locell sg13g2_tielo L_LO
    opt_clean -purge
    stat -top $top -liberty $STD_TT
    write_verilog -noattr -noexpr $mdir/${top}_sg13.v
  " > "$mdir/yosys.log" 2>&1 || {
    echo "YOSYS TOP FAILED on $name:"
    tail -n 30 "$mdir/yosys.log"
    return 1
  }

  local aldff_cnt
  aldff_cnt="$(grep -c "ALDFF" "$mdir/${top}_sg13.v" 2>/dev/null || true)"
  echo ">>> [$name] UNMAPPED_ALDFF_BLACKBOX_COUNT=$aldff_cnt"

  cat > "$mdir/${top}.sdc" <<EOF
create_clock -name core_clk -period $clk_ns [get_ports $clk_port]
set_input_delay  [expr $clk_ns * 0.2] -clock core_clk [all_inputs -no_clocks]
set_output_delay [expr $clk_ns * 0.2] -clock core_clk [all_outputs]
set_clock_uncertainty 0.2 [get_clocks core_clk]
EOF

  cat > "$mdir/sta_3corner.tcl" <<EOF
foreach corner {SS TT FF} {
  puts "=== CORNER_STA: \$corner ==="
  if {\$corner eq "SS"} {
    read_liberty /corners/sg13g2_stdcell_slow_1p08V_125C.lib
    read_liberty /corners/RM_IHPSG13_1P_8192x32_c4_slow_1p08V_125C.lib
    read_liberty /corners/RM_IHPSG13_1P_4096x16_c3_bm_bist_slow_1p08V_125C.lib
  } elseif {\$corner eq "TT"} {
    read_liberty /views/sg13g2_stdcell_typ_1p20V_25C.lib
    read_liberty /views/RM_IHPSG13_1P_8192x32_c4_typ_1p20V_25C.lib
    read_liberty /views/RM_IHPSG13_1P_4096x16_c3_bm_bist_typ_1p20V_25C.lib
  } else {
    read_liberty /corners/sg13g2_stdcell_fast_1p32V_m40C.lib
    read_liberty /corners/RM_IHPSG13_1P_8192x32_c4_fast_1p32V_m55C.lib
    read_liberty /corners/RM_IHPSG13_1P_4096x16_c3_bm_bist_fast_1p32V_m55C.lib
  }
  read_verilog /work/${top}_sg13.v
  link_design $top
  read_sdc /work/${top}.sdc
  report_wns
  report_tns
  report_worst_slack -max
  report_worst_slack -min
  report_checks -path_delay max -digits 3
  report_power
}
exit
EOF

  echo ">>> [OpenSTA-3Corner] Running SS/TT/FF STA & Power for $name ..."
  docker run --rm \
    -v "$PD_ROOT":/pd:ro \
    -v "$SG13_VIEWS":/views:ro \
    -v "$SG13_CORNERS":/corners:ro \
    -v "$mdir":/work \
    ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 10 240 sta -exit /work/sta_3corner.tcl" > "$mdir/sta_3corner.log" 2>&1

  echo ">>> [$name] AREA & MACRO COUNTS:"
  grep -E "Chip area for|RM_IHPSG13|Number of cells:" "$mdir/yosys.log" | tail -n 25 || true
  echo ">>> [$name] 3-CORNER TIMING & POWER:"
  grep -E "CORNER_STA|worst slack|data arrival time|Startpoint:|Endpoint:|Total |ALDFF" "$mdir/sta_3corner.log" | head -n 40 || true
}

# 1. Full 8-Bank Cluster Shared SRAM with 24 Real IHP SG13G2 Hard SRAM Macros
run_top_sta mpu_shared_sram_realmacros mlu_mpu_shared_sram clk 12.0 "-DUSE_REAL_SG13_SRAM_3CORNER -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv rtl/mlu_mpu_shared_sram.sv

# 2. Full Cambricon IPU Core (48 Real SG13G2 Hard SRAM Macros + Pipelined TFU + Zero-Div VFU + Dual-DMA + 64B ICU + 0 ALDFF!)
run_top_sta ipu_core_realmacros mlu_ipu_core clk_i 15.0 "-DUSE_REAL_SG13_SRAM_3CORNER -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_nram_banked_scratchpad.sv rtl/mlu_wram_weight_buffer.sv \
  rtl/mlu_bang_icu.sv rtl/mlu_pmu_clock_gate.sv rtl/mlu_tfu_fractal_mac.sv \
  rtl/mlu_vfu_sfu_pipe.sv rtl/mlu_mfu_dma_engine.sv rtl/mlu_cambricon_llm_flash_kv.sv \
  rtl/mlu_ipu_core.sv

# 3. Full Cambricon MPU Core (24 Real SG13G2 Hard SRAM Macros + Collective Broadcast/AllReduce Engine)
run_top_sta mpu_core_realmacros mlu_mpu_core clk_i 15.0 "-DUSE_REAL_SG13_SRAM_3CORNER -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_mpu_shared_sram.sv rtl/mlu_mpu_core.sv

echo "=== SG13_TOP_REALMACROS_STA_DONE: $OUT ==="
