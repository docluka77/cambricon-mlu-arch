#!/usr/bin/env bash
# Synopsys Formality (X-2025.06) RTL-vs-DC Gate-Level Netlist Signoff Equivalence
set -euo pipefail
source /home/heyiran/docluka77-chip-verification/runs/cambricon_v2/env.sh
DC_DIR="${1:?Usage: run_fm_signoff.sh <stage9_dc_fm_dir>}"
DC_LIB="/home/heyiran/synopsys-dc/syn/X-2025.06-SP4/libraries/syn/lsi_10k.db"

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

run_one_fm mlu_tx_lifecycle_tracker "" rtl/mlu_tx_lifecycle_tracker.sv
run_one_fm mlu_cmd_processor "-parameter {IMEM_DEPTH=64,CMDQ_DEPTH=8}" rtl/mlu_pkg.sv rtl/mlu_cmd_processor.sv
run_one_fm mlu_tfu_fractal_mac "" rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv
run_one_fm mlu_vfu_sfu_pipe "" rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv
run_one_fm mlu_reliable_pcs_link "" rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv
