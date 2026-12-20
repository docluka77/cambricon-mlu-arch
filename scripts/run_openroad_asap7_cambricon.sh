#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_openroad_asap7_cambricon.sh
# Description: ASAP7 7nm FinFET (9-Metal M1-M9) Physical Synthesis & Full
#              OpenROAD PnR + OpenRCX Real 7nm SPEF + 3-Corner (SS/TT/FF)
#              OpenSTA Signoff Flow for Cambricon MLU Commercial RTL Subsystems
#              (including 2x fakeram7_2048x39 Hard SRAM Macro Bank).
# Usage:
#   [CAM_ENV_SH=/path/to/env.sh] [PD_ROOT=/path/to/pd] \
#     [ASAP7_PDK=/path/to/asap7_pdk] [ONLY_BLOCKS="pmu_clock_gate ..."] \
#     bash scripts/run_openroad_asap7_cambricon.sh [out_dir]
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
ASAP7_PDK="${ASAP7_PDK:?Set ASAP7_PDK to OpenROAD ASAP7 platform directory}"
OUT="${1:-$CAM_WORK/openroad_asap7_$(date +%Y%m%d_%H%M%S)}"
OR_TIMEOUT="${OR_TIMEOUT:-900}"
OR_THREADS="${OR_THREADS:-4}"
ONLY_BLOCKS="${ONLY_BLOCKS:-}"

mkdir -p "$OUT"
cd "$CAM_REPO"

MERGED_TT="$OUT/asap7_RVT_TT_yosys.lib"
if [ ! -s "$MERGED_TT" ]; then
  python3 "$CAM_REPO/scripts/prepare_asap7_yosys_lib.py" "$ASAP7_PDK" "$MERGED_TT"
fi

cat > "$OUT/asap7_fakeram_bb.v" <<'EOF'
(* blackbox *)
module fakeram7_2048x39 (
  output [38:0] rd_out,
  input  [10:0] addr_in,
  input         we_in,
  input  [38:0] wd_in,
  input         clk,
  input         ce_in
);
endmodule
EOF

should_run() {
  local name="$1"
  if [ -z "$ONLY_BLOCKS" ]; then
    return 0
  fi
  for b in $ONLY_BLOCKS; do
    if [ "$b" = "$name" ]; then
      return 0
    fi
  done
  return 1
}

run_asap7_pnr() {
  local name="$1"
  local top="$2"
  local clk_port="$3"
  local clk_ps="$4"
  local has_macros="$5"
  local die_spec="$6"
  local core_spec="$7"
  local max_layer="$8"
  local do_repair="$9"
  local abc_mode="${10}"
  local slang_args="${11}"
  shift 11
  local files=("$@")

  should_run "$name" || return 0

  local mdir="$OUT/$name"
  mkdir -p "$mdir"

  local y_files=""
  if [ "$has_macros" = "1" ]; then
    y_files="$OUT/asap7_fakeram_bb.v"
  fi
  for f in "${files[@]}"; do
    y_files="$y_files $CAM_REPO/$f"
  done

  local abc_cmd="abc -fast -D $clk_ps -liberty $MERGED_TT"
  if [ "$abc_mode" = "fast_nodelay" ]; then
    abc_cmd="abc -fast -liberty $MERGED_TT"
  fi

  if [ -f "$mdir/${top}_asap7.v" ] && grep -q "Chip area for module" "$mdir/yosys.log" 2>/dev/null; then
    echo ">>> [Yosys-ASAP7] Reusing existing mapped netlist for $name ($top)"
  else
    echo ">>> [Yosys-ASAP7] Synthesizing $name ($top) [clk=${clk_ps}ps abc=$abc_mode $slang_args] ..."
    yosys -m slang -p "
      read_slang --single-unit --top $top -I$CAM_REPO/rtl -I$CAM_REPO/sram_ip $slang_args $y_files
      hierarchy -check -top $top
      proc; opt_expr; opt_clean; opt_dff; opt_clean; fsm; opt_clean; memory; opt_clean
      opt_dff; opt_clean
      techmap; opt_clean
      techmap -map $ASAP7_PDK/yoSys/cells_latch_R.v; opt_clean
      dfflibmap -liberty $MERGED_TT
      $abc_cmd
      setundef -zero
      hilomap -hicell TIEHIx1_ASAP7_75t_R H -locell TIELOx1_ASAP7_75t_R L
      splitnets
      opt_clean -purge
      stat -liberty $MERGED_TT
      write_verilog -noattr -noexpr $mdir/${top}_asap7.v
    " > "$mdir/yosys.log" 2>&1 || {
      echo "YOSYS FAILED on $name:"
      tail -n 30 "$mdir/yosys.log"
      return 1
    }
  fi

  local aldff_cnt
  aldff_cnt="$(grep -c "ALDFF" "$mdir/${top}_asap7.v" 2>/dev/null || true)"
  echo ">>> [$name] UNMAPPED_ALDFF_BLACKBOX_COUNT=$aldff_cnt"
  grep -E "Number of cells:|Chip area for module" "$mdir/yosys.log" | tail -n 4 || true

  if [ "$clk_port" = "wclk_i:rclk_i" ]; then
    cat > "$mdir/${top}.sdc" <<EOF
create_clock -name wclk -period $clk_ps [get_ports wclk_i]
create_clock -name rclk -period $clk_ps [get_ports rclk_i]
set_clock_groups -asynchronous -group {wclk} -group {rclk}
set_input_delay  [expr $clk_ps * 0.20] -clock wclk [get_ports {wrst_ni wvalid_i wdata_i*}]
set_input_delay  [expr $clk_ps * 0.20] -clock rclk [get_ports {rrst_ni rready_i}]
set_output_delay [expr $clk_ps * 0.20] -clock wclk [get_ports {wready_o wfull_o}]
set_output_delay [expr $clk_ps * 0.20] -clock rclk [get_ports {rvalid_o rdata_o* rempty_o}]
set_clock_uncertainty 25 [all_clocks]
set_load 4.0 [all_outputs]
EOF
  else
    cat > "$mdir/${top}.sdc" <<EOF
create_clock -name core_clk -period $clk_ps [get_ports $clk_port]
set_input_delay  [expr $clk_ps * 0.20] -clock core_clk [all_inputs -no_clocks]
set_output_delay [expr $clk_ps * 0.20] -clock core_clk [all_outputs]
set_clock_uncertainty 25 [get_clocks core_clk]
set_load 4.0 [all_outputs]
EOF
  fi

  local fp_cmd="initialize_floorplan -die_area {$die_spec} -core_area {$core_spec} -site asap7sc7p5t"
  if [ "$die_spec" = "AUTO" ]; then
    fp_cmd="initialize_floorplan -utilization $core_spec -aspect_ratio 1.0 -core_space 4.0 -site asap7sc7p5t"
  fi

  local repair_cmd=""
  local timing_repair_cmd=""
  if [ "$do_repair" = "1" ]; then
    repair_cmd="estimate_parasitics -placement
repair_design -slew_margin 10 -cap_margin 10
detailed_placement"
    timing_repair_cmd="estimate_parasitics -placement
repair_timing -setup -repair_tns 15 -max_passes 2
detailed_placement"
  elif [ "$do_repair" = "2" ]; then
    repair_cmd="estimate_parasitics -placement
repair_design -slew_margin 10 -cap_margin 10
detailed_placement"
    timing_repair_cmd="estimate_parasitics -placement
repair_timing -setup -repair_tns 5 -max_passes 1
detailed_placement"
  fi

  cat > "$mdir/pnr.tcl" <<EOF
set_thread_count $OR_THREADS
read_lef /pdk/lef/asap7_tech_1x_201209.lef
read_lef /pdk/lef/asap7sc7p5t_28_R_1x_220121a.lef
if {$has_macros} {
  read_lef /pdk/lef/fakeram7_2048x39.lef
}
foreach lib [list \
  /pdk/lib/NLDM/asap7sc7p5t_SEQ_RVT_TT_nldm_220123.lib \
  /pdk/lib/NLDM/asap7sc7p5t_INVBUF_RVT_TT_nldm_220122.lib \
  /pdk/lib/NLDM/asap7sc7p5t_SIMPLE_RVT_TT_nldm_211120.lib \
  /pdk/lib/NLDM/asap7sc7p5t_AO_RVT_TT_nldm_211120.lib \
  /pdk/lib/NLDM/asap7sc7p5t_OA_RVT_TT_nldm_211120.lib] {
  read_liberty \$lib
}
if {$has_macros} {
  read_liberty /pdk/lib/NLDM/fakeram7_2048x39.lib
}
read_verilog /work/${top}_asap7.v
link_design $top
set_cmd_units -time ps -capacitance fF
set_dont_use {*x1p*_ASAP7* *xp*_ASAP7* SDF* ICG*}
read_sdc /work/${top}.sdc
source /pdk/setRC.tcl

$fp_cmd
source /pdk/openRoad/make_tracks.tcl
source /pdk/openRoad/pdn/global_connect.tcl
global_connect

if {$has_macros} {
  place_macro -macro_name u_asap7_sram_lo -location {8.100 10.800}  -orientation R0
  place_macro -macro_name u_asap7_sram_hi -location {81.000 10.800} -orientation R0
  cut_rows -halo_width_x 2.0 -halo_width_y 2.0
}

tapcell -distance 25 \
  -tapcell_master TAPCELL_ASAP7_75t_R \
  -endcap_master  TAPCELL_ASAP7_75t_R \
  -halo_width_x 2.0 -halo_width_y 2.0

place_pins -hor_layers M4 -ver_layers M5

source /pdk/openRoad/pdn/grid_strategy-M1-M2-M5-M6.tcl
pdngen

global_placement -density 0.45 -routability_driven -pad_left 1 -pad_right 1
repair_tie_fanout TIEHIx1_ASAP7_75t_R/H
repair_tie_fanout TIELOx1_ASAP7_75t_R/L
detailed_placement
$repair_cmd
check_placement -verbose

configure_cts_characterization -max_slew 100 -max_cap 40
clock_tree_synthesis -root_buf BUFx2_ASAP7_75t_R \
  -buf_list {BUFx2_ASAP7_75t_R BUFx4_ASAP7_75t_R BUFx8_ASAP7_75t_R} \
  -sink_clustering_enable
repair_clock_nets
detailed_placement
$timing_repair_cmd
write_verilog /work/${top}_repaired.v
puts "=== TT_POST_CTS_AREA ==="
report_design_area

set_global_routing_layer_adjustment M2-${max_layer} 0.25
set_routing_layers -signal M2-${max_layer} -clock M4-${max_layer}
global_route -congestion_iterations 60 -allow_congestion
estimate_parasitics -global_routing
puts "=== TT_POST_GRT_TIMING ==="
report_wns
report_tns
report_checks -path_delay max -digits 3
puts "=== TT_POST_GRT_POWER ==="
report_power
if {[info exists ::env(SKIP_DRT)] && \$::env(SKIP_DRT) eq "1"} {
  puts "=== SKIP_DRT_ENABLED ==="
  exit
}
detailed_route -output_drc /work/drc.rpt -droute_end_iter 30

write_def /work/${top}_routed.def
write_verilog /work/${top}_post_pnr.v
define_process_corner -ext_model_index 0 X
extract_parasitics -ext_model_file /pdk/rcx_patterns.rules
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

  echo ">>> [OpenROAD-ASAP7] Running full 7nm PnR + OpenRCX for $name ($top, M2-$max_layer, timeout=${OR_TIMEOUT}s) ..."
  docker run --rm --network none --user "$(id -u):$(id -g)" \
    -e SKIP_DRT="${SKIP_DRT:-0}" \
    -v "$PD_ROOT":/pd:ro \
    -v "$ASAP7_PDK":/pdk:ro \
    -v "$mdir":/work \
    ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 15 $OR_TIMEOUT openroad -no_init -threads $OR_THREADS -exit /work/pnr.tcl" > "$mdir/openroad.log" 2>&1 || {
    echo "OPENROAD FAILED/TIMED OUT on $name (falling back to best available netlist for 3-corner STA):"
    tail -n 20 "$mdir/openroad.log"
  }

  local sta_netlist="${top}_post_pnr.v"
  local spef_cmd="read_spef /work/${top}.spef"
  local sta_mode="POST_PNR_RCX"
  if [ ! -f "$mdir/${top}_post_pnr.v" ] || [ ! -f "$mdir/${top}.spef" ]; then
    if [ -f "$mdir/${top}_repaired.v" ]; then
      sta_netlist="${top}_repaired.v"
      spef_cmd="# post-CTS/repair_design buffered netlist"
      sta_mode="POST_CTS_REPAIRED"
    else
      sta_netlist="${top}_asap7.v"
      spef_cmd="# pre-PnR netlist (no SPEF)"
      sta_mode="PRE_PNR_FALLBACK"
    fi
  fi

  echo ">>> [OpenSTA-ASAP7-3Corner] Running isolated SS/TT/FF STA & Power for $name ($sta_mode: $sta_netlist) ..."
  : > "$mdir/sta_3corner.log"
  echo "=== STA_MODE: $sta_mode ===" >> "$mdir/sta_3corner.log"
  for corner in SS TT FF; do
    local simple_lib="asap7sc7p5t_SIMPLE_RVT_${corner}_nldm_211120.lib"
    if [ "$corner" = "FF" ]; then
      simple_lib="asap7sc7p5t_SIMPLE_RVT_FF_nldm_250407.lib"
    fi
    cat > "$mdir/sta_${corner}.tcl" <<EOF
puts "=== CORNER_STA: $corner ==="
foreach lib [list \
  /pdk/lib/NLDM/asap7sc7p5t_SEQ_RVT_${corner}_nldm_220123.lib \
  /pdk/lib/NLDM/asap7sc7p5t_INVBUF_RVT_${corner}_nldm_220122.lib \
  /pdk/lib/NLDM/${simple_lib} \
  /pdk/lib/NLDM/asap7sc7p5t_AO_RVT_${corner}_nldm_211120.lib \
  /pdk/lib/NLDM/asap7sc7p5t_OA_RVT_${corner}_nldm_211120.lib] {
  read_liberty \$lib
}
if {$has_macros} {
  read_liberty /pdk/lib/NLDM/fakeram7_2048x39.lib
}
read_verilog /work/$sta_netlist
link_design $top
set_cmd_units -time ps -capacitance fF
read_sdc /work/${top}.sdc
$spef_cmd
report_wns
report_tns
report_worst_slack -max
report_worst_slack -min
report_checks -path_delay max -digits 3
report_power
exit
EOF
    docker run --rm --network none --user "$(id -u):$(id -g)" \
      -v "$PD_ROOT":/pd:ro \
      -v "$ASAP7_PDK":/pdk:ro \
      -v "$mdir":/work \
      ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 10 180 sta -exit /work/sta_${corner}.tcl" >> "$mdir/sta_3corner.log" 2>&1 || true
  done

  echo ">>> [$name] SUMMARY:"
  grep -E "Design area|Total wire length|Total number of vias|number of violations|STA_MODE|CORNER_STA|worst slack|data arrival time|Total " \
    "$mdir/openroad.log" "$mdir/sta_3corner.log" 2>/dev/null | head -n 45 || true
}

# 1. Fine-Grained Dynamic Power/Clock Gating PMU
run_asap7_pnr pmu_clock_gate mlu_pmu_clock_gate clk_i 500 0 \
  "AUTO" "35" M7 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_pmu_clock_gate.sv

# 2. ASAP7 7nm Hard SRAM Macro Bank (2x fakeram7_2048x39 + SECDED ECC + FULL_WORD_WRITE_ONLY=1)
run_asap7_pnr sram_ecc_fakeram7 mlu_sram_sp_macro clk 667 1 \
  "0 0 115.0 190.0" "4.0 4.0 111.0 186.0" M8 1 fast_d "-DUSE_ASAP7_FAKERAM -G FULL_WORD_WRITE_ONLY=1" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv

# 3. 128-bit BANG ISA ICU (64B Cacheline Hazard Scoreboard)
run_asap7_pnr bang_icu mlu_bang_icu clk_i 667 0 \
  "AUTO" "28" M8 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_bang_icu.sv

# 4. Multiplier-Free 2D Strided MFU DMA Engine
run_asap7_pnr mfu_dma_engine mlu_mfu_dma_engine clk_i 667 0 \
  "AUTO" "28" M8 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_mfu_dma_engine.sv

# 5. Full 8-State Transaction Lifecycle Tracker (Exactly-Once Commit)
run_asap7_pnr tx_lifecycle_tracker mlu_tx_lifecycle_tracker clk 667 0 \
  "AUTO" "22" M8 1 fast_d "" \
  rtl/mlu_tx_lifecycle_tracker.sv

# 6. MLU-Link C2C SerDes PCS (CRC-16-CCITT + Go-Back-N Replay)
run_asap7_pnr c2c_serdes_pcs mlu_c2c_serdes_pcs clk 667 0 \
  "AUTO" "28" M8 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv

# 7. Reliable Multi-Stream PCS Link (4 Streams, WD=4, Reset-Immune dseq)
run_asap7_pnr reliable_pcs_link mlu_reliable_pcs_link clk 800 0 \
  "AUTO" "25" M8 1 fast_d "" \
  rtl/mlu_pkg.sv rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv

# 8. Grant-First Single-Mux MLU-Link NoC Router (CUT_READY_LOOP=1)
run_asap7_pnr link_noc_router mlu_link_noc_router clk 800 0 \
  "AUTO" "25" M9 2 fast_d "-G CUT_READY_LOOP=1" \
  rtl/mlu_pkg.sv rtl/mlu_link_noc_router.sv

# 9. Programmable Command Processor (IMEM=64, CMDQ=8, 4-Level HW Loop, 5 Traps)
run_asap7_pnr cmd_processor mlu_cmd_processor clk 800 0 \
  "AUTO" "25" M9 1 fast_d "-G IMEM_DEPTH=64 -G CMDQ_DEPTH=8" \
  rtl/mlu_pkg.sv rtl/mlu_cmd_processor.sv

# 10. Shared-Array 3-Stage GHz Pipelined Tensor Function Unit (PIPELINE_EN=1, PIPE_STAGES=3)
run_asap7_pnr tfu_fractal_mac mlu_tfu_fractal_mac clk_i 1000 0 \
  "AUTO" "28" M9 2 fast_d "-G PIPELINE_EN=1 -G PIPE_STAGES=3" \
  rtl/mlu_pkg.sv rtl/mlu_tfu_fractal_mac.sv

# 11. Zero-Divider 7-Stage GHz Vector & LLM Special Function Unit (DEEP_PIPE=1)
run_asap7_pnr vfu_sfu_pipe mlu_vfu_sfu_pipe clk_i 1000 0 \
  "AUTO" "28" M9 2 fast_d "-G DEEP_PIPE=1" \
  rtl/mlu_pkg.sv rtl/mlu_vfu_sfu_pipe.sv

# 12. Dual-Clock Gray-Coded Asynchronous CDC FIFO (Multi-Clock CTS + 0-DRC + SPEF)
run_asap7_pnr async_fifo_cdc mlu_async_fifo_cdc "wclk_i:rclk_i" 667 0 \
  "AUTO" "30" M8 1 fast_d "-G DATA_W=64 -G ADDR_W=4" \
  rtl/mlu_cdc_sync.sv rtl/mlu_async_fifo_cdc.sv

echo "=== OPENROAD_ASAP7_ALL_DONE: $OUT ==="
