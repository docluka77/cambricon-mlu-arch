#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:?Pass a new proof directory}
mkdir -- "$out"
out=$(realpath -- "$out")
yosys -m slang -p "read_slang --top check rtl/mlu_oam_recovery.sv formal/oam_recovery/check.sv; prep -top check -flatten; async2sync; memory_map; opt -full; dffunmap; opt_clean; check -assert; write_smt2 -wires \"$out/recovery.smt2\""
for prop in assert assume cover;do grep -q "yosys-smt2-$prop" "$out/recovery.smt2";done
yosys-smtbmc -s bitwuzla --noprogress -t 20 -m check "$out/recovery.smt2"
yosys-smtbmc -s bitwuzla --noprogress -c -t 20 -m check "$out/recovery.smt2"
