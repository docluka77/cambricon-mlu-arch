#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-${REPO_ROOT}/build/asap7_fakeram_vcs}"
ASAP7_PDK_DIR="${ASAP7_PDK_DIR:-${REPO_ROOT}/../runs/cambricon_v2/asap7_pdk}"
FAKERAM_V="${ASAP7_PDK_DIR}/verilog/fakeram7_2048x39.v"

if [ ! -f "${FAKERAM_V}" ]; then
  echo "ERROR: Missing ${FAKERAM_V}. Set ASAP7_PDK_DIR to your ASAP7 platform directory." >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"
cd "${OUT_DIR}"

cat > tb_asap7_fakeram.sv <<'SV'
`timescale 1ns/1ps
module tb_asap7_fakeram;
  logic clk = 0, rst_n = 0;
  always #1 clk = ~clk;

  logic        req_en = 0, req_we = 0;
  logic [7:0]  req_addr = '0;
  logic [63:0] req_wdata = '0;
  logic [7:0]  req_wmask = 8'hFF;
  logic [63:0] rdata;
  logic        rvalid;
  logic [71:0] err_inj = '0;
  logic        sec_err, ded_err;
  logic [7:0]  syndrome;
  logic        bist_en = 0, bist_done, bist_fail;
  logic [7:0]  bist_fail_addr;
  logic        repair_en = 0;
  logic [7:0]  repair_bad_addr = '0;
  logic [63:0] repair_spare_data;
  logic        scrub_en = 0;
  logic [7:0]  scrub_addr;
  logic        pwr_ready;

  mlu_sram_sp_macro #(
    .DEPTH                (256),
    .DATA_W               (64),
    .ECC_W                (72),
    .BIST_DEPTH           (16),
    .FULL_WORD_WRITE_ONLY (1'b1)
  ) dut (
    .clk                 (clk),
    .rst_n               (rst_n),
    .req_en_i            (req_en),
    .req_we_i            (req_we),
    .req_addr_i          (req_addr),
    .req_wdata_i         (req_wdata),
    .req_wmask_i         (req_wmask),
    .rdata_o             (rdata),
    .rvalid_o            (rvalid),
    .err_inject_mask_i   (err_inj),
    .sec_err_o           (sec_err),
    .ded_err_o           (ded_err),
    .syndrome_o          (syndrome),
    .bist_en_i           (bist_en),
    .bist_done_o         (bist_done),
    .bist_fail_o         (bist_fail),
    .bist_fail_addr_o    (bist_fail_addr),
    .repair_en_i         (repair_en),
    .repair_bad_addr_i   (repair_bad_addr),
    .repair_spare_data_q (repair_spare_data),
    .scrub_en_i          (scrub_en),
    .scrub_addr_o        (scrub_addr),
    .slp_i               (1'b0),
    .dslp_i              (1'b0),
    .sd_i                (1'b0),
    .pwr_ready_o         (pwr_ready)
  );

  int errs = 0;
  logic [63:0] exp_mem [0:63];

  initial begin
    repeat (4) @(posedge clk);
    rst_n = 1;
    @(posedge clk);

    // 1. Write 64 full 64-bit words across 2x fakeram7_2048x39 with SECDED ECC
    for (int i = 0; i < 64; i++) begin
      exp_mem[i] = 64'hA55A_0000_0000_0000 ^ (64'(i) * 64'h0101_0001_0003_0007);
      @(negedge clk);
      req_en    = 1;
      req_we    = 1;
      req_addr  = i[7:0];
      req_wdata = exp_mem[i];
    end
    @(negedge clk);
    req_en = 0; req_we = 0;

    // 2. Read back and verify 0 errors
    for (int i = 0; i < 64; i++) begin
      @(negedge clk);
      req_en   = 1;
      req_we   = 0;
      req_addr = i[7:0];
      @(posedge clk); #0.1;
      if (!rvalid || rdata !== exp_mem[i] || sec_err || ded_err) begin
        $display("FAIL clean read addr=%0d got=%h exp=%h sec=%b ded=%b rv=%b",
                 i, rdata, exp_mem[i], sec_err, ded_err, rvalid);
        errs++;
      end
    end

    // 3. Single-bit error correction (SEC) test
    @(negedge clk);
    req_en   = 1; req_we = 0; req_addr = 8'd17;
    err_inj  = 72'd1 << 23;
    @(posedge clk); #0.1;
    if (!sec_err || ded_err || rdata !== exp_mem[17]) begin
      $display("FAIL SEC test got=%h exp=%h sec=%b ded=%b", rdata, exp_mem[17], sec_err, ded_err);
      errs++;
    end

    // 4. Double-bit error detection (DED) test
    @(negedge clk);
    err_inj  = (72'd1 << 5) | (72'd1 << 41);
    @(posedge clk); #0.1;
    if (!ded_err || sec_err) begin
      $display("FAIL DED test sec=%b ded=%b", sec_err, ded_err);
      errs++;
    end
    @(negedge clk);
    req_en = 0; err_inj = '0;

    // 5. Hardware 6-phase March-C- BIST over real FakeRAM7 macros
    @(negedge clk);
    bist_en = 1;
    for (int cyc = 0; cyc < 500 && !bist_done; cyc++) @(posedge clk);
    #0.1;
    if (!bist_done || bist_fail) begin
      $display("FAIL BIST done=%b fail=%b addr=%0d", bist_done, bist_fail, bist_fail_addr);
      errs++;
    end

    if (errs == 0) begin
      $display("ASAP7_FAKERAM7_SRAM_MACRO_VCS_PASS (2x fakeram7_2048x39, 64w RW + SEC + DED + March-C- BIST)");
      $finish;
    end else begin
      $display("ASAP7_FAKERAM7_SRAM_MACRO_VCS_FAIL errs=%0d", errs);
      $fatal(1);
    end
  end
endmodule
SV

vcs -full64 -sverilog -timescale=1ns/1ps +notimingchecks -j2 \
  +define+USE_ASAP7_FAKERAM \
  +incdir+"${REPO_ROOT}/rtl" +incdir+"${REPO_ROOT}/sram_ip" \
  "${FAKERAM_V}" \
  "${REPO_ROOT}/rtl/mlu_pkg.sv" \
  "${REPO_ROOT}/sram_ip/mlu_sram_secded_ecc.sv" \
  "${REPO_ROOT}/sram_ip/mlu_sram_sp_macro.sv" \
  tb_asap7_fakeram.sv \
  -o simv_asap7_sram > vcs_compile.log 2>&1

./simv_asap7_sram | tee vcs_sim.log
grep -q "ASAP7_FAKERAM7_SRAM_MACRO_VCS_PASS" vcs_sim.log
