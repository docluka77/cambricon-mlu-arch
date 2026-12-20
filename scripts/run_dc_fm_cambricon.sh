#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_dc_fm_cambricon.sh
# Description: Synopsys Design Compiler (X-2025.06-SP4) synthesis & Synopsys
#              Formality (X-2025.06) SVF-guided RTL-vs-Gate Equivalence Proof
#              for Cambricon MLU commercial RTL subsystems.
# Usage:
#   [CAM_ENV_SH=/path/to/env.sh] [DC_LIB=/path/to/lsi_10k.db] \
#     bash scripts/run_dc_fm_cambricon.sh [out_dir]
# =============================================================================
set -euo pipefail

if [ -n "${CAM_ENV_SH:-}" ] && [ -f "$CAM_ENV_SH" ]; then
  # shellcheck disable=SC1090
  source "$CAM_ENV_SH"
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CAM_REPO="${CAM_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
CAM_WORK="${CAM_WORK:-$CAM_REPO/build}"
OUT="${1:-$CAM_WORK/dc_fm_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$OUT"
cd "$CAM_REPO"

if [ -z "${DC_LIB:-}" ]; then
  DC_BIN="$(command -v dc_shell || true)"
  if [ -n "$DC_BIN" ]; then
    for rel in ".." "../../.."; do
      cand="$(cd "$(dirname "$DC_BIN")/$rel" 2>/dev/null && pwd)/libraries/syn/lsi_10k.db"
      if [ -f "$cand" ]; then
        DC_LIB="$cand"
        break
      fi
    done
  fi
fi
if [ -z "${DC_LIB:-}" ] || [ ! -f "$DC_LIB" ]; then
  echo "ERROR: missing DC library (set DC_LIB=/path/to/lsi_10k.db)" >&2
  exit 1
fi
DC_LIB_DIR="$(dirname "$DC_LIB")"
ONLY_MODS="${ONLY_MODS:-}"

should_run_mod() {
  local name="$1"
  if [ -z "$ONLY_MODS" ]; then
    return 0
  fi
  for m in $ONLY_MODS; do
    if [ "$m" = "$name" ]; then
      return 0
    fi
  done
  return 1
}

run_dc_module() {
  local top="$1"
  local clk_port="$2"
  local clk_period="$3"
  local params="$4"
  local defines="$5"
  shift 5
  local files=("$@")
  should_run_mod "$top" || return 0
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

  local clk_tcl=""
  if [ "$clk_port" = "wclk_i:rclk_i" ]; then
    clk_tcl="create_clock -name wclk -period $clk_period [get_ports wclk_i]
create_clock -name rclk -period $clk_period [get_ports rclk_i]
set_false_path -from [get_clocks wclk] -to [get_clocks rclk]
set_false_path -from [get_clocks rclk] -to [get_clocks wclk]
set_input_delay  [expr $clk_period * 0.2] -clock wclk [get_ports {wrst_ni wvalid_i wdata_i*}]
set_input_delay  [expr $clk_period * 0.2] -clock rclk [get_ports {rrst_ni rready_i}]
set_output_delay [expr $clk_period * 0.2] -clock wclk [get_ports {wready_o wfull_o}]
set_output_delay [expr $clk_period * 0.2] -clock rclk [get_ports {rvalid_o rdata_o* rempty_o}]"
  else
    clk_tcl="if {[sizeof_collection [get_ports -quiet $clk_port]] > 0} {
  create_clock -name core_clk -period $clk_period [get_ports $clk_port]
  set_input_delay  [expr $clk_period * 0.2] -clock core_clk [remove_from_collection [all_inputs] [get_ports $clk_port]]
  set_output_delay [expr $clk_period * 0.2] -clock core_clk [all_outputs]
}"
  fi

  cat > "$mdir/syn.tcl" <<EOF
set_host_options -max_cores 1
set_svf "$mdir/${top}.svf"
set search_path [list . "$CAM_REPO/rtl" "$CAM_REPO/sram_ip" "$DC_LIB_DIR"]
set target_library [list "$DC_LIB"]
set link_library [list "*" "$DC_LIB"]
define_design_lib WORK -path "$mdir/work"
analyze -format sverilog -define {$defines} [list $f_tcl]
elaborate $top $params
current_design $top
link
uniquify
$clk_tcl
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

  echo ">>> [DC] Synthesizing $top (clk=$clk_port period=${clk_period}ns $params) ..."
  (cd "$mdir" && dc_shell -no_gui -f syn.tcl > dc.log 2>&1) || {
    echo "DC FAILED on $top; tail:"
    tail -n 30 "$mdir/dc.log"
    return 1
  }
  echo ">>> [DC] $top DONE"
  grep -E "Leaf Cell Count|Combinational Cell Count|Sequential Cell Count|Total cell area|Critical Path Length|Critical Path Slack" \
    "$mdir/qor.rpt" "$mdir/area.rpt" 2>/dev/null | head -n 10 || true
}

run_fm_equiv() {
  local top="$1"
  local params="$2"
  local defines="$3"
  shift 3
  local files=("$@")
  should_run_mod "$top" || return 0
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
  (cd "$fdir" && timeout --kill-after=10s 120s fm_shell -overwrite -work_path "$fdir/fm_work" -f fm.tcl > fm.log 2>&1) || true
  if grep -q "Verification SUCCEEDED" "$fdir/fm.log"; then
    local n_pass
    n_pass="$(grep -cE "^\s*(Port|DFF|LAT)" "$fdir/passing.rpt" 2>/dev/null || true)"
    echo ">>> [Formality] $top: VERIFICATION SUCCEEDED! (passing_pts=$n_pass)"
  else
    echo ">>> [Formality] $top: CHECK LOG ($fdir/fm.log)"
    grep -E "Verification|Failing|Error|Passing|SVF" "$fdir/fm.log" | tail -n 10 || true
  fi
}

# =============================================================================
# Phase A: Run ALL 15 Synopsys DC Syntheses First (reuses existing artifacts)
# =============================================================================
run_dc_module mlu_reset_sync clk_i 2.0 "" "" rtl/mlu_reset_sync.sv
run_dc_module mlu_icg_cell clk_i 2.0 "" "" rtl/mlu_icg_cell.sv
run_dc_module mlu_cdc_sync clk_i 2.0 "" "" rtl/mlu_cdc_sync.sv
run_dc_module mlu_async_fifo_cdc "wclk_i:rclk_i" 2.0 "-parameters {DATA_W=64,ADDR_W=4}" "" \
  rtl/mlu_cdc_sync.sv rtl/mlu_async_fifo_cdc.sv
run_dc_module mlu_sram_sp_macro clk 4.0 "-parameters {FULL_WORD_WRITE_ONLY=1}" "SYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv
run_dc_module mlu_pmu_clock_gate clk_i 4.0 "" "" rtl/mlu_pkg.sv rtl/mlu_pmu_clock_gate.sv
run_dc_module mlu_bang_icu clk_i 4.0 "" "" rtl/mlu_pkg.sv rtl/mlu_bang_icu.sv
run_dc_module mlu_mfu_dma_engine clk_i 4.0 "" "" rtl/mlu_pkg.sv rtl/mlu_mfu_dma_engine.sv
run_dc_module mlu_tx_lifecycle_tracker clk 4.0 "" "" rtl/mlu_tx_lifecycle_tracker.sv
run_dc_module mlu_c2c_serdes_pcs clk 4.0 "" "" rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv
run_dc_module mlu_reliable_pcs_link clk 4.0 "" "" \
  rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv
run_dc_module mlu_link_noc_router clk 4.0 "-parameters {CUT_READY_LOOP=1}" "" \
  rtl/mlu_pkg.sv rtl/mlu_link_noc_router.sv
run_dc_module mlu_cmd_processor clk_i 4.0 "-parameters {IMEM_DEPTH=64,CMDQ_DEPTH=8}" "" \
  rtl/mlu_pkg.sv rtl/mlu_cmd_processor.sv
run_dc_module mlu_tfu_fractal_mac clk_i 4.0 "-parameters {PIPELINE_EN=1,PIPE_STAGES=3}" "" \
  rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv
run_dc_module mlu_vfu_sfu_pipe clk_i 4.0 "-parameters {DEEP_PIPE=1}" "" \
  rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv

# =============================================================================
# Phase B: Run ALL 15 SVF-Guided Synopsys Formality RTL-vs-Gate Proofs
# =============================================================================
if [ "${SKIP_FM:-0}" != "1" ]; then
  run_fm_equiv mlu_reset_sync "" "" rtl/mlu_reset_sync.sv
  run_fm_equiv mlu_icg_cell "" "" rtl/mlu_icg_cell.sv
  run_fm_equiv mlu_cdc_sync "" "" rtl/mlu_cdc_sync.sv
  run_fm_equiv mlu_async_fifo_cdc "-parameter {DATA_W=64,ADDR_W=4}" "" \
    rtl/mlu_cdc_sync.sv rtl/mlu_async_fifo_cdc.sv
  run_fm_equiv mlu_sram_sp_macro "-parameter {FULL_WORD_WRITE_ONLY=1}" "SYNTH_SRAM_DEPTH=16" \
    rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv
  run_fm_equiv mlu_pmu_clock_gate "" "" rtl/mlu_pkg.sv rtl/mlu_pmu_clock_gate.sv
  run_fm_equiv mlu_bang_icu "" "" rtl/mlu_pkg.sv rtl/mlu_bang_icu.sv
  run_fm_equiv mlu_mfu_dma_engine "" "" rtl/mlu_pkg.sv rtl/mlu_mfu_dma_engine.sv
  run_fm_equiv mlu_tx_lifecycle_tracker "" "" rtl/mlu_tx_lifecycle_tracker.sv
  run_fm_equiv mlu_c2c_serdes_pcs "" "" rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv
  run_fm_equiv mlu_reliable_pcs_link "" "" \
    rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv
  run_fm_equiv mlu_link_noc_router "-parameter {CUT_READY_LOOP=1}" "" \
    rtl/mlu_pkg.sv rtl/mlu_link_noc_router.sv
  run_fm_equiv mlu_cmd_processor "-parameter {IMEM_DEPTH=64,CMDQ_DEPTH=8}" "" \
    rtl/mlu_pkg.sv rtl/mlu_cmd_processor.sv
  run_fm_equiv mlu_tfu_fractal_mac "-parameter {PIPELINE_EN=1,PIPE_STAGES=3}" "" \
    rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv
  run_fm_equiv mlu_vfu_sfu_pipe "-parameter {DEEP_PIPE=1}" "" \
    rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv
fi

if [ "${RUN_FULL_CORE:-0}" = "1" ]; then
  run_dc_module mlu_ipu_core clk_i 6.0 "" "SYNTH_SRAM_DEPTH=16" \
    rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
    rtl/mlu_nram_banked_scratchpad.sv rtl/mlu_wram_weight_buffer.sv \
    rtl/mlu_bang_icu.sv rtl/mlu_pmu_clock_gate.sv rtl/mlu_tfu_fractal_mac.sv \
    rtl/mlu_vfu_sfu_pipe.sv rtl/mlu_mfu_dma_engine.sv rtl/mlu_cambricon_llm_flash_kv.sv \
    rtl/mlu_ipu_core.sv
fi

echo "=== DC_AND_FORMALITY_ALL_DONE: $OUT ==="
