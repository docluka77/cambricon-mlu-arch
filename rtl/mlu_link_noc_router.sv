// =============================================================================
// File: rtl/mlu_link_noc_router.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Cambricon MLU-Link 5-Port (Local, N, S, E/D2D, W/MLU-Link)
//              128-bit Coherent Packetized NoC Router with Dual Virtual Channels
//              (VC0 Req/DMA, VC1 Resp/AllReduce), Wormhole Packet Lock, Credit
//              Flow Control, and In-Router Hardware AllReduce Combiner.
// =============================================================================
`include "mlu_pkg.sv"

module mlu_link_noc_router #(
  parameter logic [3:0] ROUTER_ID      = 4'd0,
  parameter bit         CUT_READY_LOOP = 1'b0
) (
  input  logic             clk,
  input  logic             rst_n,

  // In-Router Hardware Ring/Tree AllReduce Combiner Enable
  input  logic             allreduce_en_i,

  // 5-Port Input Links (0: Local, 1: North, 2: South, 3: East/D2D, 4: West/C2C)
  input  logic [4:0]        in_valid_i,
  output logic [4:0]        in_ready_o,
  input  logic [4:0][127:0] in_flit_i,

  // 5-Port Output Links
  output logic [4:0]        out_valid_o,
  input  logic [4:0]        out_ready_i,
  output logic [4:0][127:0] out_flit_o,

  // Performance & QoS Telemetry Counters
  output logic [31:0]       routed_flit_cnt_o,
  output logic [31:0]       vc1_priority_cnt_o
);

  localparam int unsigned NUM_PORTS = 5;

  // ---------------------------------------------------------------------------
  // 1. Deterministic Deadlock-Free Dimension-Ordered Routing Function
  // ---------------------------------------------------------------------------
  function automatic logic [2:0] route_lookup(input logic [3:0] dst_id);
    if (dst_id == ROUTER_ID) begin
      route_lookup = 3'd0; // Port 0: Local Cluster
    end else if (dst_id[3:2] == 2'b11) begin
      route_lookup = 3'd4; // Port 4: West / Off-Chip MLU-Link Aperture
    end else if (dst_id[3:2] == 2'b10) begin
      route_lookup = 3'd3; // Port 3: East / Die-to-Die C2C Aperture
    end else if (dst_id[3:2] == 2'b01) begin
      route_lookup = 3'd2; // Port 2: South Intra-Die Mesh
    end else begin
      /* verilator lint_off CMPCONST */
      if (dst_id[1:0] > ROUTER_ID[1:0]) begin
      /* verilator lint_on CMPCONST */
        route_lookup = 3'd1; // Port 1: North Intra-Die Mesh
      end else begin
        route_lookup = 3'd2; // Port 2: South Intra-Die Mesh
      end
    end
  endfunction

  // ---------------------------------------------------------------------------
  // 2. Per-Input-Port Dual Virtual Channel Buffers (VC0: Req, VC1: Resp/AR)
  //    mlu_noc_flit_t bit layout:
  //      [127:126] flit_type, [125] vc_id, [124:121] src_id, [120:117] dst_id,
  //      [116:112] pkt_seq, [111:96] crc16_or_cmd, [95:64] addr, [63:0] payload
  // ---------------------------------------------------------------------------
  logic [NUM_PORTS-1:0]         vc0_valid_q, vc1_valid_q;
  logic [NUM_PORTS-1:0][127:0]  vc0_flit_q;
  logic [NUM_PORTS-1:0][127:0]  vc1_flit_q;
  logic [NUM_PORTS-1:0][2:0]    vc0_dst_p_q;
  logic [NUM_PORTS-1:0][2:0]    vc1_dst_p_q;

  logic [NUM_PORTS-1:0]         vc0_pop, vc1_pop;
  logic [NUM_PORTS-1:0]         vc0_push, vc1_push;

  always_comb begin
    for (int p = 0; p < NUM_PORTS; p++) begin
      if (in_valid_i[p]) begin
        if (in_flit_i[p][125] == 1'b1) begin
          in_ready_o[p] = !vc1_valid_q[p] || (!CUT_READY_LOOP && vc1_pop[p]);
        end else begin
          in_ready_o[p] = !vc0_valid_q[p] || (!CUT_READY_LOOP && vc0_pop[p]);
        end
      end else begin
        in_ready_o[p] = !vc0_valid_q[p] || !vc1_valid_q[p];
      end
      vc0_push[p] = in_valid_i[p] && (in_flit_i[p][125] == 1'b0) && in_ready_o[p];
      vc1_push[p] = in_valid_i[p] && (in_flit_i[p][125] == 1'b1) && in_ready_o[p];
    end
  end

  // ---------------------------------------------------------------------------
  // 3. Wormhole Output Port Lock & Round-Robin Priority State
  // ---------------------------------------------------------------------------
  logic [NUM_PORTS-1:0]                  lock_active_q;
  logic [NUM_PORTS-1:0][2:0]             lock_in_p_q;
  logic [NUM_PORTS-1:0]                  lock_vc_q;
  logic [NUM_PORTS-1:0][2:0]             rr_ptr_q;

  logic [NUM_PORTS-1:0]                  out_grant_v;
  logic [NUM_PORTS-1:0][2:0]             out_grant_in_p;
  logic [NUM_PORTS-1:0]                  out_grant_vc;
  logic [NUM_PORTS-1:0][NUM_PORTS-1:0]   out_ar_combine;
  logic [NUM_PORTS-1:0][127:0]           out_flit_s;

  // ---------------------------------------------------------------------------
  // 4. Grant-First Crossbar Arbitration, Wormhole Locking & Parallel AR Tree
  //    - Static rotate-and-prioritize 5-bit RR arbiter (zero mod-5 add/sub).
  //    - Pre-computed balanced 64-bit AllReduce tree runs in parallel with
  //      scalar arbitration rather than serializing behind the 128-bit mux.
  // ---------------------------------------------------------------------------
  function automatic logic [3:0] rr_pick_5(input logic [4:0] req_m, input logic [2:0] ptr);
    logic [4:0] rot_m;
    logic [2:0] rel_idx;
    logic [2:0] abs_idx;
    logic       v;
    case (ptr)
      3'd1:    rot_m = {req_m[0],   req_m[4:1]};
      3'd2:    rot_m = {req_m[1:0], req_m[4:2]};
      3'd3:    rot_m = {req_m[2:0], req_m[4:3]};
      3'd4:    rot_m = {req_m[3:0], req_m[4]};
      default: rot_m = req_m;
    endcase
    v = |rot_m;
    if      (rot_m[0]) rel_idx = 3'd0;
    else if (rot_m[1]) rel_idx = 3'd1;
    else if (rot_m[2]) rel_idx = 3'd2;
    else if (rot_m[3]) rel_idx = 3'd3;
    else               rel_idx = 3'd4;
    // Constant-depth wrap-around sum (ptr + rel_idx) mod 5
    case ({ptr, rel_idx})
      6'o00, 6'o14, 6'o23, 6'o32, 6'o41: abs_idx = 3'd0;
      6'o01, 6'o10, 6'o24, 6'o33, 6'o42: abs_idx = 3'd1;
      6'o02, 6'o11, 6'o20, 6'o34, 6'o43: abs_idx = 3'd2;
      6'o03, 6'o12, 6'o21, 6'o30, 6'o44: abs_idx = 3'd3;
      default:                           abs_idx = 3'd4;
    endcase
    rr_pick_5 = {v, abs_idx};
  endfunction

  always_comb begin
    logic [2:0]   lp;
    logic [4:0]   vc1_req_m, vc0_req_m, ar_part_m;
    logic [3:0]   pick_vc1, pick_vc0;
    logic [127:0] sel_flit;
    logic [63:0]  ar_t0, ar_t1, ar_t2, ar_t3, ar_t4;
    logic [63:0]  ar_s01, ar_s23, ar_s0123, sum_payload;

    lp          = 3'd0;
    vc1_req_m   = 5'd0; vc0_req_m = 5'd0; ar_part_m = 5'd0;
    pick_vc1    = 4'd0; pick_vc0  = 4'd0;
    sel_flit    = 128'd0;
    ar_t0       = 64'd0; ar_t1 = 64'd0; ar_t2 = 64'd0; ar_t3 = 64'd0; ar_t4 = 64'd0;
    ar_s01      = 64'd0; ar_s23 = 64'd0; ar_s0123 = 64'd0; sum_payload = 64'd0;

    for (int op = 0; op < NUM_PORTS; op++) begin
      out_grant_v[op]    = 1'b0;
      out_grant_in_p[op] = 3'd0;
      out_grant_vc[op]   = 1'b0;
      out_ar_combine[op] = '0;
      out_flit_s[op]     = '0;

      // Parallel pre-decode of 5-bit request & AllReduce participant masks
      for (int ip = 0; ip < NUM_PORTS; ip++) begin
        vc1_req_m[ip] = vc1_valid_q[ip] && (vc1_dst_p_q[ip] == op[2:0]);
        vc0_req_m[ip] = vc0_valid_q[ip] && (vc0_dst_p_q[ip] == op[2:0]);
        ar_part_m[ip] = vc1_req_m[ip] && (vc1_flit_q[ip][127:126] == mlu_pkg::FLIT_HEAD_TAIL);
      end

      // Parallel balanced 3-level 64-bit AllReduce adder tree
      ar_t0       = ar_part_m[0] ? vc1_flit_q[0][63:0] : 64'd0;
      ar_t1       = ar_part_m[1] ? vc1_flit_q[1][63:0] : 64'd0;
      ar_t2       = ar_part_m[2] ? vc1_flit_q[2][63:0] : 64'd0;
      ar_t3       = ar_part_m[3] ? vc1_flit_q[3][63:0] : 64'd0;
      ar_t4       = ar_part_m[4] ? vc1_flit_q[4][63:0] : 64'd0;
      ar_s01      = ar_t0 + ar_t1;
      ar_s23      = ar_t2 + ar_t3;
      ar_s0123    = ar_s01 + ar_s23;
      sum_payload = ar_s0123 + ar_t4;

      // Phase 1: Pure O(1)-depth scalar 5-bit arbitration
      pick_vc1 = rr_pick_5(vc1_req_m, rr_ptr_q[op]);
      pick_vc0 = rr_pick_5(vc0_req_m, rr_ptr_q[op]);
      if (lock_active_q[op]) begin
        lp = lock_in_p_q[op];
        if (lock_vc_q[op] ? vc1_valid_q[lp] : vc0_valid_q[lp]) begin
          out_grant_v[op]    = 1'b1;
          out_grant_in_p[op] = lp;
          out_grant_vc[op]   = lock_vc_q[op];
        end
      end else if (pick_vc1[3]) begin
        out_grant_v[op]    = 1'b1;
        out_grant_in_p[op] = pick_vc1[2:0];
        out_grant_vc[op]   = 1'b1;
      end else if (pick_vc0[3]) begin
        out_grant_v[op]    = 1'b1;
        out_grant_in_p[op] = pick_vc0[2:0];
        out_grant_vc[op]   = 1'b0;
      end

      // Phase 2: Single 128-bit 5:1 crossbar mux per output port + AR payload select
      if (out_grant_v[op]) begin
        sel_flit = out_grant_vc[op] ? vc1_flit_q[out_grant_in_p[op]]
                                    : vc0_flit_q[out_grant_in_p[op]];
        out_flit_s[op] = sel_flit;

        if (!lock_active_q[op] && out_grant_vc[op] && allreduce_en_i &&
            (sel_flit[127:126] == mlu_pkg::FLIT_HEAD_TAIL)) begin
          out_ar_combine[op]   = ar_part_m;
          out_flit_s[op][63:0] = sum_payload;
        end
      end

      out_valid_o[op] = out_grant_v[op];
      out_flit_o[op]  = out_flit_s[op];
    end
  end

  // Arbitration observes buffered requests only. Downstream ready commits
  // the winning inputs separately, including every VC1 participant in a sum.
  always_comb begin
    vc0_pop = '0;
    vc1_pop = '0;
    for (int op = 0; op < NUM_PORTS; op++) begin
      if (out_grant_v[op] && out_ready_i[op]) begin
        if (|out_ar_combine[op])
          vc1_pop |= out_ar_combine[op];
        else if (out_grant_vc[op])
          vc1_pop[out_grant_in_p[op]] = 1'b1;
        else
          vc0_pop[out_grant_in_p[op]] = 1'b1;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 5. Sequential State: VC Buffers, Wormhole Locks, RR Arbiters & Telemetry
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    logic [31:0] add_routed;
    logic [31:0] add_vc1;
    if (!rst_n) begin
      vc0_valid_q        <= '0;
      vc1_valid_q        <= '0;
      lock_active_q      <= '0;
      lock_vc_q          <= '0;
      routed_flit_cnt_o  <= 32'd0;
      vc1_priority_cnt_o <= 32'd0;
      for (int p = 0; p < NUM_PORTS; p++) begin
        vc0_flit_q[p]  <= '0;
        vc1_flit_q[p]  <= '0;
        vc0_dst_p_q[p] <= 3'd0;
        vc1_dst_p_q[p] <= 3'd0;
        lock_in_p_q[p] <= 3'd0;
        rr_ptr_q[p]    <= 3'd0;
      end
    end else begin
      // Update Input VC0 & VC1 Buffers
      for (int p = 0; p < NUM_PORTS; p++) begin
        if (vc0_push[p]) begin
          vc0_valid_q[p] <= 1'b1;
          vc0_flit_q[p]  <= in_flit_i[p];
          if ((in_flit_i[p][127:126] == mlu_pkg::FLIT_HEAD) ||
              (in_flit_i[p][127:126] == mlu_pkg::FLIT_HEAD_TAIL)) begin
            vc0_dst_p_q[p] <= route_lookup(in_flit_i[p][120:117]);
          end
        end else if (vc0_pop[p]) begin
          vc0_valid_q[p] <= 1'b0;
        end

        if (vc1_push[p]) begin
          vc1_valid_q[p] <= 1'b1;
          vc1_flit_q[p]  <= in_flit_i[p];
          if ((in_flit_i[p][127:126] == mlu_pkg::FLIT_HEAD) ||
              (in_flit_i[p][127:126] == mlu_pkg::FLIT_HEAD_TAIL)) begin
            vc1_dst_p_q[p] <= route_lookup(in_flit_i[p][120:117]);
          end
        end else if (vc1_pop[p]) begin
          vc1_valid_q[p] <= 1'b0;
        end
      end

      // Update Wormhole Output Port Locks, Round-Robin Pointers & Counters
      add_routed = 32'd0;
      add_vc1    = 32'd0;
      for (int op = 0; op < NUM_PORTS; op++) begin
        if (out_valid_o[op] && out_ready_i[op]) begin
          add_routed = add_routed + 32'd1;
          if (out_grant_vc[op] || (|out_ar_combine[op])) begin
            add_vc1 = add_vc1 + 32'd1;
          end

          if (!lock_active_q[op]) begin
            if (out_flit_s[op][127:126] == mlu_pkg::FLIT_HEAD) begin
              lock_active_q[op] <= 1'b1;
              lock_in_p_q[op]   <= out_grant_in_p[op];
              lock_vc_q[op]     <= out_grant_vc[op];
            end
            rr_ptr_q[op] <= (out_grant_in_p[op] == 3'd4) ? 3'd0 : (out_grant_in_p[op] + 3'd1);
          end else begin
            if (out_flit_s[op][127:126] == mlu_pkg::FLIT_TAIL) begin
              lock_active_q[op] <= 1'b0;
              rr_ptr_q[op]      <= (lock_in_p_q[op] == 3'd4) ? 3'd0 : (lock_in_p_q[op] + 3'd1);
            end
          end
        end
      end
      routed_flit_cnt_o  <= routed_flit_cnt_o  + add_routed;
      vc1_priority_cnt_o <= vc1_priority_cnt_o + add_vc1;
    end
  end

endmodule : mlu_link_noc_router
