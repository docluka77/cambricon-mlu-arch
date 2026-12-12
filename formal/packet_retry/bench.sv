// One link, excluding router and PCS. Expose saved data and status at
// the boundary so synthesis retains all payload and recovery state.
module link_slice(
    input logic clk,rst_n,down,locked,blocked,accept,ack,
    input logic [127:0] data,
    output logic [127:0] saved,
    output logic pending,usable,isolated,reset,
    output logic [31:0] recovered
);
    wire hold_down;
`ifdef ORIGINAL
    assign hold_down=0;
    assign pending=0;
    assign saved=0;
`else
    mlu_packet_retry retry(clk,rst_n,down,reset,accept,ack,data,pending,hold_down,saved);
`endif
    mlu_link_guard guard(clk,rst_n,down || hold_down,blocked,locked,usable,isolated,reset,recovered);
endmodule
