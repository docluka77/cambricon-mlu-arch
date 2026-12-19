// =============================================================================
// File: rtl/mlu_reset_sync.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Commercial tape-out-grade Async-Assert, Sync-Deassert Reset
//              Synchronizer with configurable synchronizer stages and DFT
//              scan-mode bypass (`scan_mode_i`).
// =============================================================================
module mlu_reset_sync #(
  parameter int unsigned STAGES = 2
) (
  input  logic clk_i,
  input  logic arst_ni,      // Asynchronous active-low raw reset
  input  logic scan_mode_i,  // DFT scan bypass (1 = pass arst_ni directly)
  output logic rst_no        // Synchronized active-low reset
);

  logic [STAGES-1:0] sync_q;

  always_ff @(posedge clk_i or negedge arst_ni) begin
    if (!arst_ni) begin
      sync_q <= '0;
    end else begin
      sync_q <= {sync_q[STAGES-2:0], 1'b1};
    end
  end

  assign rst_no = scan_mode_i ? arst_ni : sync_q[STAGES-1];

endmodule : mlu_reset_sync
