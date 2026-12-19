#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_fm_signoff.sh
# Description: Synopsys Formality (X-2025.06) SVF-guided RTL-vs-DC Gate-Level
#              Netlist Signoff Equivalence Checker.
# =============================================================================
set -euo pipefail

if [ -n "${CAM_ENV_SH:-}" ] && [ -f "$CAM_ENV_SH" ]; then
  # shellcheck disable=SC1090
  source "$CAM_ENV_SH"
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CAM_REPO="${CAM_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
DC_DIR="${1:?Usage: run_fm_signoff.sh <dc_fm_dir>}"

if [ -z "${DC_LIB:-}" ]; then
  DC_BIN="$(command -v dc_shell || true)"
  if [ -n "$DC_BIN" ]; then
    SYN_ROOT="$(cd "$(dirname "$DC_BIN")/../../.." && pwd)"
    DC_LIB="$SYN_ROOT/libraries/syn/lsi_10k.db"
  fi
fi
if [ -z "${DC_LIB:-}" ] || [ ! -f "$DC_LIB" ]; then
  echo "ERROR: missing DC library (set DC_LIB=/path/to/lsi_10k.db)" >&2
  exit 1
fi

run_one_fm() {
  local top="$1"
  local params="$2"
  shift 2
  local files=("$@")
  local mdir="$DC_DIR/dc_${top}"
  local fdir="$DC_DIR/fm_signoff_${top}"
  [ -f "$mdir/${top}_gate.vg" ] || { echo "SKIP $top (no gate netlist)"; return 0; }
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
set verification_failing_point_limit 20
set search_path [list . "$CAM_REPO/rtl" "$CAM_REPO/sram_ip"]
read_db -technology_library "$DC_LIB"
read_sverilog -r [list $f_tcl]
set_top $params r:/WORK/$top
read_verilog -i "$mdir/${top}_gate.vg"
set_top -auto
match
verify
report_failing_points > "$fdir/failing.rpt"
report_passing_points > "$fdir/passing.rpt"
quit
EOF

  (cd "$fdir" && fm_shell -f fm.tcl > fm.log 2>&1) || true
  echo -n "FORMALITY [$top]: "
  grep -E "Verification SUCCEEDED|Verification FAILED|Passing|Failing" "$fdir/fm.log" | tail -n 3 || true
}

run_one_fm mlu_reset_sync "" rtl/mlu_reset_sync.sv
run_one_fm mlu_icg_cell "" rtl/mlu_icg_cell.sv
run_one_fm mlu_pmu_clock_gate "" rtl/mlu_pkg.sv rtl/mlu_pmu_clock_gate.sv
run_one_fm mlu_bang_icu "" rtl/mlu_pkg.sv rtl/mlu_bang_icu.sv
run_one_fm mlu_mfu_dma_engine "" rtl/mlu_pkg.sv rtl/mlu_mfu_dma_engine.sv
run_one_fm mlu_tx_lifecycle_tracker "" rtl/mlu_tx_lifecycle_tracker.sv
run_one_fm mlu_c2c_serdes_pcs "" rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv
run_one_fm mlu_reliable_pcs_link "" rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv
run_one_fm mlu_link_noc_router "-parameter {CUT_READY_LOOP=1}" rtl/mlu_pkg.sv rtl/mlu_link_noc_router.sv
run_one_fm mlu_cmd_processor "-parameter {IMEM_DEPTH=64,CMDQ_DEPTH=8}" rtl/mlu_pkg.sv rtl/mlu_cmd_processor.sv
run_one_fm mlu_tfu_fractal_mac "-parameter {PIPELINE_EN=1}" rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv
run_one_fm mlu_vfu_sfu_pipe "" rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv
