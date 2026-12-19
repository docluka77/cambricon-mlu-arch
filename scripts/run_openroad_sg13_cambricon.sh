#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_openroad_sg13_cambricon.sh
# Description: Real IHP SG13G2 (130nm BiCMOS) Physical Synthesis & Full OpenROAD
#              PnR + OpenRCX SPEF + Multi-Corner (SS/TT/FF) OpenSTA Timing &
#              Power Flow for Cambricon MLU Subsystems WITH REAL HARD SRAM MACROS!
# Usage:
#   [CAM_ENV_SH=/path/to/env.sh] [PD_ROOT=/path/to/pd] \
#     [SG13_VIEWS=/path/to/views] [SG13_CORNERS=/path/to/corners] \
#     bash scripts/run_openroad_sg13_cambricon.sh [out_dir]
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
OUT="${1:-$CAM_WORK/openroad_sg13_$(date +%Y%m%d_%H%M%S)}"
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

run_sg13_pnr() {
  local name="$1"
  local top="$2"
  local clk_port="$3"
  local clk_ns="$4"
  local has_macros="$5"
  local die_spec="$6"
  local core_spec="$7"
  local do_repair="$8"
  local abc_mode="$9"
  local slang_args="${10}"
  shift 10
  local files=("$@")
  local mdir="$OUT/$name"
  mkdir -p "$mdir"

  local y_files=""
  if [ "$has_macros" = "1" ]; then
    y_files="$OUT/sg13_sram_bb.v"
  fi
  for f in "${files[@]}"; do
    y_files="$y_files $CAM_REPO/$f"
  done

  local abc_cmd="abc -fast -D $(awk "BEGIN{printf \"%.0f\", $clk_ns * 1000}") -liberty $STD_TT"
  if [ "$abc_mode" = "fast_nodelay" ]; then
    abc_cmd="abc -fast -liberty $STD_TT"
  fi

  if [ -f "$mdir/${top}_sg13.v" ] && grep -q "Chip area for module" "$mdir/yosys.log" 2>/dev/null; then
    echo ">>> [Yosys-SG13] Reusing existing mapped netlist for $name ($top)"
  else
    echo ">>> [Yosys-SG13] Synthesizing $name ($top) [abc=$abc_mode $slang_args] ..."
    yosys -m slang -p "
      read_slang --single-unit --top $top -I$CAM_REPO/rtl -I$CAM_REPO/sram_ip $slang_args $y_files
      hierarchy -check -top $top
      proc; opt_expr; opt_clean; opt_dff; opt_clean; fsm; opt_clean; memory; opt_clean
      opt_dff; opt_clean
      techmap; opt_clean
      dfflibmap -liberty $STD_TT
      $abc_cmd
      setundef -zero
      hilomap -hicell sg13g2_tiehi L_HI -locell sg13g2_tielo L_LO
      splitnets
      opt_clean -purge
      stat -liberty $STD_TT
      write_verilog -noattr -noexpr $mdir/${top}_sg13.v
    " > "$mdir/yosys.log" 2>&1 || {
      echo "YOSYS FAILED on $name:"
      tail -n 30 "$mdir/yosys.log"
      return 1
    }
  fi
  grep -E "Number of cells:|Chip area for module" "$mdir/yosys.log" | tail -n 4 || true

  cat > "$mdir/${top}.sdc" <<EOF
create_clock -name core_clk -period $clk_ns [get_ports $clk_port]
set_input_delay  [expr $clk_ns * 0.2] -clock core_clk [all_inputs -no_clocks]
set_output_delay [expr $clk_ns * 0.2] -clock core_clk [all_outputs]
set_clock_uncertainty 0.2 [get_clocks core_clk]
EOF

  local fp_cmd="initialize_floorplan -die_area {$die_spec} -core_area {$core_spec} -site CoreSite"
  if [ "$die_spec" = "AUTO" ]; then
    fp_cmd="initialize_floorplan -utilization $core_spec -aspect_ratio 1.0 -core_space 30 -site CoreSite"
  fi

  local repair_cmd=""
  if [ "$do_repair" = "1" ]; then
    repair_cmd="estimate_parasitics -placement
repair_design
detailed_placement"
  fi

  cat > "$mdir/pnr.tcl" <<EOF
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
read_verilog /work/${top}_sg13.v
link_design $top
read_sdc /work/${top}.sdc
source /views/setRC.tcl

$fp_cmd
source /views/make_tracks.tcl

add_global_connection -net {VDD} -pin_pattern {^VDD!?$} -power
add_global_connection -net {VDD} -pin_pattern {^VDDARRAY!?$} -power
add_global_connection -net {VDD} -pin_pattern {^VDDPE$}
add_global_connection -net {VDD} -pin_pattern {^VDDCE$}
add_global_connection -net {VSS} -pin_pattern {^VSS!?$} -ground
add_global_connection -net {VSS} -pin_pattern {^VSSE$}
global_connect

if {$has_macros} {
  place_macro -macro_name u_sg13_data_lo   -location {120 120}  -orientation R0
  place_macro -macro_name u_sg13_data_hi   -location {120 900}  -orientation R0
  place_macro -macro_name u_sg13_ecc_macro -location {1800 120} -orientation R0
  cut_rows -halo_width_x 20 -halo_width_y 20
}

place_pins -hor_layers Metal3 -ver_layers Metal4

set_voltage_domain -name {CORE} -power {VDD} -ground {VSS}
define_pdn_grid -name {grid} -voltage_domains {CORE} -pins {TopMetal1 TopMetal2}
add_pdn_ring -grid {grid} -layers {TopMetal1 TopMetal2} -widths {5.0} -spacings {2.0} -core_offsets {4.5}
add_pdn_stripe -grid {grid} -layer {Metal1} -width {0.44} -pitch {7.56} -offset {0} -followpins -extend_to_core_ring
add_pdn_stripe -grid {grid} -layer {TopMetal1} -width {2.200} -pitch {75.6} -offset {13.600} -extend_to_core_ring
add_pdn_stripe -grid {grid} -layer {TopMetal2} -width {2.200} -pitch {75.6} -offset {13.600} -extend_to_core_ring
add_pdn_connect -grid {grid} -layers {Metal1 TopMetal1}
add_pdn_connect -grid {grid} -layers {TopMetal1 TopMetal2}
if {$has_macros} {
  define_pdn_grid -macro -default -name {sram_grid} -voltage_domains {CORE} -halo {10 10}
  add_pdn_connect -grid {sram_grid} -layers {Metal4 TopMetal1}
  add_pdn_connect -grid {sram_grid} -layers {TopMetal1 TopMetal2}
}
pdngen

global_placement -density 0.60 -routability_driven -pad_left 1 -pad_right 1
repair_tie_fanout sg13g2_tiehi/L_HI
repair_tie_fanout sg13g2_tielo/L_LO
detailed_placement
$repair_cmd
check_placement -verbose

configure_cts_characterization -max_slew 1.5 -max_cap 0.3
clock_tree_synthesis -root_buf sg13g2_buf_8 -buf_list {sg13g2_buf_2 sg13g2_buf_4 sg13g2_buf_8} -sink_clustering_enable
repair_clock_nets
detailed_placement

set_routing_layers -signal Metal2-Metal5 -clock Metal2-Metal5
global_route -congestion_iterations 40 -allow_congestion
detailed_route -output_drc /work/drc.rpt -droute_end_iter 20

write_def /work/${top}_routed.def
write_verilog /work/${top}_post_pnr.v
define_process_corner -ext_model_index 0 X
extract_parasitics -ext_model_file /views/IHP_rcx_patterns.rules
write_spef /work/${top}.spef

puts "=== TT_POST_PNR_AREA ==="
report_design_area
puts "=== TT_POST_PNR_TIMING ==="
report_wns
report_tns
report_checks -path_delay max -fields {slew cap input_pins nets fanout} -digits 3
puts "=== TT_POST_PNR_POWER ==="
report_power
exit
EOF

  echo ">>> [OpenROAD-SG13] Running full PnR + OpenRCX for $name ($top) ..."
  docker run --rm \
    -v "$PD_ROOT":/pd:ro \
    -v "$SG13_VIEWS":/views:ro \
    -v "$SG13_CORNERS":/corners:ro \
    -v "$mdir":/work \
    ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 10 420 openroad -exit /work/pnr.tcl" > "$mdir/openroad.log" 2>&1 || {
    echo "OPENROAD FAILED/TIMED OUT on $name (falling back to pre-PnR 3-corner STA):"
    tail -n 15 "$mdir/openroad.log"
  }

  local sta_netlist="${top}_post_pnr.v"
  local spef_cmd="read_spef /work/${top}.spef"
  if [ ! -f "$mdir/${top}_post_pnr.v" ] || [ ! -f "$mdir/${top}.spef" ]; then
    sta_netlist="${top}_sg13.v"
    spef_cmd="# pre-PnR netlist (no SPEF)"
  fi

  cat > "$mdir/sta_3corner.tcl" <<EOF
foreach corner {SS TT FF} {
  puts "=== CORNER_STA: \$corner ==="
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
  read_verilog /work/$sta_netlist
  link_design $top
  read_sdc /work/${top}.sdc
  $spef_cmd
  report_wns
  report_tns
  report_worst_slack -max
  report_worst_slack -min
  report_power
}
exit
EOF

  echo ">>> [OpenSTA-3Corner] Running SS/TT/FF STA & Power for $name ($sta_netlist) ..."
  docker run --rm \
    -v "$PD_ROOT":/pd:ro \
    -v "$SG13_VIEWS":/views:ro \
    -v "$SG13_CORNERS":/corners:ro \
    -v "$mdir":/work \
    ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 10 180 sta -exit /work/sta_3corner.tcl" > "$mdir/sta_3corner.log" 2>&1 || true

  echo ">>> [$name] SUMMARY:"
  grep -E "Design area|Total wire length|Total number of vias|number of violations|CORNER_STA|worst slack|Total " \
    "$mdir/openroad.log" "$mdir/sta_3corner.log" 2>/dev/null | head -n 35 || true
}

# 1. Real Hard SRAM Macro + Hsiao SECDED ECC + FULL_WORD_WRITE_ONLY=1 (breaks false RMW comb loop!)
run_sg13_pnr sram_ecc_hardmacro mlu_sram_sp_macro clk 10.0 1 \
  "0 0 2450 1750" "20 20 2430 1730" 0 fast_d "-DUSE_REAL_SG13_SRAM_3CORNER -G FULL_WORD_WRITE_ONLY=1" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv

# 2. Fine-Grained Dynamic Power/Clock Gating PMU
run_sg13_pnr pmu_clock_gate mlu_pmu_clock_gate clk_i 6.0 0 \
  "AUTO" "25" 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_pmu_clock_gate.sv

# 3. 128-bit BANG ISA ICU (Upgraded 64B Cacheline Hazard Scoreboard)
run_sg13_pnr bang_icu mlu_bang_icu clk_i 6.0 0 \
  "AUTO" "30" 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_bang_icu.sv

# 4. Full 8-State Transaction Lifecycle Tracker (Exactly-Once Commit)
run_sg13_pnr tx_lifecycle_tracker mlu_tx_lifecycle_tracker clk 6.0 0 \
  "AUTO" "35" 1 fast_d "" \
  rtl/mlu_tx_lifecycle_tracker.sv

# 5. Multiplier-Free 2D Strided MFU DMA Engine
run_sg13_pnr mfu_dma_engine mlu_mfu_dma_engine clk_i 6.0 0 \
  "AUTO" "20" 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_mfu_dma_engine.sv

# 6. MLU-Link C2C SerDes PCS (CRC-16-CCITT + Go-Back-N Replay Buffer)
run_sg13_pnr c2c_serdes_pcs mlu_c2c_serdes_pcs clk 6.0 0 \
  "AUTO" "20" 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv

# 7. Grant-First Single-Mux MLU-Link NoC Router (CUT_READY_LOOP=1)
run_sg13_pnr link_noc_router mlu_link_noc_router clk 8.0 0 \
  "AUTO" "20" 1 fast_d "-G CUT_READY_LOOP=1" \
  rtl/mlu_pkg.sv rtl/mlu_link_noc_router.sv

# 8. Shared-Array 2-Stage Pipelined Tensor Function Unit (PIPELINE_EN=1)
run_sg13_pnr tfu_fractal_mac mlu_tfu_fractal_mac clk_i 12.0 0 \
  "AUTO" "25" 0 fast_nodelay "-G PIPELINE_EN=1" \
  rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv

# 9. Zero-Divider Shared-16-Mult Vector & LLM Special Function Unit
run_sg13_pnr vfu_sfu_pipe mlu_vfu_sfu_pipe clk_i 12.0 0 \
  "AUTO" "25" 0 fast_nodelay "" \
  rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv

echo "=== OPENROAD_SG13_ALL_DONE: $OUT ==="
