`timescale 1ns/1ps
`include "uvm_macros.svh"
interface four_if(input logic clk);
    logic rst_n,offer,space,take,valid,fault;
    logic [31:0] tag,ret;
    logic signed [33:0] score;
    logic [3:0] miss,canceled,drop_resp,cancel,avail,bridge_err,tx,txr,rx,rxr,inject;
    logic [3:0][31:0] stamp;
    logic [3:0][127:0] pkt,got;
    logic [31:0] crc,replays,retry_count,timeouts,stale;
    logic [3:0] wire_v,wire_r;
    logic [3:0][127:0] wire_data;
    logic recovery_fault,late_sent;
    logic [31:0] lost_receipts;
    logic [3:0] ack_drop,duplicates;
    int lost_link,filtered;
    logic room;
    logic [7:0] occupied;
    logic [3:0] deliver,accept,sent,erased,repeat_word,stale_ack;
    logic [3:0][73:0] returned;
    int erased_ack,returned_late;
    logic [3:0] down,locked,isolated,reset_pcs;
    logic [3:0][31:0] retrain,discards;
endinterface
package four_pkg;
    import uvm_pkg::*;
    import mlu_pkg::*;
    import cam_model_pkg::*;
    class shard_driver extends digits_test;
        function new(string name,uvm_component parent);super.new(name,parent);endfunction
        task run_phase(uvm_phase phase);endtask
    endclass
    class four_test extends uvm_test;
        `uvm_component_utils(four_test)
        virtual four_if f;
        shard_driver agent[4];
        int cycle,issued,retired,sent[4],nrecv[4],rtime[90],born[90],start[4],total,stalls,peak,skew,age,errors;
        int partial[90][4],gold[90],label[90],bias;
        bit [3:0] seen[90],miss[90],cancel[90];
        logic [31:0] stamp[90];
        logic [63:0] w,x[90];
        bit faults,loss,outage,link_fail;
        int peer_progress,reset_time,stall_time;
        bit [3:0] expired[90];
        int attempts[90][4];
        function new(string name,uvm_component parent);super.new(name,parent);endfunction
        function void build_phase(uvm_phase phase);
            super.build_phase(phase);
            for(int s=0;s<4;s++) begin
                agent[s]=new($sformatf("chip%0d",s),this);
                if(!uvm_config_db#(virtual mlu_chip_top_if)::get(this,"",$sformatf("chip%0d",s),agent[s].v))
                    `uvm_fatal("FOUR_CONFIG","chip bus")
            end
            if(!uvm_config_db#(virtual four_if)::get(this,"","link",f)) `uvm_fatal("FOUR_CONFIG","link")
        endfunction
        task run_chip(int s);
            logic [63:0] unused,wb,weights,features;
            shard_driver a;
            a=agent[s];
            wb=0;wb[7:0]=bias/64;wb[15:8]=bias%64;
            weights=0;weights[15:0]=w[16*s+:16];
            for(int bank=0;bank<4;bank++) begin
                a.host(1,8+bank,bank==0?weights:(bank==1 && s==0)?wb:64'd0,unused);
                a.dma(MEM_SPACE_SRAM,MEM_SPACE_WRAM,(8+bank)*8,bank*1024,1);
            end
            a.v.wram_ping_pong_sel=1;
            for(int n=0;n<90;n++) begin
                while(issued<=n) @(negedge f.clk);
                repeat((s*3+n*7)%5) @(negedge f.clk);
                if((s+n)%19==3) repeat(48) @(negedge f.clk);
                features=0;features[15:0]=x[n][16*s+:16];
                for(int bank=0;bank<4;bank++)
                    a.host(1,20+bank,bank==0?features:(bank==1 && s==0)?64'h0140:64'd0,unused);
                a.dma(MEM_SPACE_SRAM,MEM_SPACE_NRAM,160,0,4);
                a.host(1,40,64'hbadbadbadbadbadb,unused);
                a.matmul();
                a.dma(MEM_SPACE_NRAM,MEM_SPACE_SRAM,64,320,1);
                while(!f.avail[s]) @(negedge f.clk);
                f.stamp[s]=stamp[n];
                a.host(0,40,0,unused);
                f.drop_resp[s]=miss[n][s];f.cancel[s]=cancel[n][s];
                @(negedge f.clk);
                f.drop_resp[s]=0;f.cancel[s]=0;
            end
        endtask
        function logic [63:0] body(int n,int s);
            if(cancel[n][s]) return 64'h43414e43_00000000;
            if(miss[n][s]) return 64'h4d495353_00000000;
            return {32'h53434f52,partial[n][s]};
        endfunction
        task check_bus();
            logic [73:0] saved;
            bit held;
            forever begin
                @(posedge f.clk);
                cycle++;
                if(cycle>35000 || f.fault!==0 || f.recovery_fault!==0 || f.bridge_err!==0 ||
                  $isunknown({f.tx,f.txr,f.rx,f.rxr,f.valid,f.space}) || |f.rx[2:0])
                    `uvm_fatal("FOUR_STATUS",$sformatf("cycle=%0d fault=%b tx=%h rx=%h issued=%0d retired=%0d",cycle,f.fault,f.tx,f.rx,issued,retired))
                if(link_fail) begin
                    if(|f.reset_pcs[3:1] || |f.isolated[3:1] || |f.retrain[3:1])
                        `uvm_fatal("LINK_SPREAD","healthy link disturbed")
                    if(f.reset_pcs[0]) reset_time++;
                    if(f.down[0] && !f.isolated[0]) stall_time++;
                end
                if(f.offer && f.space) begin
                    if(issued>=90 || f.tag!==stamp[issued]) `uvm_fatal("FOUR_TAG","unexpected reservation")
                    born[issued]=cycle;issued++;
                end
                for(int s=0;s<4;s++) begin
                    if(agent[s].v.ext_sram_valid && agent[s].v.ext_sram_grant && !agent[s].v.ext_sram_we) begin
                        if(!f.avail[s] || start[s]>=issued || f.stamp[s]!==stamp[start[s]])
                            `uvm_fatal("FOUR_SRAM","read tag mismatch")
                        start[s]++;
                    end
                    if(f.wire_v[s] && f.wire_r[s]) begin
                        int n;
                        n=f.wire_data[s][95:80];
                        if(n>=issued || n>=sent[s] || f.wire_data[s]!=={3'd0,4'(s),4'd3,21'd0,stamp[n],body(n,s)})
                            `uvm_fatal("RETRY_WORD","bad original or replayed payload")
                        if(++attempts[n][s]>3) `uvm_fatal("RETRY_LIMIT","too many retries")
                    end
                    if(f.tx[s]) begin
                        int n;
                        n=sent[s];
                        if(n>=start[s] || f.pkt[s]!=={3'd0,4'(s),4'd3,21'd0,stamp[n],body(n,s)})
                            `uvm_fatal("FOUR_PARTIAL",$sformatf("chip=%0d row=%0d got=%h want=%h",s,n,f.pkt[s],body(n,s)))
                        if(f.txr[s]) sent[s]++;
                    end
                end
                // Predict the first visible clock using the last accepted
                // shard from the preceding edge, irrespective of host ready.
                if(f.valid!==(retired<issued && seen[retired]==15))
                    `uvm_fatal("FOUR_TIME","early or late join")
                if(held && {f.ret,f.score,f.miss,f.canceled}!==saved) `uvm_fatal("FOUR_STABLE","result changed")
                if(f.valid) begin
                    int n;
                    logic signed [33:0] want;
                    n=retired;
                    want=(|(miss[n]|expired[n]) || |cancel[n])?0:gold[n];
                    if($test$plusargs("BAD_RESULT") && n==35) want[16]^=1;
                    if(f.ret!==stamp[n] || f.score!==want || f.miss!==(miss[n]|expired[n]) || f.canceled!==cancel[n] ||
                       (!(|(miss[n]|expired[n]) || |cancel[n]) && ((f.score>=0)!=label[n])))
                        `uvm_fatal("FOUR_SUM",$sformatf("sample=%0d tag=%h score=%0d want=%0d",n,f.ret,f.score,want))
                    if(f.take) begin
                        if(cycle-born[n]>age) age=cycle-born[n];
                        if(|(miss[n]|expired[n]) || |cancel[n]) errors++;
                        retired++;
                    end else stalls++;
                end
                held=f.valid && !f.take;saved={f.ret,f.score,f.miss,f.canceled};
                if(f.rx[3] && f.rxr[3]) begin
                    int s,n;
                    logic [127:0] packet;
                    packet=f.got[3];s=packet[124:121];n=packet[95:80];
                    if($test$plusargs("BAD_OWNER") && total==70) s^=1;
                    if($isunknown(packet) || s>=4 || n>=issued || n<retired || n>=sent[s] || seen[n][s] ||
                       packet[127:117]!=={3'd0,4'(s),4'd3} || packet[95:0]!=={stamp[n],(expired[n][s]?64'h4d495353_00000000:body(n,s))})
                        `uvm_fatal("FOUR_SOURCE",$sformatf("chip=%0d row=%0d got=%h",s,n,packet))
                    if(expired[n][s] && (cycle-born[n]<1201 || cycle-born[n]>1202))
                        `uvm_fatal("RETRY_AGE","terminal MISS at incorrect clock")
                    if(link_fail && s!=0 && f.reset_pcs[0]) peer_progress++;
                    if(n>retired && seen[retired]!=15) skew++;
                    seen[n][s]=1;total++;nrecv[s]++;
                end
                if(issued-retired>peak) peak=issued-retired;
                if(issued-retired>8 || (issued>retired && cycle-born[retired]>4500))
                    `uvm_fatal("FOUR_DEADLINE","credit or latency bound")
            end
        endtask
        task host_control();
            forever begin
                f.offer=issued<90 && !(link_fail && issued==44 && !f.retrain[0]);
                f.tag=issued<90 ? stamp[issued] : 0;
                f.take=cycle%1019>=493 && $urandom_range(4)!=0 && (!$test$plusargs("WINDOW") || f.room);
                for(int s=0;s<4;s++) f.inject[s]=(cycle+7*s)%31<9 && !(link_fail && s==0);
                @(negedge f.clk);
            end
        endtask
        int received,duplicates,losses,occupancy,old_acks;
        bit [3:0] delivered[90];
        task window_check();
            bit [3:0] blocked;
            logic [3:0][73:0] held;
            forever begin
                @(posedge f.clk);
                if(!f.rst_n) continue;
                if($isunknown({f.deliver,f.occupied,f.sent,f.repeat_word})) `uvm_fatal("WINDOW_X","unknown state")
                if($countones(f.occupied)>occupancy) occupancy=$countones(f.occupied);
                losses+=$countones(f.sent & f.erased);
                duplicates+=$countones(f.repeat_word);
                old_acks+=$countones(f.stale_ack);
                for(int d=0;d<4;d++) begin
                    int n;
                    logic signed [33:0] expected;
                    if(blocked[d] && (!f.deliver[d] || held[d]!==f.returned[d]))
                        `uvm_fatal("WINDOW_STALL","result changed under pressure")
                    blocked[d]=f.deliver[d] && !f.accept[d];
                    held[d]=f.returned[d];
                    if(f.deliver[d] && f.accept[d]) begin
                        n=f.returned[d][73:58];
                        if(n>=90 || n>=retired || delivered[n][d]) `uvm_fatal("WINDOW_DUP","duplicate or unknown tag")
                        expected=(|(miss[n]|expired[n]) || |cancel[n]) ? 0 : gold[n];
                        if(f.returned[d]!=={stamp[n],expected,(miss[n]|expired[n]),cancel[n]})
                            `uvm_fatal("WINDOW_DATA","wrong collective result or status")
                        delivered[n][d]=1;received++;
                    end
                end
            end
        endtask
        task run_phase(uvm_phase phase);
            int id,fd;
            string path;
            phase.raise_objection(this);
            faults=$test$plusargs("FAULTS");
            outage=$test$plusargs("OUTAGE");
            loss=$test$plusargs("LOSS");
            link_fail=$test$plusargs("LINK_FAIL");
            if(link_fail) for(int n=32;n<=43;n++) expired[n][0]=1;
            if(outage) for(int n=64;n<=75;n++) expired[n][2]=1;
            if(loss) begin expired[38]=2;expired[52]=9;end
            if(!$value$plusargs("CASES=%s",path)) `uvm_fatal("FOUR_CASE","path")
            fd=$fopen(path,"r");
            if(!fd || $fscanf(fd,"%h %d",w,bias)!=2) `uvm_fatal("FOUR_CASE","weights")
            for(int n=0;n<90;n++) begin
                int sum;
                sum=0;
                if($fscanf(fd,"%d %h %d %d",id,x[n],gold[n],label[n])!=4) `uvm_fatal("FOUR_CASE","data")
                stamp[n]={16'(n),16'(id)};
                for(int s=0;s<4;s++) begin
                    partial[n][s]=(s==0)?bias:0;
                    for(int k=s*2;k<s*2+2;k++) partial[n][s]+=$signed(x[n][k*8+:8])*$signed(w[k*8+:8]);
                    sum+=partial[n][s];
                end
                if(sum!=gold[n]) `uvm_fatal("FOUR_REF","split integer sum")
            end
            if(faults) begin miss[21]=2;cancel[41]=4;miss[58]=8;cancel[58]=1;end
            $fclose(fd);
            f.rst_n=0;f.stamp=0;f.drop_resp=0;f.cancel=0;f.offer=0;f.inject=0;f.take=0;f.tag=0;
            repeat(6) @(negedge f.clk);
            f.rst_n=1;for(int s=0;s<4;s++) agent[s].v.rst_n=1;
            fork check_bus();host_control(); join_none
            if($test$plusargs("WINDOW")) fork window_check(); join_none
            fork run_chip(0);run_chip(1);run_chip(2);run_chip(3);join
            while(retired<90) @(negedge f.clk);
            if($test$plusargs("WINDOW")) begin
                repeat(300) @(negedge f.clk);
                if(received!=360 || |f.occupied || |f.deliver || !losses || !duplicates ||
                    !old_acks || !f.erased_ack || !f.returned_late || occupancy<2)
                    `uvm_fatal("WINDOW_COUNT",$sformatf("got=%0d peak=%0d loss=%0d dup=%0d stale=%0d",received,occupancy,losses,duplicates,old_acks))
                `uvm_info("WINDOW_OK",$sformatf("returns=%0d peak=%0d data_loss=%0d ack_loss=%0d duplicate=%0d stale=%0d reordered=%0d",received,occupancy,losses,f.erased_ack,duplicates,old_acks,f.returned_late),UVM_NONE)
            end else repeat(96) @(negedge f.clk);
            for(int s=0;s<4;s++) if(agent[s].v.total_retired_insts!==274 || sent[s]!=90 || nrecv[s]!=90 || start[s]!=90)
                `uvm_fatal("FOUR_CHIP","incomplete shard")
            if(issued!=90 || total!=360 || retired!=90 || errors!=((faults?3:0)+(loss?2:0)+(outage?12:0)+(link_fail?12:0)) || peak!=8 || !stalls ||
              !skew || !f.crc || f.crc+f.filtered!==f.replays)
                `uvm_fatal("FOUR_COUNT",$sformatf("crc=%0d replay=%0d skew=%0d peak=%0d",f.crc,f.replays,skew,peak))
            if($test$plusargs("RECEIPT_LOSS")) begin
                for(int n=0;n<2;n++) for(int s=0;s<4;s++)
                    if(attempts[n][s]!=n+2) `uvm_fatal("RECEIPT_RETRY","wrong attempt count")
                if(f.timeouts || f.lost_receipts!=12 || f.retry_count!=12 || f.stale!=12)
                    `uvm_fatal("RECEIPT_COUNT",$sformatf("lost=%0d replay=%0d dup=%0d",f.lost_receipts,f.retry_count,f.stale))
                `uvm_info("RECEIPT_OK","12 lost receipts, 12 duplicates filtered",UVM_NONE)
            end
            if($test$plusargs("PCS_LOSS")) begin
                if(f.lost_link<10 || f.filtered!=f.lost_link || f.stale || f.retry_count)
                    `uvm_fatal("LINK_DUP",$sformatf("lost=%0d filtered=%0d",f.lost_link,f.filtered))
                `uvm_info("PCS_OK",$sformatf("lost=%0d filtered=%0d",f.lost_link,f.filtered),UVM_NONE)
            end
            if(link_fail) begin
                if(f.retrain[0]!=1 || f.discards[0]!=36 || f.timeouts!=12 || f.retry_count!=24 ||
                   f.isolated || f.stale || peer_progress<30 || stall_time<16 || reset_time<1200)
                    `uvm_fatal("LINK_RECOVERY",$sformatf("recover=%0d drops=%0d timeout=%0d retry=%0d peer=%0d stall=%0d reset=%0d stale=%0d",
                        f.retrain[0],f.discards[0],f.timeouts,f.retry_count,peer_progress,stall_time,reset_time,f.stale))
                `uvm_info("LINK_OK",$sformatf("local_reset_cycles=%0d backpressure=%0d peers=%0d drops=%0d",reset_time,stall_time,peer_progress,f.discards[0]),UVM_NONE)
            end
            if(outage) begin
                for(int n=64;n<=75;n++) if(attempts[n][2]!=3)
                    `uvm_fatal("OUTAGE_ATTEMPTS","missing original or retry")
                for(int n=76;n<90;n++) if(attempts[n][2]!=1)
                    `uvm_fatal("OUTAGE_RECOVERY","peer did not resume promptly")
            end
            if(loss) begin
                if(attempts[12][2]!=2 || attempts[38][1]!=3 || attempts[52][0]!=3 || attempts[52][3]!=3 ||
                   f.timeouts!==(outage?15:3) || f.stale!==1 || !f.late_sent || f.retry_count!==(outage?31:7))
                    `uvm_fatal("RETRY_TOTAL",$sformatf("retry=%0d timeout=%0d stale=%0d late=%b",f.retry_count,f.timeouts,f.stale,f.late_sent))
                `uvm_info("LOSS_CHECK",$sformatf("retry=%0d timeout=%0d stale=%0d",f.retry_count,f.timeouts,f.stale),UVM_NONE)
            end
            `uvm_info("NEW_UVM_PASS",$sformatf("samples=%0d shards=%0d instructions=1096 retired=%0d errors=%0d peak=%0d reordered=%0d stalls=%0d max_age=%0d crc=%0d replay=%0d cycles=%0d",issued,total,retired,errors,peak,skew,stalls,age,f.crc,f.replays,cycle),UVM_NONE)
            phase.drop_objection(this);
        endtask
    endclass
endpackage
module four_top;
    import uvm_pkg::*;import four_pkg::*;
    bit clk; always #5 clk=~clk;
    four_if f(clk);
    mlu_chip_top_if bus[4](clk);
    for(genvar s=0;s<4;s++) begin : chip
        mlu_chip_top_dut_wrap dut(bus[s]);
        mlu_sram_score_tx #(.SOURCE(4'(s))) send_score(.clk(clk),.rst_n(f.rst_n),
            .reserve_ready_o(f.avail[s]),.sample_i(f.stamp[s]),.dst_i(2'd3),
            .read_grant_i(bus[s].ext_sram_valid && bus[s].ext_sram_grant && !bus[s].ext_sram_we),
            .rvalid_i(bus[s].ext_sram_rvalid && !f.drop_resp[s]),.cancel_i(f.cancel[s]),
            .rdata_i(bus[s].ext_sram_rdata),.tx_valid_o(f.tx[s]),.tx_ready_i(f.txr[s]),
            .tx_flit_o(f.pkt[s]),.fault_o(f.bridge_err[s]));
        initial uvm_config_db#(virtual mlu_chip_top_if)::set(null,"*",$sformatf("chip%0d",s),bus[s]);
    end
    wire [3:0] raw_v,raw_r;
    wire [3:0][127:0] raw;
    assign raw_r[2:0]=3'b111;
    assign f.rxr[2:0]=raw_r[2:0];
    assign f.rx[2:0]=raw_v[2:0];
    // Fail physical PCS 0 before sample 32 enters the first router.
    // Resume after all twelve errors have retired. Pause only the next
    // reservation during lock qualification so no packet is misclassified.
    bit fail_link;
    initial fail_link=$test$plusargs("LINK_FAIL");
    int train;
    always @(negedge clk) begin
        if(!f.rst_n) begin f.down=0;f.locked=15;train=0;end
        else if(fail_link) begin
            if(f.wire_v[0] && f.wire_data[0][95:80]==32) begin f.down[0]=1;f.locked[0]=0;end
            if(f.down[0] && train==0 && f.discards[0]>=36) begin f.down[0]=0;train=1;end
            if(train>0 && train<=14) begin
                f.locked[0]=train!=5;
                if(train<=13 && !f.isolated[0]) `uvm_fatal("LINK_LOCK","premature recovery")
                train++;
            end
        end
    end
    bit lose_pcs,lose_receipt;
    int tick;
    initial begin
        lose_pcs=$test$plusargs("PCS_LOSS");
        lose_receipt=$test$plusargs("RECEIPT_LOSS");
    end
    always @(negedge clk) begin
        if(!f.rst_n) tick=0; else tick++;
        for(int s=0;s<4;s++) f.ack_drop[s]=lose_pcs && (tick+3*s)%11<3;
    end
    always @(posedge clk) begin
        if(!f.rst_n) begin f.lost_link<=0;f.filtered<=0;end
        else begin
            f.lost_link<=f.lost_link+$countones(node.pcs_rx_valid & f.ack_drop);
            f.filtered<=f.filtered+$countones(f.duplicates);
        end
    end
    mlu_4chip_oam_node #(.LINK_GUARD(1),.ACK_ERASURE(1)) node(
        .drop_ack_i(f.ack_drop),.duplicate_o(f.duplicates),
        .link_down_i(f.down),.link_locked_i(f.locked),.isolated_o(f.isolated),
        .pcs_reset_o(f.reset_pcs),.recoveries_o(f.retrain),.discards_o(f.discards),.clk_i(clk),.rst_ni(f.rst_n),
        .allreduce_start_i(1'b0),.allreduce_mode_i(1'b0),.local_grad_i('0),
        .chip_tx_valid_i(f.wire_v),.chip_tx_ready_o(f.wire_r),.chip_tx_flit_i(f.wire_data),
        .chip_rx_valid_o(raw_v),.chip_rx_ready_i(raw_r),.chip_rx_flit_o(raw),
        .link_err_inject_i(f.inject),.total_crc_errs_o(f.crc),.total_retransmits_o(f.replays));
    // Drop packets after the PCS links. Preserve one old response and
    // force it back into the receiver after tag slot reuse.
    bit loss,once,pending,outage;
    logic [127:0] delayed;
    wire [15:0] idx=raw[3][95:80];
    wire [3:0] sid=raw[3][124:121];
    wire transient_loss=idx==12 && sid==2 && !once;
    wire discard=(outage && sid==2 && idx>=64 && idx<=75) || loss && ((idx==38 && sid==1) || (idx==52 && (sid==0 || sid==3)) || transient_loss);
    wire rx_ok;
    assign raw_r[3]=rx_ok && !pending;
    initial begin loss=$test$plusargs("LOSS");outage=$test$plusargs("OUTAGE");end
    always @(posedge clk) begin
        if(!f.rst_n) begin once<=0;pending<=0;f.late_sent<=0;end
        else begin
            if(raw_v[3] && raw_r[3] && discard) begin
                if(transient_loss) once<=1;
                if(idx==38) delayed<=raw[3];
            end
            if(loss && f.valid && f.take && f.ret[31:16]==48) pending<=1;
            if(pending && rx_ok) begin pending<=0;f.late_sent<=1;end
        end
    end
    int copies[2][4];
    wire reject=lose_receipt && idx<2 && sid<4 && copies[idx[0]][sid[1:0]]<=idx;
    always @(posedge clk) begin
        if(!f.rst_n) begin
            f.lost_receipts<=0;
            for(int n=0;n<2;n++) for(int s=0;s<4;s++) copies[n][s]<=0;
        end else if(raw_v[3] && raw_r[3] && !discard && idx<2 && sid<4) begin
            copies[idx[0]][sid[1:0]]<=copies[idx[0]][sid[1:0]]+1;
            if(reject) f.lost_receipts<=f.lost_receipts+1;
        end
    end
    mlu_oam_recovery #(.ACK_ERASURE(1)) recovery(.drop_receipt_i(reject),.clk(clk),.rst_n(f.rst_n),.reserve_i(f.offer && f.space),
        .pop_i(f.valid && f.take),.tag_i(f.tag),
        .tx_valid_i(f.tx),.tx_ready_o(f.txr),.tx_data_i(f.pkt),
        .link_valid_o(f.wire_v),.link_ready_i(f.wire_r),.link_data_o(f.wire_data),
        .rx_valid_i(pending || (raw_v[3] && !discard)),.rx_ready_o(rx_ok),.rx_data_i(pending?delayed:raw[3]),
        .out_valid_o(f.rx[3]),.out_ready_i(f.rxr[3]),.out_data_o(f.got[3]),
        .replay_o(f.retry_count),.timeout_o(f.timeouts),.stale_o(f.stale),.fault_o(f.recovery_fault));
    bit window_on;
    initial window_on=$test$plusargs("WINDOW");
    wire [3:0] receipt;
    wire [31:0] echo;
    logic [3:0] ack,transport;
    logic [3:0][31:0] receipt_tag;
    int elapsed;
    mlu_collective_window scatter(.clk(clk),.rst_n(f.rst_n),
        .valid_i(window_on && f.valid && f.take),.ready_o(f.room),
        .result_i({f.ret,f.score,f.miss,f.canceled}),.transport_ready_i(transport),
        .ready_i(f.accept),.erase_i(f.erased),.valid_o(f.deliver),.result_o(f.returned),
        .sent_o(f.sent),.duplicate_o(f.repeat_word),.receipt_o(receipt),.receipt_tag_o(echo),
        .ack_i(ack),.ack_tag_i(receipt_tag),.stale_o(f.stale_ack),.active_o(f.occupied));
    // Receipt slots model return latency independent of the forward path.
    // LIFO service deliberately reorders tags. An old generation is also
    // injected with identical low bits to exercise full-width matching.
    logic [31:0] pending_ack[4][$];
    always @(posedge clk) begin
        if(!f.rst_n) begin
            elapsed=0;ack<=0;f.accept<=0;transport<=0;f.erased<=0;
            f.erased_ack=0;f.returned_late=0;
            for(int d=0;d<4;d++) pending_ack[d].delete();
        end else if(window_on) begin
            elapsed++;
            for(int d=0;d<4;d++) begin
                transport[d]<=(elapsed+3*d)%17!=0;
                f.accept[d]<=(elapsed+5*d)%13>3;
                f.erased[d]<=((elapsed+3*d)%11==0 || (d==1 && elapsed%1019>=490 && elapsed%1019<551));
                ack[d]<=0;
                if(receipt[d]) begin
                    if((elapsed+d)%5==0) f.erased_ack++;
                    else pending_ack[d].push_back(echo);
                end
                if(elapsed%23==0 && receipt[d]) begin
                    ack[d]<=1;receipt_tag[d]<=echo^32'h80000000;
                end else if(pending_ack[d].size() && elapsed%71>=24) begin
                    if(pending_ack[d].size()>1 && pending_ack[d][0]!=pending_ack[d][$]) f.returned_late++;
                    ack[d]<=1;receipt_tag[d]<=pending_ack[d].pop_back();
                end
            end
        end
    end
    mlu_oam_score_join fanin(.clk(clk),.rst_n(f.rst_n),.reserve_i(f.offer),.tag_i(f.tag),.space_o(f.space),
        .rx_valid_i(f.rx[3]),.rx_ready_o(f.rxr[3]),.rx_i(f.got[3]),.valid_o(f.valid),
        .ready_i(f.take),.tag_o(f.ret),.score_o(f.score),.missing_o(f.miss),.canceled_o(f.canceled),.fault_o(f.fault));
    initial begin
        uvm_config_db#(virtual four_if)::set(null,"*","link",f);
        #0;run_test();
    end
endmodule
