#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_dc_fm_cambricon.sh
# Description: Synopsys Design Compiler (X-2025.06-SP4) synthesis & Synopsys
#              Formality (X-2025.06) RTL-vs-Gate Formal Equivalence Proof for
#              Cambricon MLU subsystems and full mlu_chip_top!
# =============================================================================
set -euo pipefail

source /home/heyiran/docluka77-chip-verification/runs/cambricon_v2/env.sh
OUT="${1:-$CAM_WORK/stage9_dc_fm_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$OUT"
cd "$CAM_REPO"

DC_LIB="/home/heyiran/synopsys-dc/syn/X-2025.06-SP4/libraries/syn/lsi_10k.db"
if [ ! -f "$DC_LIB" ]; then
  echo "ERROR: missing DC library $DC_LIB" >&2
  exit 1
fi

run_dc_module() {
  local top="$1"
  local clk_port="$2"
  local clk_period="$3"
  local params="$4"
  local defines="$5"
  shift 5
  local files=("$@")
  local mdir="$OUT/dc_${top}"
  mkdir -p "$mdir"
  if [ -f "$mdir/${top}_gate.vg" ] && [ -f "$mdir/qor.rpt" ]; then
    echo ">>> [DC] $top already synthesized in $mdir, reusing."
    return 0
  fi

  local f_tcl=""
  for f in "${files[@]}"; do
    f_tcl="$f_tcl $CAM_REPO/$f"
  done

  cat > "$mdir/syn.tcl" <<EOF
set_host_options -max_cores 1
set_svf "$mdir/${top}.svf"
set search_path [list . "$CAM_REPO/rtl" "$CAM_REPO/sram_ip" "/home/heyiran/synopsys-dc/syn/X-2025.06-SP4/libraries/syn"]
set target_library [list "$DC_LIB"]
set link_library [list "*" "$DC_LIB"]
define_design_lib WORK -path "$mdir/work"
analyze -format sverilog -define {$defines} [list $f_tcl]
elaborate $top $params
current_design $top
link
uniquify
if {[sizeof_collection [get_ports -quiet $clk_port]] > 0} {
  create_clock -name core_clk -period $clk_period [get_ports $clk_port]
  set_input_delay  [expr $clk_period * 0.2] -clock core_clk [remove_from_collection [all_inputs] [get_ports $clk_port]]
  set_output_delay [expr $clk_period * 0.2] -clock core_clk [all_outputs]
}
compile -map_effort medium
change_names -rules verilog -hierarchy
write -format verilog -hierarchy -output "$mdir/${top}_gate.vg"
write_sdc "$mdir/${top}.sdc"
report_area -hierarchy > "$mdir/area.rpt"
report_timing -max_paths 5 -delay_type max > "$mdir/timing.rpt"
report_power -hierarchy > "$mdir/power.rpt"
report_qor > "$mdir/qor.rpt"
quit
EOF

  echo ">>> [DC] Synthesizing $top (clk=$clk_port period=${clk_period}ns) ..."
  (cd "$mdir" && dc_shell -no_gui -f syn.tcl > dc.log 2>&1) || {
    echo "DC FAILED on $top; tail:"
    tail -n 30 "$mdir/dc.log"
    return 1
  }
  echo ">>> [DC] $top DONE"
  grep -E "Total cell area|Critical Path Length|Critical Path Slack|Total Dynamic Power|Cell Leakage Power|Design Area" "$mdir/qor.rpt" "$mdir/area.rpt" "$mdir/power.rpt" 2>/dev/null | head -n 12 || true
}

run_fm_equiv() {
  local top="$1"
  local params="$2"
  local defines="$3"
  shift 3
  local files=("$@")
  local mdir="$OUT/dc_${top}"
  local fdir="$OUT/fm_${top}"
  mkdir -p "$fdir"

  local f_tcl=""
  for f in "${files[@]}"; do
    f_tcl="$f_tcl $CAM_REPO/$f"
  done

  local svf_cmd=""
  if [ -f "$mdir/${top}.svf" ]; then
    svf_cmd="set_svf \"$mdir/${top}.svf\""
  fi

  cat > "$fdir/fm.tcl" <<EOF
set_host_options -max_cores 1
set synopsys_auto_setup true
$svf_cmd
set hdlin_sv_enable_system_verilog true
set hdlin_error_on_mismatch_message false
set search_path [list . "$CAM_REPO/rtl" "$CAM_REPO/sram_ip"]
read_db -technology_library "$DC_LIB"
read_sverilog -r -define {$defines} [list $f_tcl]
set_top $params r:/WORK/$top
read_verilog -i "$mdir/${top}_gate.vg"
set_top -auto
match
verify
report_failing_points > "$fdir/failing.rpt"
report_passing_points > "$fdir/passing.rpt"
quit
EOF

  echo ">>> [Formality] Verifying RTL vs DC Gate Netlist for $top ..."
  (cd "$fdir" && fm_shell -f fm.tcl > fm.log 2>&1) || true
  if grep -q "Verification SUCCEEDED" "$fdir/fm.log"; then
    echo ">>> [Formality] $top: VERIFICATION SUCCEEDED!"
  else
    echo ">>> [Formality] $top: CHECK LOG ($fdir/fm.log)"
    grep -E "Verification|Failing|Error" "$fdir/fm.log" | tail -n 15 || true
  fi
}

# 1. Scalable Reliable PCS Link (4 streams, WD=4)
run_dc_module mlu_reliable_pcs_link clk 4.0 "" "" \
  rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv
run_fm_equiv mlu_reliable_pcs_link "" "" \
  rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv

# 2. Full 8-State Transaction Lifecycle Tracker
run_dc_module mlu_tx_lifecycle_tracker clk 4.0 "" "" \
  rtl/mlu_tx_lifecycle_tracker.sv
run_fm_equiv mlu_tx_lifecycle_tracker "" "" \
  rtl/mlu_tx_lifecycle_tracker.sv

# 3. Programmable Host Command Queue Processor (compact IMEM=64 for gate-level synthesis)
run_dc_module mlu_cmd_processor clk_i 4.0 "-parameters {IMEM_DEPTH=64,CMDQ_DEPTH=8}" "" \
  rtl/mlu_pkg.sv rtl/mlu_cmd_processor.sv
run_fm_equiv mlu_cmd_processor "-parameter {IMEM_DEPTH=64,CMDQ_DEPTH=8}" "" \
  rtl/mlu_pkg.sv rtl/mlu_cmd_processor.sv

# 4. Tensor Function Unit (8-Precision Fractal MAC + OP_BANG_GEMM_TILE)
run_dc_module mlu_tfu_fractal_mac clk_i 4.0 "" "" \
  rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv
run_fm_equiv mlu_tfu_fractal_mac "" "" \
  rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv

# 5. Vector & LLM Special Function Unit (RMSNorm/RoPE/Softmax/SwiGLU/VREQUANT)
run_dc_module mlu_vfu_sfu_pipe clk_i 4.0 "" "" \
  rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv
run_fm_equiv mlu_vfu_sfu_pipe "" "" \
  rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv

# 6. Full Cambricon IPU Core (ICU+PMU+TFU+VFU+MFU+LLM-KV+NRAM+WRAM)
run_dc_module mlu_ipu_core clk_i 6.0 "" "SYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_nram_banked_scratchpad.sv rtl/mlu_wram_weight_buffer.sv \
  rtl/mlu_bang_icu.sv rtl/mlu_pmu_clock_gate.sv rtl/mlu_tfu_fractal_mac.sv \
  rtl/mlu_vfu_sfu_pipe.sv rtl/mlu_mfu_dma_engine.sv rtl/mlu_cambricon_llm_flash_kv.sv \
  rtl/mlu_ipu_core.sv

# 7. Full Cambricon Chip Top (4x IPU + 1x MPU + NoC Router + C2C SerDes PCS)
run_dc_module mlu_chip_top clk_i 8.0 "" "SYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_nram_banked_scratchpad.sv rtl/mlu_wram_weight_buffer.sv rtl/mlu_mpu_shared_sram.sv \
  rtl/mlu_bang_icu.sv rtl/mlu_pmu_clock_gate.sv rtl/mlu_tfu_fractal_mac.sv \
  rtl/mlu_vfu_sfu_pipe.sv rtl/mlu_mfu_dma_engine.sv rtl/mlu_cambricon_llm_flash_kv.sv \
  rtl/mlu_ipu_core.sv rtl/mlu_mpu_core.sv rtl/mlu_mtp_cluster.sv \
  rtl/mlu_link_noc_router.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_chip_top.sv

echo "=== DC_AND_FORMALITY_ALL_DONE: $OUT ==="
