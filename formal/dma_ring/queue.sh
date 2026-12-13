#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir "$1"
out=$(realpath "$1")
python3 -B formal/dma_ring/queue.py "$out/queue.sv"
yosys -m slang -p "read_slang --top queue $out/queue.sv; prep -top queue -flatten; async2sync; memory_map; opt; dffunmap; opt_clean; check -assert; write_smt2 -wires $out/queue.smt2" > "$out/yosys.log"
for prop in assert cover;do grep -q "yosys-smt2-$prop" "$out/queue.smt2";done
for mode in '' -c;do
    timeout 180 yosys-smtbmc -s bitwuzla --noprogress -t 26 $mode -m queue "$out/queue.smt2"
done
