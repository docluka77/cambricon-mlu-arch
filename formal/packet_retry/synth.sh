#!/usr/bin/env bash
# VIEWS contains nominal SG13 libraries. CORNERS contains SS/FF cells.
set -euo pipefail
: "${VIEWS:?absolute SG13 view directory}" "${CORNERS:?absolute SS/FF directory}"
mkdir "$1"
out=$(realpath "$1")
base=$(cd "$(dirname "$0")/../../" && pwd)
cd "$out"
L="$VIEWS/sg13g2_stdcell_typ_1p20V_25C.lib"
for block in after before;do
  opt=""
  case "$block" in
  after|before) top=link_slice;src="$base/rtl/mlu_link_guard.sv $base/formal/packet_retry/bench.sv";if [ "$block" = before ];then opt="-DORIGINAL";fi;;
  esac
  echo "$block $top"
  yosys -m slang -p "read_slang $opt --top $top $src; synth -flatten -noabc -top $top; read_liberty -lib -ignore_miss_dir -ignore_miss_func $L; dfflibmap -liberty $L; abc -liberty $L; clean; check -assert; stat -liberty $L; write_verilog -noattr -noexpr -nohex -nodec $block.v" >"$block.log" 2>&1
  grep 'Chip area' "$block.log"|tail -1
  for speed in ss tt ff;do
    BLOCK="$block" SPEED="$speed" sta -no_init -threads 1 -exit "$base/formal/packet_retry/delay.tcl" >"$block.$speed.log" 2>&1
    grep -q STA_DONE "$block.$speed.log"
    grep "^worst" "$block.$speed.log"
  done
done
