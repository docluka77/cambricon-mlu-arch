#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
base='read_slang --top check -Irtl rtl/mlu_pkg.sv rtl/mlu_sram_score_tx.sv formal/score_tx/check.sv; prep -top check -flatten; async2sync; opt; check -assert'
seq='sat -seq 10 -set-at 1 rst_n 0 -set rst_n 1 -show-ports'
yosys -m slang -p "$base; $seq -verify -prove bad 0; $seq -falsify -prove hit 0"
