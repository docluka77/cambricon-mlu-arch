// A one-entry end-to-end ghost queue. Host reads obey reservation,
// while consumer readiness, valid, cancel, payload and IDs are free.
module check(input logic clk,rst_n,offer,take,resp,cancel,
             input logic [31:0] stamp, input logic [1:0] dest,
             input logic [63:0] raw, output logic bad,hit);
    logic ready,valid,fault;
    logic [127:0] flit;
    wire grant=offer && ready;
    mlu_sram_score_tx dut(.clk(clk),.rst_n(rst_n),.reserve_ready_o(ready),
        .read_grant_i(grant),.sample_i(stamp),.dst_i(dest),.rvalid_i(resp),.cancel_i(cancel),
        .rdata_i(raw),.tx_valid_o(valid),.tx_ready_i(take),.tx_flit_o(flit),.fault_o(fault));
    logic pending,issued;
    logic [31:0] id;
    logic [1:0] dst;
    logic [63:0] expected;
    logic saw_miss,saw_cancel,saw_stall,saw_reuse;
    always_ff @(posedge clk) begin
        if(!rst_n) begin
            pending<=0;issued<=0;saw_miss<=0;saw_cancel<=0;saw_stall<=0;saw_reuse<=0;
        end else begin
            issued<=grant;
            if(grant) begin
                pending<=1;id<=stamp;dst<=dest;
                if(valid && take) saw_reuse<=1;
            end else if(valid && take) pending<=0;
            if(issued) begin
                if(cancel) begin expected<=64'h43414e43_00000000;saw_cancel<=1;end
                else if(!resp) begin expected<=64'h4d495353_00000000;saw_miss<=1;end
                else expected<={32'h53434f52,raw[31:0]};
            end
            if(valid && !take) saw_stall<=1;
        end
    end
    assign bad=rst_n && (fault || ready!=(!pending || (valid && take)) ||
        valid!=(pending && !issued) || (valid && flit!={9'd0,dst,21'd0,id,expected}));
    assign hit=rst_n && saw_miss && saw_cancel && saw_stall && saw_reuse &&
               valid && take && flit[63:32]==32'h53434f52;
endmodule
