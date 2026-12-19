// Local replay bridge for a four-port OAM node feeding mlu_oam_score_join.
// Mirror accepted reservations and pops, never infer them from data.
// Tags include a generation and must not be reused while old packets can
// exist. Retry traffic shares the original OAM injection ports.
module mlu_oam_recovery #(
    parameter int RETRY=80, LIMIT=2, DEADLINE=1200,
    parameter bit ACK_ERASURE=0
)(
    input logic clk,rst_n,reserve_i,pop_i,
    input logic [31:0] tag_i,
    input logic [3:0] tx_valid_i,
    output logic [3:0] tx_ready_o,
    input logic [3:0][127:0] tx_data_i,
    output logic [3:0] link_valid_o,
    input logic [3:0] link_ready_i,
    output logic [3:0][127:0] link_data_o,
    input logic rx_valid_i,
    output logic rx_ready_o,
    input logic [127:0] rx_data_i,
    output logic out_valid_o,
    input logic out_ready_i,
    output logic [127:0] out_data_o,
    output logic [31:0] replay_o,timeout_o,stale_o,
    output logic fault_o,
    // Fault on the score receipt return channel, after consumer accept.
    input logic drop_receipt_i
);
    localparam int TW=$clog2(DEADLINE+1), RW=$clog2(RETRY+1), NW=$clog2(LIMIT+2);
    logic [2:0] rd,wr;
    logic [7:0] active;
    logic [31:0] tags[8];
    logic [3:0] done[8],sent[8],confirmed[8];
    logic [TW-1:0] age[8];
    logic [RW-1:0] wait_count[8][4];
    logic [NW-1:0] tries[8][4];
    logic [127:0] cache[8][4];
    logic [3:0] found,retry_select;
    logic [2:0] original[4],retry_slot[4],target;
    logic [1:0] source;
    logic expire,matched;
    wire [3:0] origin=rx_data_i[124:121];
    wire [31:0] kind=rx_data_i[63:32];
    wire malformed=origin>3 || rx_data_i[127:125]!=0 || rx_data_i[120:117]!=3 ||
        !(kind==32'h53434f52 || ((kind==32'h4d495353 || kind==32'h43414e43) && rx_data_i[31:0]==0));
    // A registered output can wait for the link. Never replace an
    // outstanding word, even after the corresponding deadline expires.
    always_comb begin
        for(int s=0;s<4;s++) begin
            original[s]=0;retry_slot[s]=0;found[s]=0;retry_select[s]=0;
            for(int i=0;i<8;i++) if(active[i]) begin
                if(tags[i]==tx_data_i[s][95:64]) begin found[s]=1;original[s]=3'(i);end
                if(sent[i][s] && !confirmed[i][s] && age[i]<TW'(DEADLINE) &&
                   wait_count[i][s]==RW'(RETRY) && tries[i][s]<NW'(LIMIT)) begin
                    retry_select[s]=1;retry_slot[s]=3'(i);
                end
            end
            tx_ready_o[s]=rst_n && !link_valid_o[s] && !retry_select[s];
        end
    end
    // An expired slot synthesizes one explicit MISS per outstanding
    // shard. This takes precedence over an arrival at the deadline.
    always_comb begin
        target=0;source=origin[1:0];matched=0;expire=0;
        for(int i=0;i<8;i++) if(active[i] && tags[i]==rx_data_i[95:64]) begin
            target=3'(i);matched=1;
        end
        for(int i=0;i<8;i++) if(active[i] && age[i]==TW'(DEADLINE)) begin
            for(int s=0;s<4;s++) if(!done[i][s]) begin
                expire=1;target=3'(i);source=2'(s);
            end
        end
        rx_ready_o=rst_n && out_ready_i && !expire;
        out_valid_o=rst_n && (expire || (rx_valid_i && matched && !malformed && !done[target][source]));
        out_data_o=expire ? {5'd0,source,4'd3,21'd0,tags[target],32'h4d495353,32'd0} : rx_data_i;
    end
    logic [3:0] retry_pending;
    wire [3:0] replay_fire=retry_pending & link_valid_o & link_ready_i;
    wire [2:0] replay_count={2'b0,replay_fire[0]}+{2'b0,replay_fire[1]}+
                            {2'b0,replay_fire[2]}+{2'b0,replay_fire[3]};
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            active<=0;rd<=0;wr<=0;fault_o<=0;link_valid_o<=0;
            replay_o<=0;timeout_o<=0;stale_o<=0;retry_pending<=0;
        end else begin
            replay_o<=replay_o+{29'd0,replay_count};
            for(int i=0;i<8;i++) if(active[i]) begin
                if(age[i]<TW'(DEADLINE)) age[i]<=age[i]+1'b1;
                for(int s=0;s<4;s++) if(sent[i][s] && !confirmed[i][s] && wait_count[i][s]<RW'(RETRY))
                    wait_count[i][s]<=wait_count[i][s]+1'b1;
            end
            if(pop_i) begin
                if(!active[rd] || done[rd]!=15) fault_o<=1;
                active[rd]<=0;rd<=rd+1'b1;
            end
            if(reserve_i) begin
                if(active[wr] && !pop_i) fault_o<=1;
                active[wr]<=1;tags[wr]<=tag_i;age[wr]<=0;
                sent[wr]<=0;done[wr]<=0;confirmed[wr]<=0;wr<=wr+1'b1;
            end
            for(int s=0;s<4;s++) begin
                if(link_valid_o[s]) begin
                    if(link_ready_i[s]) link_valid_o[s]<=0;
                end else if(retry_select[s]) begin
                    link_data_o[s]<=cache[retry_slot[s]][s];
                    link_valid_o[s]<=1;retry_pending[s]<=1;
                    wait_count[retry_slot[s]][s]<=0;
                    tries[retry_slot[s]][s]<=tries[retry_slot[s]][s]+1'b1;
                end else if(tx_valid_i[s] && tx_ready_o[s]) begin
                    if(found[s] && !done[original[s]][s] && !sent[original[s]][s]) begin
                        link_data_o[s]<=tx_data_i[s];link_valid_o[s]<=1;retry_pending[s]<=0;
                        cache[original[s]][s]<=tx_data_i[s];sent[original[s]][s]<=1;
                        wait_count[original[s]][s]<=0;tries[original[s]][s]<=0;
                    end
                end
            end
            if(out_valid_o && out_ready_i) begin
                done[target][source]<=1;
                if(expire) begin
                    confirmed[target][source]<=1;
                    timeout_o<=timeout_o+1;
                end
            end
            if(rx_valid_i && rx_ready_o) begin
                if(malformed) fault_o<=1;
                else begin
                    // Host pop releases the entire old generation. Never
                    // write back its ACK during simultaneous slot reuse.
                    if(matched && !(pop_i && target==rd) &&
                       (!ACK_ERASURE || !drop_receipt_i))
                        confirmed[target][source]<=1;
                    // Receiver commit is irreversible. An identical retry
                    // regenerates the receipt without a second join.
                    if(!out_valid_o) stale_o<=stale_o+1;
                end
            end
        end
    end
endmodule
