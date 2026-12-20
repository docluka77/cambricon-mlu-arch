#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="${1:-$ROOT/formal/cdc_async_fifo/work}"
rm -rf "$WORK" && mkdir -p "$WORK"
cat > "$WORK/cdc_async_fifo.sby" <<EOF
[tasks]
bmc
cover

[options]
multiclock on
bmc: mode bmc
bmc: depth 16
cover: mode cover
cover: depth 24

[engines]
smtbmc bitwuzla

[script]
read -formal -sv -I$ROOT/rtl $ROOT/rtl/mlu_cdc_sync.sv $ROOT/rtl/mlu_async_fifo_cdc.sv $ROOT/formal/cdc_async_fifo/check.sv
prep -top cdc_async_fifo_formal
clk2fflogic
opt -full
opt_clean

[files]
$ROOT/rtl/mlu_cdc_sync.sv
$ROOT/rtl/mlu_async_fifo_cdc.sv
$ROOT/formal/cdc_async_fifo/check.sv
EOF
sby -f "$WORK/cdc_async_fifo.sby"
