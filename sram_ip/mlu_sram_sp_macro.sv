// =============================================================================
// File: sram_ip/mlu_sram_sp_macro.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Industrial Parameterized Single-Port SRAM Macro with:
//              1. Integrated (72,64) Hsiao SECDED ECC Encoder/Decoder
//              2. Hardware 6-Phase March-C- BIST Engine
//              3. Fuse-Programmable Spare-Row Redundancy Remapping
//              4. Autonomous Background ECC Scrubbing Pointer & Writeback
//              5. Multi-Mode Low-Power FSM (Active, Light-Sleep, Deep-Sleep, SD)
// =============================================================================
`include "mlu_pkg.sv"

module mlu_sram_sp_macro #(
  parameter int unsigned DEPTH      = 256,
  parameter int unsigned DATA_W     = 64,
  parameter int unsigned ECC_W      = 72,
  parameter int unsigned ADDR_W     = $clog2(DEPTH),
  parameter int unsigned BIST_DEPTH = 16,
  parameter bit          FULL_WORD_WRITE_ONLY = 1'b0
)(
  input  logic                clk,
  input  logic                rst_n,

  // Functional SRAM Port
  input  logic                req_en_i,
  input  logic                req_we_i,
  input  logic [ADDR_W-1:0]   req_addr_i,
  input  logic [DATA_W-1:0]   req_wdata_i,
  input  logic [DATA_W/8-1:0] req_wmask_i,
  output logic [DATA_W-1:0]   rdata_o,
  output logic                rvalid_o,

  // ECC Diagnostics & Fault Injection
  input  logic [ECC_W-1:0]    err_inject_mask_i,
  output logic                sec_err_o,
  output logic                ded_err_o,
  output logic [7:0]          syndrome_o,

  // Hardware March-C- BIST Interface
  input  logic                bist_en_i,
  output logic                bist_done_o,
  output logic                bist_fail_o,
  output logic [ADDR_W-1:0]   bist_fail_addr_o,

  // Fuse-Programmable Spare-Row Redundancy Repair Interface
  input  logic                repair_en_i,
  input  logic [ADDR_W-1:0]   repair_bad_addr_i,
  output logic [DATA_W-1:0]   repair_spare_data_q,

  // Autonomous Background ECC Scrubbing Interface
  input  logic                scrub_en_i,
  output logic [ADDR_W-1:0]   scrub_addr_o,

  // Low-Power Control & Status
  input  logic                slp_i,
  input  logic                dslp_i,
  input  logic                sd_i,
  output logic                pwr_ready_o
);

  // ---------------------------------------------------------------------------
  // 1. Low-Power Mode State Machine
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    PWR_ACTIVE      = 3'd0,
    PWR_LIGHT_SLEEP = 3'd1,
    PWR_DEEP_SLEEP  = 3'd2,
    PWR_SHUTDOWN    = 3'd3,
    PWR_WAKEUP      = 3'd4
  } pwr_state_e;

  pwr_state_e pwr_state_q, pwr_state_d;

  always_comb begin
    pwr_state_d = pwr_state_q;
    if (sd_i) begin
      pwr_state_d = PWR_SHUTDOWN;
    end else if (dslp_i) begin
      pwr_state_d = PWR_DEEP_SLEEP;
    end else if (slp_i) begin
      pwr_state_d = PWR_LIGHT_SLEEP;
    end else begin
      case (pwr_state_q)
        PWR_DEEP_SLEEP, PWR_SHUTDOWN: pwr_state_d = PWR_WAKEUP;
        PWR_LIGHT_SLEEP, PWR_WAKEUP:  pwr_state_d = PWR_ACTIVE;
        default:                      pwr_state_d = PWR_ACTIVE;
      endcase
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) pwr_state_q <= PWR_ACTIVE;
    else        pwr_state_q <= pwr_state_d;
  end

  assign pwr_ready_o = (pwr_state_q == PWR_ACTIVE) && !slp_i && !dslp_i && !sd_i;

  // ---------------------------------------------------------------------------
  // 2. Hardware 6-Phase March-C- BIST FSM
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    BIST_IDLE = 3'd0,
    BIST_M0   = 3'd1, // Ascending Write 0
    BIST_M1   = 3'd2, // Ascending Read 0, Write 1
    BIST_M2   = 3'd3, // Ascending Read 1, Write 0
    BIST_M3   = 3'd4, // Descending Read 0, Write 1
    BIST_M4   = 3'd5, // Descending Read 1, Write 0
    BIST_M5   = 3'd6, // Ascending Read 0
    BIST_DONE = 3'd7
  } bist_state_e;

  localparam logic [ADDR_W-1:0] BIST_LAST_ADDR = ADDR_W'(BIST_DEPTH - 1);

  bist_state_e       bist_state_q;
  logic [ADDR_W-1:0] bist_addr_q;
  logic              bist_sub_q; // 0 = Read cycle, 1 = Check & Write cycle
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      bist_state_q     <= BIST_IDLE;
      bist_addr_q      <= '0;
      bist_sub_q       <= 1'b0;
      bist_done_o      <= 1'b0;
      bist_fail_o      <= 1'b0;
      bist_fail_addr_o <= '0;
    end else if (!bist_en_i) begin
      bist_state_q     <= BIST_IDLE;
      bist_addr_q      <= '0;
      bist_sub_q       <= 1'b0;
      bist_done_o      <= 1'b0;
      bist_fail_o      <= 1'b0;
      bist_fail_addr_o <= '0;
    end else if (pwr_ready_o) begin
      case (bist_state_q)
        BIST_IDLE: begin
          bist_state_q <= BIST_M0;
          bist_addr_q  <= '0;
          bist_sub_q   <= 1'b0;
        end
        BIST_M0: begin
          if (bist_addr_q == BIST_LAST_ADDR) begin
            bist_state_q <= BIST_M1;
            bist_addr_q  <= '0;
            bist_sub_q   <= 1'b0;
          end else begin
            bist_addr_q  <= bist_addr_q + 1'b1;
          end
        end
        BIST_M1, BIST_M2, BIST_M5: begin
          if (!bist_sub_q) begin
            bist_sub_q <= 1'b1;
          end else begin
            if ((rdata_o != ((bist_state_q == BIST_M2) ? {DATA_W{1'b1}} : {DATA_W{1'b0}})) || ded_err_o) begin
              bist_fail_o      <= 1'b1;
              bist_fail_addr_o <= bist_addr_q;
            end
            bist_sub_q <= 1'b0;
            if (bist_addr_q == BIST_LAST_ADDR) begin
              if (bist_state_q == BIST_M1) begin
                bist_state_q <= BIST_M2;
                bist_addr_q  <= '0;
              end else if (bist_state_q == BIST_M2) begin
                bist_state_q <= BIST_M3;
                bist_addr_q  <= BIST_LAST_ADDR;
              end else begin
                bist_state_q <= BIST_DONE;
              end
            end else begin
              bist_addr_q <= bist_addr_q + 1'b1;
            end
          end
        end
        BIST_M3, BIST_M4: begin
          if (!bist_sub_q) begin
            bist_sub_q <= 1'b1;
          end else begin
            if ((rdata_o != ((bist_state_q == BIST_M4) ? {DATA_W{1'b1}} : {DATA_W{1'b0}})) || ded_err_o) begin
              bist_fail_o      <= 1'b1;
              bist_fail_addr_o <= bist_addr_q;
            end
            bist_sub_q <= 1'b0;
            if (bist_addr_q == '0) begin
              bist_state_q <= (bist_state_q == BIST_M3) ? BIST_M4 : BIST_M5;
              bist_addr_q  <= (bist_state_q == BIST_M3) ? BIST_LAST_ADDR : '0;
            end else begin
              bist_addr_q  <= bist_addr_q - 1'b1;
            end
          end
        end
        BIST_DONE: begin
          bist_done_o <= 1'b1;
        end
        default: bist_state_q <= BIST_IDLE;
      endcase
    end
  end
  // ---------------------------------------------------------------------------
  // 3. Autonomous Background ECC Scrubbing Pointer (3-Phase Registered WB)
  //    Breaks combinational rd_out -> ECC decode -> eff_wdata -> ECC encode ->
  //    wd_in loop so hard SRAM macros close >1 GHz at 7nm without hurting
  //    normal 1-cycle functional read/write latency.
  // ---------------------------------------------------------------------------
  typedef enum logic [1:0] {
    SCRUB_RD    = 2'd0,
    SCRUB_LATCH = 2'd1,
    SCRUB_WB    = 2'd2
  } scrub_state_e;

  logic [ADDR_W-1:0] scrub_ptr_q;
  scrub_state_e      scrub_state_q;
  logic              scrub_wb_req_q;
  logic [DATA_W-1:0] scrub_wb_data_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      scrub_ptr_q     <= '0;
      scrub_state_q   <= SCRUB_RD;
      scrub_wb_req_q  <= 1'b0;
      scrub_wb_data_q <= '0;
    end else if (pwr_ready_o && scrub_en_i && !bist_en_i && !req_en_i) begin
      unique case (scrub_state_q)
        SCRUB_RD: begin
          scrub_state_q  <= SCRUB_LATCH;
          scrub_wb_req_q <= 1'b0;
        end
        SCRUB_LATCH: begin
          scrub_wb_req_q  <= sec_err_o;
          scrub_wb_data_q <= rdata_o;
          if (sec_err_o) begin
            scrub_state_q <= SCRUB_WB;
          end else begin
            scrub_state_q <= SCRUB_RD;
            scrub_ptr_q   <= scrub_ptr_q + 1'b1;
          end
        end
        SCRUB_WB: begin
          scrub_wb_req_q <= 1'b0;
          scrub_state_q  <= SCRUB_RD;
          scrub_ptr_q    <= scrub_ptr_q + 1'b1;
        end
        default: begin
          scrub_state_q  <= SCRUB_RD;
          scrub_wb_req_q <= 1'b0;
        end
      endcase
    end else begin
      scrub_state_q  <= SCRUB_RD;
      scrub_wb_req_q <= 1'b0;
    end
  end

  assign scrub_addr_o = scrub_ptr_q;

  // ---------------------------------------------------------------------------
  // 4. Effective SRAM Port Mux (BIST > Functional > Background Scrub)
  // ---------------------------------------------------------------------------
  logic                eff_en;
  logic                eff_we;
  logic [ADDR_W-1:0]   eff_addr;
  logic [DATA_W-1:0]   eff_wdata;
  logic [DATA_W/8-1:0] eff_wmask;

  always_comb begin
    eff_en    = 1'b0;
    eff_we    = 1'b0;
    eff_addr  = req_addr_i;
    eff_wdata = req_wdata_i;
    eff_wmask = req_wmask_i;

    if (pwr_ready_o) begin
      if (bist_en_i) begin
        eff_addr  = bist_addr_q;
        eff_wmask = {(DATA_W/8){1'b1}};
        case (bist_state_q)
          BIST_M0: begin
            eff_en    = 1'b1;
            eff_we    = 1'b1;
            eff_wdata = '0;
          end
          BIST_M1, BIST_M3: begin
            eff_en    = 1'b1;
            eff_we    = bist_sub_q;
            eff_wdata = {DATA_W{1'b1}};
          end
          BIST_M2, BIST_M4: begin
            eff_en    = 1'b1;
            eff_we    = bist_sub_q;
            eff_wdata = '0;
          end
          BIST_M5: begin
            eff_en    = !bist_sub_q;
            eff_we    = 1'b0;
          end
          default: eff_en = 1'b0;
        endcase
      end else if (req_en_i) begin
        eff_en    = 1'b1;
        eff_we    = req_we_i;
        eff_addr  = req_addr_i;
        eff_wdata = req_wdata_i;
        eff_wmask = req_wmask_i;
      end else if (scrub_en_i) begin
        eff_en    = (scrub_state_q == SCRUB_RD) || ((scrub_state_q == SCRUB_WB) && scrub_wb_req_q);
        eff_we    = (scrub_state_q == SCRUB_WB) && scrub_wb_req_q;
        eff_addr  = scrub_ptr_q;
        eff_wdata = scrub_wb_data_q;
        eff_wmask = {(DATA_W/8){1'b1}};
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 5. SRAM Core Array + Spare-Row Redundancy + SECDED ECC Codec
  // ---------------------------------------------------------------------------
`ifdef SYNTH_SRAM_DEPTH
  localparam int unsigned PHYS_DEPTH  = `SYNTH_SRAM_DEPTH;
  localparam int unsigned PHYS_ADDR_W = $clog2(PHYS_DEPTH);
`else
  localparam int unsigned PHYS_DEPTH  = DEPTH;
  localparam int unsigned PHYS_ADDR_W = ADDR_W;
`endif
`ifndef USE_REAL_SG13_SRAM
`ifndef USE_REAL_SG13_SRAM_3CORNER
`ifndef USE_ASAP7_FAKERAM
  logic [ECC_W-1:0]  mem_array     [0:PHYS_DEPTH-1];
`endif
`endif
`endif
  logic [ECC_W-1:0]  sram_rd_word_q;
  logic [ECC_W-1:0]  spare_row_q;
  logic              hit_spare_row;
  logic              hit_spare_row_q;
  logic [ECC_W-1:0]  rd_codeword_mux;
  logic [DATA_W-1:0] enc_din;
  logic [ECC_W-1:0]  enc_codeword;

  assign hit_spare_row = repair_en_i && (eff_addr == repair_bad_addr_i);

  always_comb begin
    enc_din = eff_wdata;
    if (!FULL_WORD_WRITE_ONLY) begin
      for (int byte_idx = 0; byte_idx < DATA_W/8; byte_idx++) begin
        if (eff_wmask[byte_idx]) begin
          enc_din[byte_idx*8 +: 8] = eff_wdata[byte_idx*8 +: 8];
        end else begin
          enc_din[byte_idx*8 +: 8] = rdata_o[byte_idx*8 +: 8];
        end
      end
    end
  end

  assign rd_codeword_mux = hit_spare_row_q ? spare_row_q : sram_rd_word_q;

  mlu_sram_secded_ecc u_ecc_codec (
    .data_i            (enc_din),
    .codeword_o        (enc_codeword),
    .codeword_i        (rd_codeword_mux),
    .err_inject_mask_i (err_inject_mask_i),
    .data_o            (rdata_o),
    .syndrome_o        (syndrome_o),
    .sec_err_o         (sec_err_o),
    .ded_err_o         (ded_err_o)
  );

`ifdef USE_REAL_SG13_SRAM
  // Real IHP SG13G2 130nm Hard SRAM Macros (2048x64 Data + 4096x8 SECDED ECC)
  wire        sg13_men = eff_en && !hit_spare_row;
  wire        sg13_wen = eff_we && !hit_spare_row;
  wire        sg13_ren = eff_en && !eff_we && !hit_spare_row;
  wire [10:0] sg13_a11 = {{(11-PHYS_ADDR_W){1'b0}}, eff_addr[PHYS_ADDR_W-1:0]};
  wire [11:0] sg13_a12 = {1'b0, sg13_a11};
  wire [63:0] sg13_d64_out;
  wire [7:0]  sg13_ecc8_out;

  RM_IHPSG13_1P_2048x64_c2_bm_bist u_sg13_data_macro (
    .A_CLK       (clk),
    .A_MEN       (sg13_men),
    .A_WEN       (sg13_wen),
    .A_REN       (sg13_ren),
    .A_ADDR      (sg13_a11),
    .A_DIN       (enc_codeword[63:0]),
    .A_DLY       (1'b1),
    .A_DOUT      (sg13_d64_out),
    .A_BM        (64'hFFFF_FFFF_FFFF_FFFF),
    .A_BIST_CLK  (1'b0),
    .A_BIST_EN   (1'b0),
    .A_BIST_MEN  (1'b0),
    .A_BIST_WEN  (1'b0),
    .A_BIST_REN  (1'b0),
    .A_BIST_ADDR (11'd0),
    .A_BIST_DIN  (64'd0),
    .A_BIST_BM   (64'd0)
  );

  RM_IHPSG13_1P_4096x8_c3_bm_bist u_sg13_ecc_macro (
    .A_CLK       (clk),
    .A_MEN       (sg13_men),
    .A_WEN       (sg13_wen),
    .A_REN       (sg13_ren),
    .A_ADDR      (sg13_a12),
    .A_DIN       (enc_codeword[71:64]),
    .A_DLY       (1'b1),
    .A_DOUT      (sg13_ecc8_out),
    .A_BM        (8'hFF),
    .A_BIST_CLK  (1'b0),
    .A_BIST_EN   (1'b0),
    .A_BIST_MEN  (1'b0),
    .A_BIST_WEN  (1'b0),
    .A_BIST_REN  (1'b0),
    .A_BIST_ADDR (12'd0),
    .A_BIST_DIN  (8'd0),
    .A_BIST_BM   (8'd0)
  );

  assign sram_rd_word_q = {sg13_ecc8_out, sg13_d64_out};
`elsif USE_REAL_SG13_SRAM_3CORNER
  // 3-Corner (SS/TT/FF) Qualified Real IHP SG13G2 Hard SRAM Macros:
  // 2x RM_IHPSG13_1P_8192x32_c4 (64-bit data) + 1x RM_IHPSG13_1P_4096x16_c3_bm_bist (8-bit ECC)
  // Per-macro replicated control signals reduce fanout slew across macro channels.
  wire        sg13_men_lo  = eff_en && !hit_spare_row;
  wire        sg13_wen_lo  = eff_we && !hit_spare_row;
  wire        sg13_ren_lo  = eff_en && !eff_we && !hit_spare_row;
  wire        sg13_men_hi  = eff_en && !hit_spare_row;
  wire        sg13_wen_hi  = eff_we && !hit_spare_row;
  wire        sg13_ren_hi  = eff_en && !eff_we && !hit_spare_row;
  wire        sg13_men_ecc = eff_en && !hit_spare_row;
  wire        sg13_wen_ecc = eff_we && !hit_spare_row;
  wire        sg13_ren_ecc = eff_en && !eff_we && !hit_spare_row;
  wire [12:0] sg13_a13 = {{(13-PHYS_ADDR_W){1'b0}}, eff_addr[PHYS_ADDR_W-1:0]};
  wire [31:0] sg13_lo_out, sg13_hi_out;
  wire [15:0] sg13_ecc16_out;

  RM_IHPSG13_1P_8192x32_c4 u_sg13_data_lo (
    .A_CLK  (clk),
    .A_MEN  (sg13_men_lo),
    .A_WEN  (sg13_wen_lo),
    .A_REN  (sg13_ren_lo),
    .A_ADDR (sg13_a13),
    .A_DIN  (enc_codeword[31:0]),
    .A_DLY  (1'b1),
    .A_DOUT (sg13_lo_out)
  );

  RM_IHPSG13_1P_8192x32_c4 u_sg13_data_hi (
    .A_CLK  (clk),
    .A_MEN  (sg13_men_hi),
    .A_WEN  (sg13_wen_hi),
    .A_REN  (sg13_ren_hi),
    .A_ADDR (sg13_a13),
    .A_DIN  (enc_codeword[63:32]),
    .A_DLY  (1'b1),
    .A_DOUT (sg13_hi_out)
  );

  RM_IHPSG13_1P_4096x16_c3_bm_bist u_sg13_ecc_macro (
    .A_CLK       (clk),
    .A_MEN       (sg13_men_ecc),
    .A_WEN       (sg13_wen_ecc),
    .A_REN       (sg13_ren_ecc),
    .A_ADDR      (sg13_a13[11:0]),
    .A_DIN       ({8'd0, enc_codeword[71:64]}),
    .A_DLY       (1'b1),
    .A_DOUT      (sg13_ecc16_out),
    .A_BM        (16'h00FF),
    .A_BIST_CLK  (1'b0),
    .A_BIST_EN   (1'b0),
    .A_BIST_MEN  (1'b0),
    .A_BIST_WEN  (1'b0),
    .A_BIST_REN  (1'b0),
    .A_BIST_ADDR (12'd0),
    .A_BIST_DIN  (16'd0),
    .A_BIST_BM   (16'd0)
  );

  assign sram_rd_word_q = {sg13_ecc16_out[7:0], sg13_hi_out, sg13_lo_out};
`elsif USE_ASAP7_FAKERAM
  // ASAP7 7nm OpenROAD FakeRAM7 Hard SRAM Macros:
  // 2x fakeram7_2048x39 (36b + 36b = 72-bit SECDED ECC codeword per bank, 0.00671 mm2/bank)
  wire        asap7_ce_lo = eff_en && !hit_spare_row;
  wire        asap7_we_lo = eff_we && !hit_spare_row;
  wire        asap7_ce_hi = eff_en && !hit_spare_row;
  wire        asap7_we_hi = eff_we && !hit_spare_row;
  wire [10:0] asap7_a11;
  generate
    if (PHYS_ADDR_W >= 11) begin : gen_a11_trunc
      assign asap7_a11 = eff_addr[10:0];
    end else begin : gen_a11_zext
      assign asap7_a11 = {{(11-PHYS_ADDR_W){1'b0}}, eff_addr[PHYS_ADDR_W-1:0]};
    end
  endgenerate
  wire [38:0] asap7_lo_out, asap7_hi_out;

  fakeram7_2048x39 u_asap7_sram_lo (
    .clk     (clk),
    .ce_in   (asap7_ce_lo),
    .we_in   (asap7_we_lo),
    .addr_in (asap7_a11),
    .wd_in   ({3'b000, enc_codeword[35:0]}),
    .rd_out  (asap7_lo_out)
  );

  fakeram7_2048x39 u_asap7_sram_hi (
    .clk     (clk),
    .ce_in   (asap7_ce_hi),
    .we_in   (asap7_we_hi),
    .addr_in (asap7_a11),
    .wd_in   ({3'b000, enc_codeword[71:36]}),
    .rd_out  (asap7_hi_out)
  );

  assign sram_rd_word_q = {asap7_hi_out[35:0], asap7_lo_out[35:0]};
  wire _unused_asap7_ok = &{1'b0, asap7_lo_out[38:36], asap7_hi_out[38:36]};
`else
  always_ff @(posedge clk) begin
    if (eff_en) begin
      if (eff_we && !hit_spare_row) begin
        mem_array[eff_addr[PHYS_ADDR_W-1:0]] <= enc_codeword;
      end
      sram_rd_word_q <= mem_array[eff_addr[PHYS_ADDR_W-1:0]];
    end
  end
`endif

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      spare_row_q     <= '0;
      hit_spare_row_q <= 1'b0;
      rvalid_o        <= 1'b0;
    end else begin
      rvalid_o <= eff_en && !eff_we && (!bist_en_i) && (req_en_i);
      if (eff_en) begin
        if (eff_we && hit_spare_row) begin
          spare_row_q <= enc_codeword;
        end
        if (!eff_we) begin
          hit_spare_row_q <= hit_spare_row;
        end
      end
    end
  end

  assign repair_spare_data_q = spare_row_q[DATA_W-1:0];

  wire _unused_sram_ok = &{1'b0, eff_wmask};

endmodule : mlu_sram_sp_macro
