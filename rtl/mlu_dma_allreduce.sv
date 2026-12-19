/* verilator lint_off DECLFILENAME */
// One contribution per rank from two of the eight signed INT8 features.
// A job contains eight examples. The bias is encoded as two signed bytes
// with coefficients 64 and 1, on rank zero only.
module mlu_dma_rank #(parameter int R=0)(
    input logic clk,rst_n,start_i,
    input logic [15:0] weight_i,bias_pair_i,
    input logic [7:0][15:0] x_i,
    output logic [7:0][31:0] partial_o,
    output logic computed_o,
    input logic save_i,finish_i,
    input logic [7:0][33:0] sums_i,
    output logic [7:0][33:0] readback_o,
    output logic saved_o,fault_o
);
    import mlu_pkg::*;
    typedef enum logic [4:0] {IDLE,WEIGHT,WDMA,WEND,FEATURE,XDMA,XEND,
        MAT,MEND,STORE,SEND_WAIT,READ,WAIT_READ,REDUCE,WRITE_RESULT,
        FETCH_RESULT,RESULT_WAIT,DONE} state_t;
    state_t state;
    logic [1:0] bank;
    logic [2:0] lane;
    logic [31:0] prior,retired;
    logic [7:0] inst_tag;
    logic [3:0] ready;
    wire _unused_rank_ready = &{1'b0, ready[3:1]};
    logic grant,rvalid,ded;
    logic [63:0] rd;
    logic [7:0][33:0] saved;
    mlu_inst_t cmd;
    wire issue=state==WDMA || state==XDMA || state==MAT || state==STORE;
    wire wr=state==WEIGHT || state==FEATURE || state==WRITE_RESULT;
    wire access=wr || state==READ || state==FETCH_RESULT;
    wire [10:0] addr=state==WEIGHT ? 11'd8+{9'd0,bank} :
        state==FEATURE ? 11'd20+{9'd0,bank} : state==READ ? 11'd40 : 11'd64+{8'd0,lane};
    wire [63:0] wd=state==WRITE_RESULT ? {30'b0,saved[lane]} :
        bank==0 ? {48'b0,state==WEIGHT ? weight_i : x_i[lane]} :
        (bank==1 && R==0) ? {48'b0,state==WEIGHT ? bias_pair_i : 16'h0140} : '0;
    always_comb begin
        cmd='0;
        cmd.tag_id=inst_tag;
        cmd.opcode=OP_BANG_MEMCPY_1D;
        cmd.engine=ENG_MFU_DMA;
        cmd.prec=PREC_INT8;
        cmd.src_space=MEM_SPACE_SRAM;
        cmd.dst_space=MEM_SPACE_WRAM;
        cmd.src0_addr=32'd64+{27'd0,bank,3'd0};
        cmd.dst_addr={20'd0,bank,10'd0};
        cmd.len_or_dims=1;
        case(state)
            XDMA:begin cmd.dst_space=MEM_SPACE_NRAM;cmd.src0_addr=160;cmd.dst_addr=0;cmd.len_or_dims=4;end
            MAT:begin
                cmd.opcode=OP_BANG_MATMUL;cmd.engine=ENG_TFU_MAT;
                cmd.src_space=MEM_SPACE_NRAM;cmd.dst_space=MEM_SPACE_NRAM;
                cmd.src0_addr=0;cmd.dst_addr=64;
            end
            STORE:begin cmd.src_space=MEM_SPACE_NRAM;cmd.dst_space=MEM_SPACE_SRAM;
                cmd.src0_addr=64;cmd.dst_addr=320;end
            default:;
        endcase
    end
    assign computed_o=state==REDUCE;
    assign saved_o=state==DONE;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=IDLE;bank<=0;lane<=0;prior<=0;fault_o<=0;inst_tag<=0;
            partial_o<='0;readback_o<='0;
        end else begin
            if(ded || (start_i && state!=IDLE) || (save_i && state!=REDUCE)) fault_o<=1;
            if(issue && ready[0]) begin prior<=retired;inst_tag<=inst_tag+1'b1;end
            case(state)
                IDLE:if(start_i)begin state<=WEIGHT;lane<=0;bank<=0;end
                WEIGHT:if(grant)state<=WDMA;
                WDMA:if(ready[0])state<=WEND;
                WEND:if(retired==prior+1'b1)begin
                    bank<=bank+1'b1;state<=bank==3 ? FEATURE : WEIGHT;
                end
                FEATURE:if(grant)begin bank<=bank+1'b1;if(bank==3)state<=XDMA;end
                XDMA:if(ready[0])state<=XEND;
                XEND:if(retired==prior+1'b1)state<=MAT;
                MAT:if(ready[0])state<=MEND;
                MEND:if(retired==prior+1'b1)state<=STORE;
                STORE:if(ready[0])state<=SEND_WAIT;
                SEND_WAIT:if(retired==prior+1'b1)state<=READ;
                READ:if(grant)state<=WAIT_READ;
                WAIT_READ:if(rvalid) begin
                    partial_o[lane]<=rd[31:0];lane<=lane+1'b1;
                    state<=lane==7 ? REDUCE : FEATURE;
                end
                REDUCE:if(save_i)begin saved<=sums_i;state<=WRITE_RESULT;end
                WRITE_RESULT:if(grant)begin lane<=lane+1'b1;if(lane==7)state<=FETCH_RESULT;end
                FETCH_RESULT:if(grant)state<=RESULT_WAIT;
                RESULT_WAIT:if(rvalid) begin
                    readback_o[lane]<=rd[33:0];
                    if(rd!={30'b0,saved[lane]}) fault_o<=1;
                    lane<=lane+1'b1;state<=lane==7 ? DONE : FETCH_RESULT;
                end
                DONE:if(finish_i)state<=IDLE;
                default:fault_o<=1;
            endcase
        end
    end
    // The collective owns this SRAM port for the whole job. No host
    // access is needed between instruction dispatch and result readback.
    /* verilator lint_off PINMISSING */
    mlu_chip_top #(.CHIP_CLUSTER_ID(4'(R))) chip(
        .clk_i(clk),.rst_ni(rst_n),.ipu_inst_valid_i({3'b0,issue}),
        .ipu_inst_i({384'b0,cmd}),.ipu_inst_ready_o(ready),
        .mpu_cmd_valid_i(1'b0),.mpu_cmd_inst_i('0),.union_task_mask_i(4'hf),
        .wram_ping_pong_sel_i(!(state inside {IDLE,WEIGHT,WDMA,WEND})),
        .mfu_idx_offset_i({16'd24,16'd16,16'd8,16'd0}),.mfu_decomp_bitmap_i(8'ha5),
        .vfu_cos_sin_lut_i({4{16'h0080,16'h00df}}),.noc_allreduce_en_i(1'b1),
        .ext_sram_valid_i(access),.ext_sram_we_i(wr),.ext_sram_addr_i(addr),
        .ext_sram_wdata_i(wd),.ext_sram_grant_o(grant),.ext_sram_rvalid_o(rvalid),.ext_sram_rdata_o(rd),
        .gdram_resp_valid_i(1'b0),.gdram_resp_rdata_i('0),
        .c2c_rx_valid_i(1'b0),.c2c_rx_flit_i('0),.c2c_err_inject_crc_i(1'b0),
        .c2c_replay_trigger_i(1'b0),.c2c_replay_seq_i('0),
        .err_inject_bank_i('0),.err_inject_mask_i('0),
        .chip_ded_err_o(ded),.total_retired_insts_o(retired));
    /* verilator lint_on PINMISSING */
endmodule
/* verilator lint_on DECLFILENAME */

// Four unretired commands including the executing entry. Each command
// keeps its complete operands until result retirement. One ordered
// collective executes at a time with two credits per directed edge.
module mlu_dma_allreduce(
    input logic clk,rst_n,valid_i,ready_i,
    output logic ready_o,valid_o,fault_o,
    input logic [31:0] tag_i,
    input logic [7:0][63:0] features_i,
    input logic [63:0] weights_i,
    input logic [15:0] bias_pair_i,
    input logic [3:0] up_i,corrupt_i,drop_ack_i,
    output logic [31:0] tag_o,
    output logic [3:0][7:0][33:0] result_o
);
    typedef enum logic [2:0] {IDLE,COMPUTE,EXCHANGE,SAVE,HOLD} state_t;
    state_t state;
    logic [623:0] fifo[4];
    logic [1:0] head,tail;
    logic [2:0] used;
    wire [7:0][63:0] x;
    wire [63:0] w;
    wire [15:0] bias;
    assign {tag_o,x,w,bias}=fifo[head];
    logic [3:0] done,stored,bad,take,valid,tx,rx,retry,dup,crc;
    wire _unused_ar_mon = &{1'b0, tx, rx, retry, dup, crc};
    logic [31:0] ring_tag;
    logic [3:0][7:0][31:0] partial;
    logic [3:0][7:0][33:0] sums;
    logic available,error,broken;
    assign fault_o=error || broken || |bad;
    assign ready_o=rst_n && used<4 && !fault_o;
    assign valid_o=state==HOLD && !fault_o;
    wire push=valid_i && ready_o;
    wire pop=valid_o && ready_i;
    wire launch=state==IDLE && used!=0;
    wire submit=state==COMPUTE && &done;
    // All four result banks commit at a common barrier.
    assign take={4{state==EXCHANGE && &valid}};
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin state<=IDLE;head<=0;tail<=0;used<=0;error<=0;end
        else begin
            if(push)begin fifo[tail]<={tag_i,features_i,weights_i,bias_pair_i};tail<=tail+1'b1;end
            if(pop)head<=head+1'b1;
            used<=used+3'(push)-3'(pop);
            case(state)
                IDLE:if(launch)state<=COMPUTE;
                COMPUTE:if(submit && available)state<=EXCHANGE;
                EXCHANGE:if(&valid) begin
                    if(ring_tag!=tag_o)error<=1;
                    state<=SAVE;
                end
                SAVE:if(&stored)state<=HOLD;
                HOLD:if(pop)state<=IDLE;
                default:error<=1;
            endcase
        end
    end
    for(genvar r=0;r<4;r++)begin: rank
        wire [7:0][15:0] features;
        for(genvar j=0;j<8;j++) begin : feat
            assign features[j]=x[j][16*r+:16];
        end
        mlu_dma_rank #(.R(r)) unit(.clk(clk),.rst_n(rst_n),.start_i(launch),
            .weight_i(w[16*r+:16]),.bias_pair_i(bias),.x_i(features),
            .partial_o(partial[r]),.computed_o(done[r]),.save_i(take[r]),.finish_i(&stored),.sums_i(sums[r]),
            .readback_o(result_o[r]),.saved_o(stored[r]),.fault_o(bad[r]));
    end
    mlu_pcs_ring #(.WINDOW(1)) ring(.clk(clk),.rst_n(rst_n),.valid_i(submit),.ready_o(available),
        .tag_i(tag_o),.shards_i(partial),.up_i(up_i),.corrupt_i(corrupt_i),
        .drop_ack_i(drop_ack_i),.ready_i(take),.valid_o(valid),.tag_o(ring_tag),
        .result_o(sums),.tx_o(tx),.accept_o(rx),.retry_o(retry),.duplicate_o(dup),
        .crc_o(crc),.fault_o(broken));
endmodule
