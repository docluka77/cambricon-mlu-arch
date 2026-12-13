#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir "$1"
out=$(realpath "$1")
for kind in phase receipt; do
  src=rtl/mlu_link_guard.sv
  if [ "$kind" = receipt ];then src=rtl/mlu_oam_recovery.sv;fi
  yosys -m slang -p "read_slang --top check $src formal/exactly_once/$kind.sv; prep -top check -flatten; async2sync; memory_map; opt -full; dffunmap; opt_clean; check -assert; write_smt2 -wires $out/$kind.smt2" >"$out/$kind.log"
  for prop in assert assume cover;do grep -q "yosys-smt2-$prop" "$out/$kind.smt2";done
  for mode in '' -c;do
    yosys-smtbmc -s bitwuzla --noprogress -t 20 $mode -m check --dump-vcd "$out/$kind$mode.vcd" "$out/$kind.smt2"
  done
done
