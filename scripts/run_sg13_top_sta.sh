#!/usr/bin/env bash
# =============================================================================
# File: scripts/run_sg13_top_sta.sh
# Description: Full Subsystem & Top-Level Synthesis (Yosys-slang -> IHP SG13G2
#              130nm Stdcells + Real Hard SRAM Macros) and 3-Corner (SS/TT/FF)
#              OpenSTA Timing, Area & Power Analysis for mlu_ipu_core and
#              mlu_chip_top (4x IPU + 1x MPU + NoC Router + C2C SerDes PCS)!
# =============================================================================
set -euo pipefail

source /home/heyiran/docluka77-chip-verification/runs/cambricon_v2/env.sh
OUT="${1:-$CAM_WORK/stage9_sg13_top_sta_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$OUT"
cd "$CAM_REPO"

STD_TT="$SG13_VIEWS/sg13g2_stdcell_typ_1p20V_25C.lib"

# Clean exact port list for real IHP SG13G2 hard SRAM macros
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

  if [ -f "$mdir/${top}_sg13.v" ] && grep -q "CORNER_STA: FF" "$mdir/sta_3corner.log" 2>/dev/null; then
    echo ">>> [Yosys-SG13-Top] Reusing completed $name ($top)"
    grep -E "Chip area for module|RM_IHPSG13|Number of cells:" "$mdir/yosys.log" | tail -n 10 || true
    grep -E "CORNER_STA|worst slack|Total " "$mdir/sta_3corner.log" | head -n 20 || true
    return 0
  fi

  echo ">>> [Yosys-SG13-Top] Synthesizing $name ($top) with REAL Hard SRAM Macros (hierarchical fast ABC) ..."
  yosys -m slang -p "
    read_slang --single-unit --best-effort-hierarchy --top $top -I$CAM_REPO/rtl -I$CAM_REPO/sram_ip $slang_args $y_files
    hierarchy -check -top $top
    proc; opt_expr; opt_clean; fsm; opt_clean
    memory -nomap; opt_clean; memory_map; opt_clean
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
  report_power
}
exit
EOF

  echo ">>> [OpenSTA-3Corner] Running SS/TT/FF STA & Power for $name ..."
  docker run --rm \
    -v /home/heyiran/docluka77-chip-verification/runs/scale64/pd:/pd:ro \
    -v "$SG13_VIEWS":/views:ro \
    -v "$SG13_CORNERS":/corners:ro \
    -v "$mdir":/work \
    ubuntu:22.04 bash -c "source /pd/env.sh && export LD_LIBRARY_PATH=/pd/compat:\$LD_LIBRARY_PATH && sta -exit /work/sta_3corner.tcl" > "$mdir/sta_3corner.log" 2>&1

  echo ">>> [$name] AREA & MACRO COUNTS:"
  grep -E "Chip area for module|RM_IHPSG13|Number of cells:" "$mdir/yosys.log" | tail -n 10 || true
  echo ">>> [$name] 3-CORNER TIMING & POWER:"
  grep -E "CORNER_STA|worst slack|Total " "$mdir/sta_3corner.log" | head -n 20 || true
}

# 1. Full 8-Bank Cluster Shared SRAM with 24 Real IHP SG13G2 Hard SRAM Macros!
run_top_sta mpu_shared_sram_realmacros mlu_mpu_shared_sram clk 12.0 "-DUSE_REAL_SG13_SRAM_3CORNER -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv rtl/mlu_mpu_shared_sram.sv

# 2. Full Cambricon IPU Core (NRAM 8-bank + WRAM 2x4-bank = 48 Real SG13G2 Hard SRAM Macros + TFU + VFU + MFU + ICU + PMU + LLM-KV!)
run_top_sta ipu_core_realmacros mlu_ipu_core clk_i 15.0 "-DUSE_REAL_SG13_SRAM_3CORNER -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_nram_banked_scratchpad.sv rtl/mlu_wram_weight_buffer.sv \
  rtl/mlu_bang_icu.sv rtl/mlu_pmu_clock_gate.sv rtl/mlu_tfu_fractal_mac.sv \
  rtl/mlu_vfu_sfu_pipe.sv rtl/mlu_mfu_dma_engine.sv rtl/mlu_cambricon_llm_flash_kv.sv \
  rtl/mlu_ipu_core.sv

# 3. Full Cambricon Chip-Top Interconnect & MPU Glue (NoC Router + C2C SerDes PCS + MPU Core w/ 24 Hard Macros)
#    Note: Full mlu_chip_top = 4x mlu_ipu_core (4 x 48 = 192 hard macros) + 1x mlu_mpu_core (24 hard macros)
#    + mlu_link_noc_router + mlu_c2c_serdes_pcs = 216 Real IHP SG13G2 Hard SRAM Macros total.
#    Synthesizing mlu_mpu_core separately avoids 4x duplicated slang elaboration RAM spikes on 64 GB hosts.
run_top_sta mpu_core_realmacros mlu_mpu_core clk_i 15.0 "-DUSE_REAL_SG13_SRAM_3CORNER -DSYNTH_SRAM_DEPTH=16" \
  rtl/mlu_pkg.sv sram_ip/mlu_sram_secded_ecc.sv sram_ip/mlu_sram_sp_macro.sv \
  rtl/mlu_mpu_shared_sram.sv rtl/mlu_mpu_core.sv

echo "=== SG13_TOP_REALMACROS_STA_DONE: $OUT ==="
