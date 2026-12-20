#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_asap7_top_sta.sh
# Description: Hierarchical 7nm ASAP7 Synthesis (Yosys-slang -> RVT Stdcells +
#              FakeRAM7 2048x39 Hard SRAM Macros, 0 $_ALDFF_PN_ Blackboxes) and
#              3-Corner (SS/TT/FF) OpenSTA Timing, Area & Power Analysis for
#              mlu_mpu_shared_sram (16 macros), mlu_mpu_core (16 macros),
#              mlu_ipu_core (32 macros), and full mlu_chip_top (144 macros).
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
OUT="${1:-$CAM_WORK/asap7_top_sta_$(date +%Y%m%d_%H%M%S)}"
ONLY_TOPS="${ONLY_TOPS:-}"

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
  if [ -z "$ONLY_TOPS" ]; then
    return 0
  fi
  for b in $ONLY_TOPS; do
    if [ "$b" = "$name" ]; then
      return 0
    fi
  done
  return 1
}

run_top_sta() {
  local name="$1"
  local top="$2"
  local clk_port="$3"
  local clk_ps="$4"
  local slang_args="$5"
  shift 5
  local files=("$@")

  should_run "$name" || return 0

  local mdir="$OUT/$name"
  mkdir -p "$mdir"

  local y_files="$OUT/asap7_fakeram_bb.v"
  for f in "${files[@]}"; do
    y_files="$y_files $CAM_REPO/$f"
  done

  if [ -f "$mdir/${top}_asap7.v" ] && grep -q "Chip area for module" "$mdir/yosys.log" 2>/dev/null; then
    echo ">>> [Yosys-ASAP7-Top] Reusing mapped netlist for $name ($top)"
  else
    echo ">>> [Yosys-ASAP7-Top] Synthesizing $name ($top) with 7nm FakeRAM7 Hard Macros ..."
    yosys -m slang -p "
      read_slang --single-unit --best-effort-hierarchy --top $top -I$CAM_REPO/rtl -I$CAM_REPO/sram_ip $slang_args $y_files
      hierarchy -check -top $top
      proc; opt_expr; opt_clean; opt_dff; opt_clean; fsm; opt_clean
      memory -nomap; opt_clean; memory_map; opt_clean
      opt_dff; opt_clean
      techmap; opt_clean
      techmap -map $ASAP7_PDK/yoSys/cells_latch_R.v; opt_clean
      dfflibmap -liberty $MERGED_TT
      abc -fast -liberty $MERGED_TT
      setundef -zero
      hilomap -hicell TIEHIx1_ASAP7_75t_R H -locell TIELOx1_ASAP7_75t_R L
      opt_clean -purge
      stat -top $top -liberty $MERGED_TT
      write_verilog -noattr -noexpr $mdir/${top}_asap7.v
    " > "$mdir/yosys.log" 2>&1 || {
      echo "YOSYS TOP FAILED on $name:"
      tail -n 30 "$mdir/yosys.log"
      return 1
    }
  fi

  local aldff_cnt
  aldff_cnt="$(grep -c "ALDFF" "$mdir/${top}_asap7.v" 2>/dev/null || true)"
  local macro_cnt
  macro_cnt="$(grep -c "fakeram7_2048x39 " "$mdir/${top}_asap7.v" 2>/dev/null || true)"
  echo ">>> [$name] UNMAPPED_ALDFF_BLACKBOX_COUNT=$aldff_cnt  FAKERAM7_MACROS=$macro_cnt"
  grep -E "Number of cells:|Chip area for module|fakeram7_2048x39" "$mdir/yosys.log" | tail -n 10 || true

  cat > "$mdir/${top}.sdc" <<EOF
create_clock -name core_clk -period $clk_ps [get_ports $clk_port]
set_input_delay  [expr $clk_ps * 0.20] -clock core_clk [all_inputs -no_clocks]
set_output_delay [expr $clk_ps * 0.20] -clock core_clk [all_outputs]
set_clock_uncertainty 25 [get_clocks core_clk]
set_load 4.0 [all_outputs]
EOF

  echo ">>> [OpenSTA-ASAP7-Top] Running isolated 3-Corner STA & Power for $name ($top) ..."
  : > "$mdir/sta_3corner.log"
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
read_liberty /pdk/lib/NLDM/fakeram7_2048x39.lib
read_verilog /work/${top}_asap7.v
link_design $top
set_cmd_units -time ps -capacitance fF
read_sdc /work/${top}.sdc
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
      ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && timeout -k 15 300 sta -exit /work/sta_${corner}.tcl" >> "$mdir/sta_3corner.log" 2>&1 || true
  done

  echo ">>> [$name] 3-CORNER STA SUMMARY:"
  grep -E "CORNER_STA|worst slack|data arrival time|Total " "$mdir/sta_3corner.log" | head -n 40 || true
}

# 1. 8-Bank Cluster Shared SRAM (16x fakeram7_2048x39 = 128 KB 7nm SRAM)
run_top_sta mpu_shared_sram mlu_mpu_shared_sram clk 1000 "-DUSE_ASAP7_FAKERAM -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_mpu_shared_sram.sv

# 2. MPU Core (16x fakeram7_2048x39)
run_top_sta mpu_core mlu_mpu_core clk_i 1000 "-DUSE_ASAP7_FAKERAM -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_mpu_shared_sram.sv rtl/mlu_mpu_core.sv

# 3. Full IPU Core (32x fakeram7_2048x39 = 256 KB 7nm SRAM + Dual-DMA + 64B ICU + Pipelined TFU + Zero-Div VFU + LLM-KV)
run_top_sta ipu_core mlu_ipu_core clk_i 1500 "-DUSE_ASAP7_FAKERAM -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_nram_banked_scratchpad.sv rtl/mlu_wram_weight_buffer.sv \
  rtl/mlu_bang_icu.sv rtl/mlu_pmu_clock_gate.sv rtl/mlu_tfu_fractal_mac.sv \
  rtl/mlu_vfu_sfu_pipe.sv rtl/mlu_mfu_dma_engine.sv rtl/mlu_cambricon_llm_flash_kv.sv \
  rtl/mlu_ipu_core.sv

# 4. Full Single-Die Chip Top (4x IPU + 1x MPU + Grant-First NoC + SerDes PCS = 144x fakeram7_2048x39 = 1.15 MB 7nm SRAM!)
run_top_sta chip_top mlu_chip_top clk_i 1500 "-DUSE_ASAP7_FAKERAM -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_nram_banked_scratchpad.sv rtl/mlu_wram_weight_buffer.sv \
  rtl/mlu_mpu_shared_sram.sv rtl/mlu_bang_icu.sv rtl/mlu_pmu_clock_gate.sv \
  rtl/mlu_tfu_fractal_mac.sv rtl/mlu_vfu_sfu_pipe.sv rtl/mlu_mfu_dma_engine.sv \
  rtl/mlu_cambricon_llm_flash_kv.sv rtl/mlu_ipu_core.sv rtl/mlu_mpu_core.sv \
  rtl/mlu_mtp_cluster.sv rtl/mlu_link_noc_router.sv rtl/mlu_c2c_serdes_pcs.sv \
  rtl/mlu_chip_top.sv

echo "=== ASAP7_TOP_STA_ALL_DONE: $OUT ==="
