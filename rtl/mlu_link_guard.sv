// Local PCS recovery for independently replayable single-flit traffic.
// During quarantine only explicit score packets can be drained. Other
// traffic remains backpressured and requires a higher-level recovery.
module mlu_link_guard #(
    parameter int STALL_LIMIT=16, LOCK_CYCLES=8
)(
    input logic clk,rst_n,down_i,blocked_i,locked_i,
    output logic usable_o,isolated_o,reset_o,
    output logic [31:0] recoveries_o
);
    typedef enum logic [1:0] {UP,RESET,TRAIN} mode_t;
    mode_t mode;
    logic [15:0] age;
    assign isolated_o=mode!=UP;
    assign reset_o=mode==RESET;
    assign usable_o=rst_n && mode==UP && !down_i;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin mode<=UP;age<=0;recoveries_o<=0;end
        else case(mode)
            UP:if(down_i || blocked_i) begin
                if(age==STALL_LIMIT-1) begin mode<=RESET;age<=0;end
                else age<=age+1'b1;
            end else age<=0;
            RESET:if(!down_i) begin mode<=TRAIN;age<=0;end
            TRAIN:if(down_i) begin mode<=RESET;age<=0;end
                  else if(!locked_i) age<=0;
                  else if(age==LOCK_CYCLES-1) begin
                      mode<=UP;age<=0;recoveries_o<=recoveries_o+1;
                  end else age<=age+1'b1;
            default:begin mode<=RESET;age<=0;end
        endcase
    end
endmodule
