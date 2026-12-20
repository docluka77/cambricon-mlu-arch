#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="${1:-$ROOT/formal/vfu_deep_pipe/work}"
rm -rf "$WORK" && mkdir -p "$WORK"
cat > "$WORK/vfu_deep_pipe.sby" <<EOF
[tasks]
bmc_linear
bmc_mult
bmc_sfu
cover_linear
cover_sfu

[options]
bmc_linear: mode bmc
bmc_linear: depth 11
bmc_mult: mode bmc
bmc_mult: depth 11
bmc_sfu: mode bmc
bmc_sfu: depth 11
cover_linear: mode cover
cover_linear: depth 11
cover_sfu: mode cover
cover_sfu: depth 11

[engines]
smtbmc bitwuzla

[script]
read -formal -sv -I$ROOT/rtl $ROOT/rtl/mlu_pkg.sv $ROOT/rtl/mlu_vfu_sfu_pipe.sv $ROOT/formal/vfu_deep_pipe/check.sv
bmc_mult: chparam -set OP_GROUP 1 vfu_deep_pipe_formal
bmc_sfu: chparam -set OP_GROUP 2 vfu_deep_pipe_formal
cover_sfu: chparam -set OP_GROUP 2 vfu_deep_pipe_formal
prep -top vfu_deep_pipe_formal
flatten
opt -full
opt_share
opt_clean

[files]
$ROOT/rtl/mlu_pkg.sv
$ROOT/rtl/mlu_vfu_sfu_pipe.sv
$ROOT/formal/vfu_deep_pipe/check.sv
EOF
sby -f "$WORK/vfu_deep_pipe.sby"
