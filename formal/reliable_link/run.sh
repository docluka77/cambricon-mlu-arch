#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p "$1"
out=$(realpath "$1")
top=reliable_link_check
depth=16
yosys -m slang -p "read_slang --top $top -Irtl rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_reliable_pcs_link.sv formal/reliable_link/check.sv; prep -top $top -flatten; async2sync; memory_map; opt -full; dffunmap; opt_clean; check -assert; write_smt2 -wires $out/$top.smt2" >"$out/$top.log"
for prop in assert cover; do grep -q "yosys-smt2-$prop" "$out/$top.smt2"; done
for mode in '' -c; do
    timeout 240 yosys-smtbmc -s bitwuzla --noprogress -t "$depth" $mode -m "$top" --dump-vcd "$out/$top$mode.vcd" "$out/$top.smt2"
done
