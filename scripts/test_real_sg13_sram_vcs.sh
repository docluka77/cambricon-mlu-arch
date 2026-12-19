#!/usr/bin/env bash
# =============================================================================
# File: scripts/test_real_sg13_sram_vcs.sh
# Description: Verify functional parity of mlu_sram_sp_macro with real IHP
#              SG13G2 Hard SRAM Macros (2x RM_IHPSG13_1P_8192x32_c4 +
#              1x RM_IHPSG13_1P_4096x16_c3_bm_bist) in Synopsys VCS.
# =============================================================================
set -euo pipefail

if [ -n "${CAM_ENV_SH:-}" ] && [ -f "$CAM_ENV_SH" ]; then
  # shellcheck disable=SC1090
  source "$CAM_ENV_SH"
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CAM_REPO="${CAM_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
CAM_WORK="${CAM_WORK:-$CAM_REPO/build}"
SG13_VIEWS="${SG13_VIEWS:?Set SG13_VIEWS to IHP SG13G2 views directory}"
OUT="${1:-$CAM_WORK/sram_macro_vcs_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$OUT"

cat > "$OUT/tb_sram_sg13.sv" <<'EOF'
`timescale 1ns/1ps
module tb_sram_sg13;
  bit clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0;
  logic req_en, req_we;
  logic [7:0] req_addr;
  logic [63:0] req_wdata, rdata;
  logic [7:0] req_wmask;
  logic rvalid, sec_err, ded_err;
  logic [7:0] syndrome;
  logic [71:0] err_mask;
  logic bist_en, bist_done, bist_fail;
  logic [7:0] bist_fail_addr;
  logic repair_en;
  logic [7:0] repair_bad_addr;
  logic [63:0] repair_spare_data;
  logic scrub_en;
  logic [7:0] scrub_addr;
  logic pwr_ready;

  mlu_sram_sp_macro #(.DEPTH(256), .DATA_W(64), .ECC_W(72), .BIST_DEPTH(16), .FULL_WORD_WRITE_ONLY(1'b1)) dut (
    .clk(clk), .rst_n(rst_n),
    .req_en_i(req_en), .req_we_i(req_we), .req_addr_i(req_addr),
    .req_wdata_i(req_wdata), .req_wmask_i(req_wmask),
    .rdata_o(rdata), .rvalid_o(rvalid),
    .err_inject_mask_i(err_mask), .sec_err_o(sec_err), .ded_err_o(ded_err), .syndrome_o(syndrome),
    .bist_en_i(bist_en), .bist_done_o(bist_done), .bist_fail_o(bist_fail), .bist_fail_addr_o(bist_fail_addr),
    .repair_en_i(repair_en), .repair_bad_addr_i(repair_bad_addr), .repair_spare_data_q(repair_spare_data),
    .scrub_en_i(scrub_en), .scrub_addr_o(scrub_addr),
    .slp_i(1'b0), .dslp_i(1'b0), .sd_i(1'b0), .pwr_ready_o(pwr_ready)
  );

  logic [63:0] model[256];
  initial begin
    req_en = 0; req_we = 0; req_addr = 0; req_wdata = 0; req_wmask = 8'hFF;
    err_mask = 0; bist_en = 0; repair_en = 0; repair_bad_addr = 0; scrub_en = 0;
    repeat (4) @(negedge clk);
    rst_n = 1;
    for (int i = 0; i < 64; i++) begin
      model[i] = {$urandom(100 + i), $urandom(200 + i)};
      @(negedge clk); req_en = 1; req_we = 1; req_addr = i[7:0]; req_wdata = model[i];
    end
    @(negedge clk); req_en = 0; req_we = 0;
    for (int i = 0; i < 64; i++) begin
      @(negedge clk); req_en = 1; req_we = 0; req_addr = i[7:0];
      @(posedge clk); #1;
      if (rdata !== model[i] || sec_err || ded_err)
        $fatal(1, "RD mismatch addr=%0d got=%h exp=%h sec=%b ded=%b", i, rdata, model[i], sec_err, ded_err);
    end
    @(negedge clk); req_en = 1; req_we = 0; req_addr = 8'd7; err_mask = 72'h0000_0000_0000_0000_10;
    @(posedge clk); #1;
    if (rdata !== model[7] || !sec_err || ded_err)
      $fatal(1, "SEC failed got=%h exp=%h sec=%b ded=%b", rdata, model[7], sec_err, ded_err);
    @(negedge clk); req_en = 1; req_we = 0; req_addr = 8'd7; err_mask = 72'h0000_0000_0000_0000_11;
    @(posedge clk); #1;
    if (!ded_err) $fatal(1, "DED failed");
    @(negedge clk); req_en = 0; err_mask = 0;
    bist_en = 1;
    repeat (400) @(negedge clk);
    if (!bist_done || bist_fail)
      $fatal(1, "BIST failed done=%b fail=%b addr=%0d", bist_done, bist_fail, bist_fail_addr);
    $display("REAL_SG13_SRAM_MACRO_VCS_PASS: 64x64b RW + Hsiao SECDED SEC/DED + March-C- BIST ALL PASSED!");
    $finish;
  end
endmodule
EOF

vcs -full64 -sverilog -timescale=1ns/1ps -j1 +define+FUNCTIONAL +define+USE_REAL_SG13_SRAM_3CORNER \
  +incdir+"$CAM_REPO/rtl" +incdir+"$CAM_REPO/sram_ip" \
  "$SG13_VIEWS/RM_IHPSG13_1P_core_behavioral.v" \
  "$SG13_VIEWS/RM_IHPSG13_1P_core_behavioral_bm_bist.v" \
  "$SG13_VIEWS/RM_IHPSG13_1P_8192x32_c4.v" \
  "$SG13_VIEWS/RM_IHPSG13_1P_4096x16_c3_bm_bist.v" \
  "$CAM_REPO/rtl/mlu_pkg.sv" \
  "$CAM_REPO/sram_ip/mlu_sram_secded_ecc.sv" \
  "$CAM_REPO/sram_ip/mlu_sram_sp_macro.sv" \
  "$OUT/tb_sram_sg13.sv" \
  -top tb_sram_sg13 -o "$OUT/simv" -l "$OUT/compile.log"
"$OUT/simv" | tee "$OUT/sim.log"
grep -q "REAL_SG13_SRAM_MACRO_VCS_PASS" "$OUT/sim.log"
