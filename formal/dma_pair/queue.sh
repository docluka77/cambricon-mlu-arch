#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir "$1"
out=$(realpath "$1")
python3 -B formal/dma_pair/queue.py >"$out/queue.sv"
cd "$out"
yosys -m slang -p 'read_slang --top queue queue.sv; prep -top queue -flatten; async2sync; memory_map; opt -full; dffunmap; opt_clean; check -assert; write_smt2 -wires queue.smt2' >queue.log
for prop in assert cover;do grep -q "yosys-smt2-$prop" queue.smt2;done
for mode in '' -c;do
    timeout 150 yosys-smtbmc -s bitwuzla --noprogress -t 17 $mode -m queue --dump-vcd "queue$mode.vcd" queue.smt2
done
