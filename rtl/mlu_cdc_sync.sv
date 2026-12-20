// =============================================================================
// File: rtl/mlu_cdc_sync.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Commercial-Grade Multi-Stage MTBF Clock-Domain Crossing (CDC)
//              Bit/Vector Synchronizer with ASYNC_REG attributes for
//              Synopsys DC / SpyGlass / OpenROAD placement proximity.
// =============================================================================
module mlu_cdc_sync #(
  parameter int unsigned WIDTH     = 1,
  parameter int unsigned STAGES    = 2,
  parameter logic [WIDTH-1:0] RST_VAL = '0
) (
  input  logic             dst_clk_i,
  input  logic             dst_rst_ni,
  input  logic [WIDTH-1:0] src_data_i,
  output logic [WIDTH-1:0] dst_data_o
);

  localparam int unsigned EFF_STAGES = (STAGES < 2) ? 2 : STAGES;

  (* ASYNC_REG = "TRUE" *) logic [WIDTH-1:0] sync_pipe_q [0:EFF_STAGES-1];

  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      for (int s = 0; s < EFF_STAGES; s++) begin
        sync_pipe_q[s] <= RST_VAL;
      end
    end else begin
      sync_pipe_q[0] <= src_data_i;
      for (int s = 1; s < EFF_STAGES; s++) begin
        sync_pipe_q[s] <= sync_pipe_q[s - 1];
      end
    end
  end

  assign dst_data_o = sync_pipe_q[EFF_STAGES - 1];

endmodule : mlu_cdc_sync
