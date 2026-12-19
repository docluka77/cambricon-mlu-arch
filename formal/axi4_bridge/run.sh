#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="${1:-$ROOT/formal/axi4_bridge/work}"
rm -rf "$WORK" && mkdir -p "$WORK"
cat > "$WORK/axi4_bridge.sby" <<EOF
[tasks]
bmc
cover

[options]
bmc: mode bmc
bmc: depth 16
cover: mode cover
cover: depth 16

[engines]
smtbmc bitwuzla

[script]
read -formal -sv -I$ROOT/rtl $ROOT/rtl/mlu_reset_sync.sv $ROOT/formal/axi4_bridge/check.sv
prep -top axi4_bridge_formal

[files]
$ROOT/rtl/mlu_reset_sync.sv
$ROOT/formal/axi4_bridge/check.sv
EOF
sby -f "$WORK/axi4_bridge.sby"
