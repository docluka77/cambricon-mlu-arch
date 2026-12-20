#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="${1:-$ROOT/formal/tfu_pipelined/work}"
rm -rf "$WORK" && mkdir -p "$WORK"
cat > "$WORK/tfu_pipelined.sby" <<EOF
[tasks]
bmc_allprec
bmc_deep
cover
bmc_allprec_3s
bmc_deep_3s
cover_3s

[options]
bmc_allprec: mode bmc
bmc_allprec: depth 7
bmc_deep: mode bmc
bmc_deep: depth 12
cover: mode cover
cover: depth 10
bmc_allprec_3s: mode bmc
bmc_allprec_3s: depth 8
bmc_deep_3s: mode bmc
bmc_deep_3s: depth 13
cover_3s: mode cover
cover_3s: depth 11

[engines]
smtbmc bitwuzla

[script]
read -formal -sv -I$ROOT/rtl $ROOT/rtl/mlu_pkg.sv $ROOT/rtl/mlu_tfu_fractal_mac.sv $ROOT/formal/tfu_pipelined/check.sv
bmc_deep: chparam -set DEEP_INT_ONLY 1 tfu_pipelined_formal
bmc_allprec_3s: chparam -set PIPE_STAGES 3 tfu_pipelined_formal
bmc_deep_3s: chparam -set DEEP_INT_ONLY 1 -set PIPE_STAGES 3 tfu_pipelined_formal
cover_3s: chparam -set PIPE_STAGES 3 tfu_pipelined_formal
prep -top tfu_pipelined_formal
flatten
opt -full
opt_share
opt_clean

[files]
$ROOT/rtl/mlu_pkg.sv
$ROOT/rtl/mlu_tfu_fractal_mac.sv
$ROOT/formal/tfu_pipelined/check.sv
EOF
sby -f "$WORK/tfu_pipelined.sby"
