// Rooted reduction return path. The window and receiver delivery bits
// share a reset domain. Tags must include a generation that cannot be
// reused during the maximum lifetime of a receipt. One round-robin
// slot per clock, with independent congestion at each destination.
module mlu_collective_window #(
    parameter int W=3, D=4, localparam int N=1<<W
)(
    input logic clk,rst_n,
    input logic valid_i,output logic ready_o,
    input logic [73:0] result_i,  // tag, signed sum, miss and cancel masks
    input logic [D-1:0] transport_ready_i,erase_i,ready_i,
    output logic [D-1:0] valid_o,
    output logic [D-1:0][73:0] result_o,
    output logic [D-1:0] sent_o,duplicate_o,receipt_o,
    output logic [31:0] receipt_tag_o,
    input logic [D-1:0] ack_i,input logic [D-1:0][31:0] ack_tag_i,
    output logic [D-1:0] stale_o,output logic [N-1:0] active_o
);
    logic [73:0] entries[N];
    logic [D-1:0] confirmed[N],delivered[N],match[N];
    logic [W-1:0] tail,turn;
    logic collision;
    wire [D-1:0] consume=valid_o & ready_i;
    wire [D-1:0] arrived=sent_o & ~erase_i;
    wire [D-1:0] issue=arrived & ~delivered[turn];
    assign receipt_tag_o=entries[turn][73:42];
    // A new receipt is issued when the destination accepts into its
    // dedicated output register. Backpressure keeps that register intact.
    assign sent_o={D{rst_n && active_o[turn]}} & ~confirmed[turn] &
                  transport_ready_i & (delivered[turn] | ~valid_o | ready_i);
    assign receipt_o=arrived;
    assign duplicate_o=arrived & delivered[turn];
    always_comb begin
        collision=0;
        stale_o=ack_i;
        for(int i=0;i<N;i++) begin
            if(active_o[i] && result_i[73:42]==entries[i][73:42]) collision=1;
            for(int d=0;d<D;d++) begin
                match[i][d]=ack_i[d] && active_o[i] && delivered[i][d] &&
                    !confirmed[i][d] && ack_tag_i[d]==entries[i][73:42];
                if(match[i][d]) stale_o[d]=0;
            end
        end
        ready_o=rst_n && !active_o[tail] && !collision;
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            turn<=0;tail<=0;active_o<=0;valid_o<=0;
            for(int i=0;i<N;i++) begin
                confirmed[i]<=0;delivered[i]<=0;
            end
        end else begin
            turn<=turn+1'b1;
            for(int d=0;d<D;d++) begin
                if(consume[d]) valid_o[d]<=0;
                if(issue[d]) begin
                    valid_o[d]<=1;result_o[d]<=entries[turn];
                    delivered[turn][d]<=1;
                end
            end
            for(int i=0;i<N;i++) if(active_o[i]) begin
                confirmed[i]<=confirmed[i] | match[i];
                if(&(confirmed[i] | match[i])) active_o[i]<=0;
            end
            if(valid_i && ready_o) begin
                active_o[tail]<=1;entries[tail]<=result_i;tail<=tail+1'b1;
                delivered[tail]<=0;confirmed[tail]<=0;
            end
        end
    end
endmodule
