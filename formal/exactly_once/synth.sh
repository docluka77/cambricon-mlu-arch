#!/usr/bin/env bash
# VIEWS contains nominal SG13 libraries. CORNERS contains SS/FF cells.
set -euo pipefail
: "${VIEWS:?absolute SG13 view directory}" "${CORNERS:?absolute SS/FF directory}"
mkdir "$1"
out=$(realpath "$1")
base=$(cd "$(dirname "$0")/../../" && pwd)
cd "$out"
L="$VIEWS/sg13g2_stdcell_typ_1p20V_25C.lib"
printf 'set_driving_cell sg13g2_buf_2\nset_load 5\n' >driver.constr
echo 'strash; dc2; strash; &get -n; &nf -D 20000; &put; buffer -p -N 10; upsize -D 20000; dnsize -D 20000' >buffer.abc
mapping="-constr driver.constr -script buffer.abc"
if [ "${UNBUFFERED:-0}" = 1 ];then mapping="";fi
for block in after before ack implicit;do
  opt=""
  case "$block" in
  after|before) top=link_slice;src="$base/rtl/mlu_link_guard.sv $base/formal/exactly_once/bench.sv";if [ "$block" = before ];then opt="-DORIGINAL";fi;;
  ack|implicit) top=mlu_oam_recovery;src="$base/rtl/mlu_oam_recovery.sv"
    if [ "$block" = ack ];then opt="-G ACK_ERASURE=1";fi;;
  esac
  echo "$block $top"
  yosys -m slang -p "read_slang $opt --top $top $src; synth -flatten -noabc -top $top; read_liberty -lib -ignore_miss_dir -ignore_miss_func $L; dfflibmap -liberty $L; abc -liberty $L $mapping; clean; check -assert; stat -liberty $L; write_verilog -noattr -noexpr -nohex -nodec $block.v" >"$block.log" 2>&1
  grep 'Chip area' "$block.log"|tail -1
  for speed in ss tt ff;do
    BLOCK="$block" SPEED="$speed" sta -no_init -threads 1 -exit "$base/formal/exactly_once/delay.tcl" >"$block.$speed.log" 2>&1
    grep -q STA_DONE "$block.$speed.log"
    grep "^worst" "$block.$speed.log"
  done
done
