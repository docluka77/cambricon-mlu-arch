module link_slice(
    input logic clk,rst_n,down,locked,blocked,accept,good,erase,
    input logic [127:0] data,
    output logic [127:0] saved,
    output logic pending,usable,isolated,reset,deliver,duplicate,ack,
    output logic [31:0] recovered
);
    wire hold_down;
`ifdef ORIGINAL
    assign deliver=good;
    assign duplicate=0;
    assign ack=good;
`else
    mlu_delivery_phase phase(clk,rst_n,good,erase,deliver,duplicate,ack);
`endif
    mlu_packet_retry retry(clk,rst_n,down,reset,accept,ack,data,pending,hold_down,saved);
    mlu_link_guard guard(clk,rst_n,down || hold_down,blocked,locked,usable,isolated,reset,recovered);
endmodule
