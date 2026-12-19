// =============================================================================
// File: rtl/mlu_tx_lifecycle_tracker.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06)
// Description: Full Transaction Lifecycle Tracker & Exactly-Once Commit Guard.
//              Tracks concurrent collective/DMA transactions across an explicit
//              8-state lifecycle (FREE -> ADMITTED -> COMPUTING -> INFLIGHT ->
//              RETRYING -> COMMITTED -> ACK_PENDING -> RETIRED / FENCED),
//              binding each slot to a monotonic generation epoch so:
//              1. Every stateful accumulation & SRAM write commits AT MOST ONCE.
//              2. Duplicate replays after ACK loss or link reset suppress side
//                 effects while regenerating idempotent receipts.
//              3. Stale/expired packets after timeout or slot-ID reuse are
//                 hard-rejected without corrupting active or reused slots.
//              4. Fault isolation: a timed-out/fenced slot never disrupts other
//                 healthy concurrent transactions.
// =============================================================================

module mlu_tx_lifecycle_tracker #(
  parameter int unsigned NUM_SLOTS       = 8,
  parameter int unsigned NUM_STEPS       = 6,
  parameter int unsigned FLITS_PER_STEP  = 2,
  parameter int unsigned EPOCH_W         = 4,
  parameter int unsigned DEADLINE_CYCLES = 256,
  localparam int unsigned SLOT_W         = (NUM_SLOTS <= 1) ? 1 : $clog2(NUM_SLOTS),
  localparam int unsigned TOTAL_FLITS    = NUM_STEPS * FLITS_PER_STEP,
  localparam int unsigned FLIT_IDX_W     = (TOTAL_FLITS <= 1) ? 1 : $clog2(TOTAL_FLITS),
  localparam int unsigned AGE_W          = $clog2(DEADLINE_CYCLES + 2)
) (
  input  logic                          clk,
  input  logic                          rst_n,

  // 1. Transaction Admission (supports dynamic slot allocation & ID reuse)
  input  logic                          admit_valid_i,
  output logic                          admit_ready_o,
  input  logic [31:0]                   admit_tag_i,
  output logic [SLOT_W-1:0]             admit_slot_o,
  output logic [EPOCH_W-1:0]            admit_epoch_o,

  // 2. Local Compute Completion Notification (COMPUTING -> INFLIGHT)
  input  logic                          compute_done_valid_i,
  input  logic [SLOT_W-1:0]             compute_done_slot_i,

  // 3. Link Fault / Retry Notification (INFLIGHT -> RETRYING)
  input  logic [NUM_SLOTS-1:0]          retry_event_i,

  // 4. Stateful Flit Accumulation / Side-Effect Commit Guard
  input  logic                          rx_valid_i,
  input  logic [SLOT_W-1:0]             rx_slot_i,
  input  logic [EPOCH_W-1:0]            rx_epoch_i,
  input  logic [31:0]                   rx_tag_i,
  input  logic [FLIT_IDX_W-1:0]         rx_flit_idx_i,
  output logic                          commit_allow_o,    // 1 => execute accumulation/write ONCE
  output logic                          dup_suppress_o,    // 1 => already committed, send idempotent ACK
  output logic                          stale_reject_o,    // 1 => wrong epoch/tag/state, hard drop

  // 5. Single-Shot SRAM Writeback Commit Guard (COMMITTED -> ACK_PENDING)
  input  logic                          wb_req_valid_i,
  input  logic [SLOT_W-1:0]             wb_req_slot_i,
  output logic                          wb_allow_o,

  // 6. Out-of-Order or In-Order Host Retirement (ACK_PENDING / FENCED -> FREE)
  input  logic                          retire_valid_i,
  input  logic [SLOT_W-1:0]             retire_slot_i,
  output logic                          retire_ok_o,

  // 7. Per-Slot Lifecycle Visibility & Telemetry Counters
  output logic [NUM_SLOTS-1:0]          slot_active_o,
  output logic [NUM_SLOTS-1:0]          slot_committed_o,
  output logic [NUM_SLOTS-1:0]          slot_ack_pending_o,
  output logic [NUM_SLOTS-1:0]          slot_fenced_o,
  output logic [31:0]                   total_admitted_o,
  output logic [31:0]                   total_commits_o,
  output logic [31:0]                   total_wb_commits_o,
  output logic [31:0]                   total_retired_o,
  output logic [31:0]                   dup_suppressed_o,
  output logic [31:0]                   stale_rejected_o,
  output logic [31:0]                   timeout_fenced_o,
  output logic [31:0]                   epoch_wraps_o,
  output logic                          invariant_fault_o
);

  typedef enum logic [2:0] {
    TX_FREE        = 3'd0,
    TX_ADMITTED    = 3'd1,
    TX_COMPUTING   = 3'd2,
    TX_INFLIGHT    = 3'd3,
    TX_RETRYING    = 3'd4,
    TX_COMMITTED   = 3'd5,
    TX_ACK_PENDING = 3'd6,
    TX_FENCED      = 3'd7
  } tx_state_e;

  tx_state_e                     state_q        [0:NUM_SLOTS-1];
  logic [EPOCH_W-1:0]            epoch_q        [0:NUM_SLOTS-1];
  logic [31:0]                   tag_q          [0:NUM_SLOTS-1];
  logic [TOTAL_FLITS-1:0]        flit_bitmap_q  [0:NUM_SLOTS-1];
  logic [NUM_SLOTS-1:0]          wb_done_q;
  logic [AGE_W-1:0]              age_q          [0:NUM_SLOTS-1];
  logic [SLOT_W-1:0]             alloc_ptr_q;

  // ---------------------------------------------------------------------------
  // 1. Dynamic Free-Slot Allocator (Round-Robin to Stress Slot ID Reuse)
  // ---------------------------------------------------------------------------
  logic              found_free;
  logic [SLOT_W-1:0] free_slot;

  always_comb begin
    found_free = 1'b0;
    free_slot  = alloc_ptr_q;
    for (int off = NUM_SLOTS - 1; off >= 0; off--) begin
      int idx;
      idx = ({24'd0, alloc_ptr_q} + off) % NUM_SLOTS;
      if (state_q[idx] == TX_FREE) begin
        found_free = 1'b1;
        free_slot  = SLOT_W'(idx);
      end
    end
  end

  assign admit_ready_o = rst_n && found_free && !invariant_fault_o;
  assign admit_slot_o  = free_slot;
  assign admit_epoch_o = epoch_q[free_slot];

  // ---------------------------------------------------------------------------
  // 2. Combinational Exactly-Once Guard Evaluation
  // ---------------------------------------------------------------------------
  wire rx_in_range   = ({1'b0, rx_flit_idx_i} < (FLIT_IDX_W + 1)'(TOTAL_FLITS));
  wire rx_live_state = (state_q[rx_slot_i] == TX_INFLIGHT) ||
                       (state_q[rx_slot_i] == TX_RETRYING);
  wire rx_post_state = (state_q[rx_slot_i] == TX_COMMITTED) ||
                       (state_q[rx_slot_i] == TX_ACK_PENDING);
  wire rx_id_match   = (rx_epoch_i == epoch_q[rx_slot_i]) && (rx_tag_i == tag_q[rx_slot_i]);
  wire rx_already    = rx_in_range ? flit_bitmap_q[rx_slot_i][rx_flit_idx_i] : 1'b1;

  // Commit allowed strictly ONCE per (slot, epoch, tag, flit_idx) while active
  assign commit_allow_o = rst_n && rx_valid_i && rx_in_range &&
                          rx_live_state && rx_id_match && !rx_already &&
                          (age_q[rx_slot_i] < AGE_W'(DEADLINE_CYCLES));

  // Duplicate suppression: matching live or post-commit generation whose flit
  // already committed -> suppress side effect, allow idempotent ACK regeneration
  assign dup_suppress_o = rst_n && rx_valid_i && rx_in_range &&
                          (rx_live_state || rx_post_state) && rx_id_match && rx_already;

  // Stale rejection: wrong epoch, wrong tag, FREE, COMPUTING, FENCED, or OOB
  assign stale_reject_o = rst_n && rx_valid_i && !commit_allow_o && !dup_suppress_o;

  // Single-shot SRAM writeback commit guard
  assign wb_allow_o = rst_n && wb_req_valid_i &&
                      (state_q[wb_req_slot_i] == TX_COMMITTED) && !wb_done_q[wb_req_slot_i];

  // Host retirement guard (allows retiring completed ACK_PENDING or FENCED slots)
  assign retire_ok_o = rst_n && retire_valid_i &&
                       ((state_q[retire_slot_i] == TX_ACK_PENDING) ||
                        (state_q[retire_slot_i] == TX_FENCED));

  // Per-slot visibility flags
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      slot_active_o[i]      = (state_q[i] != TX_FREE);
      slot_committed_o[i]   = (state_q[i] == TX_COMMITTED);
      slot_ack_pending_o[i] = (state_q[i] == TX_ACK_PENDING);
      slot_fenced_o[i]      = (state_q[i] == TX_FENCED);
    end
  end

  // Combinational next-flit-bitmap per slot (avoids local vars in always_ff)
  logic [TOTAL_FLITS-1:0] next_bmap [0:NUM_SLOTS-1];
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      next_bmap[i] = flit_bitmap_q[i];
      if (commit_allow_o && (rx_slot_i == SLOT_W'(i))) begin
        next_bmap[i][rx_flit_idx_i] = 1'b1;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 3. Sequential Lifecycle State Transitions & Epoch Generation Maintenance
  // ---------------------------------------------------------------------------
  // Compute and transport deadlines can coincide across different slots.
  // Derive both the state transition and the count from one event bitmap.
  logic [NUM_SLOTS-1:0] fence_event;
  localparam int FENCE_W = $clog2(NUM_SLOTS + 1);
  logic [FENCE_W-1:0] fence_inc;
  always_comb begin
    fence_inc = '0;
    for (int i = 0; i < NUM_SLOTS; i++) begin
      fence_event[i] = (age_q[i] >= AGE_W'(DEADLINE_CYCLES)) && (
        ((state_q[i] == TX_COMPUTING) &&
          !(compute_done_valid_i && compute_done_slot_i == SLOT_W'(i))) ||
        (((state_q[i] == TX_INFLIGHT) || (state_q[i] == TX_RETRYING)) && !(&next_bmap[i]))
      );
      fence_inc = fence_inc + FENCE_W'(fence_event[i]);
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      alloc_ptr_q        <= '0;
      wb_done_q          <= '0;
      total_admitted_o   <= 32'd0;
      total_commits_o    <= 32'd0;
      total_wb_commits_o <= 32'd0;
      total_retired_o    <= 32'd0;
      dup_suppressed_o   <= 32'd0;
      stale_rejected_o   <= 32'd0;
      timeout_fenced_o   <= 32'd0;
      epoch_wraps_o      <= 32'd0;
      invariant_fault_o  <= 1'b0;
      for (int i = 0; i < NUM_SLOTS; i++) begin
        state_q[i]       <= TX_FREE;
        epoch_q[i]       <= '0;
        tag_q[i]         <= 32'd0;
        flit_bitmap_q[i] <= '0;
        age_q[i]         <= '0;
      end
    end else begin
      // Update telemetry for RX events
      timeout_fenced_o <= timeout_fenced_o + 32'(fence_inc);
      if (commit_allow_o) total_commits_o  <= total_commits_o  + 32'd1;
      if (dup_suppress_o) dup_suppressed_o <= dup_suppressed_o + 32'd1;
      if (stale_reject_o) stale_rejected_o <= stale_rejected_o + 32'd1;
      if (wb_allow_o)     total_wb_commits_o <= total_wb_commits_o + 32'd1;

      // Per-slot lifecycle progression (fully independent across slots!)
      for (int i = 0; i < NUM_SLOTS; i++) begin
        case (state_q[i])
          TX_FREE: begin
            // Admission handled below
          end

          TX_ADMITTED: begin
            // Automatic 1-cycle transition into COMPUTING
            state_q[i] <= TX_COMPUTING;
            age_q[i]   <= age_q[i] + 1'b1;
          end

          TX_COMPUTING: begin
            if (compute_done_valid_i && (compute_done_slot_i == SLOT_W'(i))) begin
              state_q[i] <= TX_INFLIGHT;
              age_q[i]   <= '0;
            end else if (fence_event[i]) begin
              state_q[i]       <= TX_FENCED;
            end else begin
              age_q[i] <= age_q[i] + 1'b1;
            end
          end

          TX_INFLIGHT, TX_RETRYING: begin
            if (commit_allow_o && (rx_slot_i == SLOT_W'(i))) begin
              flit_bitmap_q[i] <= next_bmap[i];
            end

            if (&next_bmap[i]) begin
              // All flits committed exactly once -> transition to COMMITTED
              state_q[i] <= TX_COMMITTED;
            end else if (fence_event[i]) begin
              // Deadline expired -> fence slot so no late side effects can land
              state_q[i]       <= TX_FENCED;
            end else begin
              age_q[i] <= age_q[i] + 1'b1;
              if (retry_event_i[i]) state_q[i] <= TX_RETRYING;
            end
          end

          TX_COMMITTED: begin
            if (wb_allow_o && (wb_req_slot_i == SLOT_W'(i))) begin
              wb_done_q[i] <= 1'b1;
              state_q[i]   <= TX_ACK_PENDING;
            end
          end

          TX_ACK_PENDING, TX_FENCED: begin
            if (retire_ok_o && (retire_slot_i == SLOT_W'(i))) begin
              state_q[i]       <= TX_FREE;
              flit_bitmap_q[i] <= '0;
              wb_done_q[i]     <= 1'b0;
              age_q[i]         <= '0;
              // Advance generation epoch so reused slot ID never collides with stale packets
              if (&epoch_q[i]) epoch_wraps_o <= epoch_wraps_o + 32'd1;
              epoch_q[i]       <= epoch_q[i] + 1'b1;
              total_retired_o  <= total_retired_o + 32'd1;
            end
          end

          default: invariant_fault_o <= 1'b1;
        endcase
      end

      // Slot admission (only targets a TX_FREE slot; never collides with retire on same slot)
      if (admit_valid_i && admit_ready_o) begin
        state_q[free_slot]       <= TX_ADMITTED;
        tag_q[free_slot]         <= admit_tag_i;
        flit_bitmap_q[free_slot] <= '0;
        wb_done_q[free_slot]     <= 1'b0;
        age_q[free_slot]         <= '0;
        total_admitted_o         <= total_admitted_o + 32'd1;
        alloc_ptr_q              <= (free_slot == SLOT_W'(NUM_SLOTS - 1)) ? '0 : (free_slot + 1'b1);
      end
    end
  end

endmodule : mlu_tx_lifecycle_tracker
