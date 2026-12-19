// =============================================================================
// File: rtl/mlu_icg_cell.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Commercial Glitch-Free Integrated Clock Gating (ICG) Cell with
//              DFT Scan-Enable Bypass (`test_en_i`). Maps directly to foundry
//              `sg13g2_lgcp_1` when `USE_SG13_ICG` is defined, or clean
//              negative-level-sensitive latch + AND gate for portable synthesis
//              and simulation (DC, Yosys, Verilator, VCS, Formality).
// =============================================================================
module mlu_icg_cell (
  input  logic clk_i,
  input  logic en_i,
  input  logic test_en_i,   // DFT scan/test bypass forces clock active
  output logic gclk_o
);

`ifdef USE_SG13_ICG
  // IHP SG13G2 foundry integrated clock gating cell
  wire en_or_test = en_i | test_en_i;
  sg13g2_lgcp_1 u_sg13_icg (
    .CLK  (clk_i),
    .GATE (en_or_test),
    .GCLK (gclk_o)
  );
`else
  // Glitch-free latch-based ICG: enable captured while clk_i is LOW
  logic en_latched_q;
  /* verilator lint_off LATCH */
  always_latch begin
    if (!clk_i) begin
      en_latched_q = en_i | test_en_i;
    end
  end
  /* verilator lint_on LATCH */
  assign gclk_o = clk_i & en_latched_q;
`endif

endmodule : mlu_icg_cell
