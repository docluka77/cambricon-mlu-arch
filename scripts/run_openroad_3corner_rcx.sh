#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_openroad_3corner_rcx.sh
# Description: Extract OpenRCX SPEF via IHP_rcx_patterns.rules and run 3-corner
#              (SS/TT/FF) OpenSTA signoff timing & power on all completed
#              OpenROAD SG13G2 PnR modules.
# =============================================================================
set -euo pipefail

if [ -n "${CAM_ENV_SH:-}" ] && [ -f "$CAM_ENV_SH" ]; then
  # shellcheck disable=SC1090
  source "$CAM_ENV_SH"
fi

PD_ROOT="${PD_ROOT:-/opt/openroad-pd}"
SG13_VIEWS="${SG13_VIEWS:?Set SG13_VIEWS to IHP SG13G2 views directory}"
SG13_CORNERS="${SG13_CORNERS:?Set SG13_CORNERS to IHP SG13G2 corners directory}"
OR_DIR="${1:?Usage: run_openroad_3corner_rcx.sh <openroad_sg13_dir>}"

for mdir in "$OR_DIR"/*/; do
  [ -d "$mdir" ] || continue
  name=$(basename "$mdir")
  def_file=$(ls "$mdir"/*_routed.def 2>/dev/null | head -n 1 || true)
  [ -n "$def_file" ] || continue
  top=$(basename "$def_file" _routed.def)
  has_macros=0
  if grep -q "RM_IHPSG13" "$mdir/${top}_post_pnr.v" 2>/dev/null; then
    has_macros=1
  fi

  cat > "$mdir/rcx_and_3corner.tcl" <<EOF
set_thread_count 2
read_lef /views/sg13g2_tech.lef
read_lef /views/sg13g2_stdcell.lef
if {$has_macros} {
  read_lef /views/RM_IHPSG13_1P_8192x32_c4.lef
  read_lef /views/RM_IHPSG13_1P_4096x16_c3_bm_bist.lef
}
read_liberty /views/sg13g2_stdcell_typ_1p20V_25C.lib
if {$has_macros} {
  read_liberty /views/RM_IHPSG13_1P_8192x32_c4_typ_1p20V_25C.lib
  read_liberty /views/RM_IHPSG13_1P_4096x16_c3_bm_bist_typ_1p20V_25C.lib
}
read_def /work/${top}_routed.def
read_sdc /work/${top}.sdc
define_process_corner -ext_model_index 0 X
extract_parasitics -ext_model_file /views/IHP_rcx_patterns.rules
write_spef /work/${top}_rcx.spef
exit
EOF

  docker run --rm \
    -v "$PD_ROOT":/pd:ro \
    -v "$SG13_VIEWS":/views:ro \
    -v "$mdir":/work \
    ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 10 180 openroad -exit /work/rcx_and_3corner.tcl" > "$mdir/rcx.log" 2>&1

  cat > "$mdir/sta_3corner_rcx.tcl" <<EOF
foreach corner {SS TT FF} {
  puts "=== CORNER_RCX_STA: \$corner ==="
  if {\$corner eq "SS"} {
    read_liberty /corners/sg13g2_stdcell_slow_1p08V_125C.lib
    if {$has_macros} {
      read_liberty /corners/RM_IHPSG13_1P_8192x32_c4_slow_1p08V_125C.lib
      read_liberty /corners/RM_IHPSG13_1P_4096x16_c3_bm_bist_slow_1p08V_125C.lib
    }
  } elseif {\$corner eq "TT"} {
    read_liberty /views/sg13g2_stdcell_typ_1p20V_25C.lib
    if {$has_macros} {
      read_liberty /views/RM_IHPSG13_1P_8192x32_c4_typ_1p20V_25C.lib
      read_liberty /views/RM_IHPSG13_1P_4096x16_c3_bm_bist_typ_1p20V_25C.lib
    }
  } else {
    read_liberty /corners/sg13g2_stdcell_fast_1p32V_m40C.lib
    if {$has_macros} {
      read_liberty /corners/RM_IHPSG13_1P_8192x32_c4_fast_1p32V_m55C.lib
      read_liberty /corners/RM_IHPSG13_1P_4096x16_c3_bm_bist_fast_1p32V_m55C.lib
    }
  }
  read_verilog /work/${top}_post_pnr.v
  link_design $top
  read_sdc /work/${top}.sdc
  read_spef /work/${top}_rcx.spef
  report_worst_slack -max
  report_worst_slack -min
  report_tns
  report_power
}
exit
EOF

  docker run --rm \
    -v "$PD_ROOT":/pd:ro \
    -v "$SG13_VIEWS":/views:ro \
    -v "$SG13_CORNERS":/corners:ro \
    -v "$mdir":/work \
    ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 10 180 sta -exit /work/sta_3corner_rcx.tcl" > "$mdir/sta_3corner_rcx.log" 2>&1

  echo "=== RCX 3-CORNER SUMMARY: $name ($top) ==="
  grep -E "CORNER_RCX_STA|worst slack|tns|Total " "$mdir/sta_3corner_rcx.log" || true
done
