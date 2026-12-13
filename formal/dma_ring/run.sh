#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/../.."
mkdir "$1"
out=$(realpath "$1")
for top in window pipelined;do
    depth=19
    if [ "$top" = pipelined ];then depth=30;fi
    yosys -m slang -p "read_slang --top $top -Irtl rtl/mlu_c2c_serdes_pcs.sv rtl/mlu_pcs_ring.sv formal/dma_ring/check.sv; prep -top $top -flatten; async2sync; memory_map; opt -full; dffunmap; opt_clean; check -assert; write_smt2 -wires $out/$top.smt2" >"$out/$top.log"
    for prop in assert cover;do grep -q "yosys-smt2-$prop" "$out/$top.smt2";done
    for mode in '' -c;do
        timeout 240 yosys-smtbmc -s bitwuzla --noprogress -t "$depth" $mode -m "$top" --dump-vcd "$out/$top$mode.vcd" "$out/$top.smt2"
    done
done
