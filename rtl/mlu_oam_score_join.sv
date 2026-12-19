// Reserve a tag before starting four shards. Each active tag has a
// private source mask. Packets may arrive out of order, including
// from a later sample. Retire in host reservation order.
module mlu_oam_score_join #(
    parameter logic [3:0] DEST=4'd3
) (
    input logic clk, rst_n,
    input logic reserve_i,
    input logic [31:0] tag_i,
    output logic space_o,
    input logic rx_valid_i,
    output logic rx_ready_o,
    input logic [127:0] rx_i,
    output logic valid_o,
    input logic ready_i,
    output logic [31:0] tag_o,
    output logic signed [33:0] score_o,
    output logic [3:0] missing_o, canceled_o,
    output logic fault_o
);
    logic [7:0] active, match;
    logic [31:0] tags[8];
    logic [3:0] seen[8],miss[8],cancel[8];
    logic signed [33:0] sum[8];
    logic [2:0] rd, wr, slot;
    logic duplicate_tag;
    wire [3:0] src=rx_i[124:121];
    wire [3:0] mask=4'b1<<src[1:0];
    wire [31:0] kind=rx_i[63:32];
    wire normal=kind==32'h53434f52;
    wire missing=kind==32'h4d495353;
    wire canceled=kind==32'h43414e43;
    wire pop=valid_o && ready_i;
    always_comb begin
        duplicate_tag=0;
        match='0;slot=0;
        for(int i=0;i<8;i++) begin
            if(active[i] && tags[i]==tag_i) duplicate_tag=1;
            if(active[i] && tags[i]==rx_i[95:64]) begin
                match[i]=1;slot=3'(i);
            end
        end
    end
    assign valid_o=rst_n && active[rd] && (&seen[rd]);
    assign space_o=rst_n && !fault_o && (!active[wr] || pop) && !duplicate_tag;
    assign rx_ready_o=rst_n && !fault_o;
    assign tag_o=tags[rd];
    assign missing_o=miss[rd];
    assign canceled_o=cancel[rd];
    assign score_o=(|miss[rd] || |cancel[rd]) ? 34'sd0 : sum[rd];
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin active<=0;wr<=0;rd<=0;fault_o<=0;end
        else begin
            if(pop) begin active[rd]<=0;rd<=rd+1'b1;end
            if(reserve_i && space_o) begin
                active[wr]<=1;tags[wr]<=tag_i;seen[wr]<=0;sum[wr]<=0;
                miss[wr]<=0;cancel[wr]<=0;wr<=wr+1'b1;
            end
            if(rx_valid_i && rx_ready_o) begin
                if(!(|match) || src>3 || rx_i[127:125]!=0 || rx_i[120:117]!=DEST ||
                   |(seen[slot]&mask) || !(normal || missing || canceled) || (!normal && |rx_i[31:0]))
                    fault_o<=1;
                else begin
                    seen[slot]<=seen[slot]|mask;
                    if(normal) sum[slot]<=sum[slot]+$signed({{2{rx_i[31]}},rx_i[31:0]});
                    if(missing) miss[slot]<=miss[slot]|mask;
                    if(canceled) cancel[slot]<=cancel[slot]|mask;
                end
            end
        end
    end
    wire _unused_ok = &{1'b0, rx_i[116:96]};
endmodule
