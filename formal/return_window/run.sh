#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir "$1"
out=$(realpath "$1")
yosys -m slang -p "read_slang --top check rtl/mlu_collective_window.sv formal/return_window/check.sv; prep -top check -flatten; async2sync; memory_map; opt -full; dffunmap; opt_clean; check -assert; write_smt2 -wires $out/check.smt2" >"$out/yosys.log"
for prop in assert assume cover;do grep -q "yosys-smt2-$prop" "$out/check.smt2";done
for mode in '' -c;do
    yosys-smtbmc -s bitwuzla --noprogress -t 12 $mode -m check --dump-vcd "$out/check$mode.vcd" "$out/check.smt2"
done
