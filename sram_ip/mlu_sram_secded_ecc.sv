// =============================================================================
// File: sram_ip/mlu_sram_secded_ecc.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: (72,64) Hsiao Odd-Weight-Column SECDED ECC Encoder & Decoder.
//              Uses 56 weight-3 + 8 weight-5 columns for 64 data bits and
//              8 weight-1 columns for check bits, guaranteeing 100% single-error
//              correction (SEC) and 100% double-error detection (DED).
// =============================================================================
`include "mlu_pkg.sv"

module mlu_sram_secded_ecc #(
  parameter int unsigned DATA_W = 64,
  parameter int unsigned ECC_W  = 72
)(
  // Encode Path (Write to SRAM)
  input  logic [DATA_W-1:0] data_i,
  output logic [ECC_W-1:0]  codeword_o,

  // Decode & Error Injection Path (Read from SRAM)
  input  logic [ECC_W-1:0]  codeword_i,
  input  logic [ECC_W-1:0]  err_inject_mask_i,
  output logic [DATA_W-1:0] data_o,
  output logic [7:0]        syndrome_o,
  output logic              sec_err_o,
  output logic              ded_err_o
);

  // ---------------------------------------------------------------------------
  // 1. (72,64) Hsiao Parity-Check Matrix Columns (All 64 Data Columns Odd-Weight)
  //    Indices 0..55: all 56 combinations of weight-3 8-bit vectors
  //    Indices 56..63: 8 cyclic weight-5 8-bit vectors
  // ---------------------------------------------------------------------------
  localparam logic [511:0] HSIAO_H_MAT = {
    // 8 weight-5 columns (indices 63 down to 56)
    8'h7C, 8'h3E, 8'h1F, 8'h8F, 8'hC7, 8'hE3, 8'hF1, 8'hF8,
    // 56 weight-3 columns (indices 55 down to 0)
    8'hE0, 8'hD0, 8'hB0, 8'h70, 8'hC8, 8'hA8, 8'h68, 8'h98,
    8'h58, 8'h38, 8'hC4, 8'hA4, 8'h64, 8'h94, 8'h54, 8'h34,
    8'h8C, 8'h4C, 8'h2C, 8'h1C, 8'hC2, 8'hA2, 8'h62, 8'h92,
    8'h52, 8'h32, 8'h8A, 8'h4A, 8'h2A, 8'h1A, 8'h86, 8'h46,
    8'h26, 8'h16, 8'h0E, 8'hC1, 8'hA1, 8'h61, 8'h91, 8'h51,
    8'h31, 8'h89, 8'h49, 8'h29, 8'h19, 8'h85, 8'h45, 8'h25,
    8'h15, 8'h0D, 8'h83, 8'h43, 8'h23, 8'h13, 8'h0B, 8'h07
  };

  // Explicitly balanced 5-level log2 XOR trees (26 inputs per check bit,
  // proven 100% bit-exact against HSIAO_H_MAT over all 64 data bits).
  function automatic logic [7:0] calc_hsiao_parity(input logic [63:0] d);
    begin
      calc_hsiao_parity[0] = ((((d[0] ^ (d[1] ^ d[2])) ^ (d[3] ^ (d[4] ^ d[5]))) ^ ((d[6] ^ (d[7] ^ d[8])) ^ ((d[9] ^ d[10]) ^ (d[11] ^ d[12])))) ^ (((d[13] ^ (d[14] ^ d[15])) ^ (d[16] ^ (d[17] ^ d[18]))) ^ ((d[19] ^ (d[20] ^ d[57])) ^ ((d[58] ^ d[59]) ^ (d[60] ^ d[61])))));
      calc_hsiao_parity[1] = ((((d[0] ^ (d[1] ^ d[2])) ^ (d[3] ^ (d[4] ^ d[5]))) ^ ((d[21] ^ (d[22] ^ d[23])) ^ ((d[24] ^ d[25]) ^ (d[26] ^ d[27])))) ^ (((d[28] ^ (d[29] ^ d[30])) ^ (d[31] ^ (d[32] ^ d[33]))) ^ ((d[34] ^ (d[35] ^ d[58])) ^ ((d[59] ^ d[60]) ^ (d[61] ^ d[62])))));
      calc_hsiao_parity[2] = ((((d[0] ^ (d[6] ^ d[7])) ^ (d[8] ^ (d[9] ^ d[10]))) ^ ((d[21] ^ (d[22] ^ d[23])) ^ ((d[24] ^ d[25]) ^ (d[36] ^ d[37])))) ^ (((d[38] ^ (d[39] ^ d[40])) ^ (d[41] ^ (d[42] ^ d[43]))) ^ ((d[44] ^ (d[45] ^ d[59])) ^ ((d[60] ^ d[61]) ^ (d[62] ^ d[63])))));
      calc_hsiao_parity[3] = ((((d[1] ^ (d[6] ^ d[11])) ^ (d[12] ^ (d[13] ^ d[14]))) ^ ((d[21] ^ (d[26] ^ d[27])) ^ ((d[28] ^ d[29]) ^ (d[36] ^ d[37])))) ^ (((d[38] ^ (d[39] ^ d[46])) ^ (d[47] ^ (d[48] ^ d[49]))) ^ ((d[50] ^ (d[51] ^ d[56])) ^ ((d[60] ^ d[61]) ^ (d[62] ^ d[63])))));
      calc_hsiao_parity[4] = ((((d[2] ^ (d[7] ^ d[11])) ^ (d[15] ^ (d[16] ^ d[17]))) ^ ((d[22] ^ (d[26] ^ d[30])) ^ ((d[31] ^ d[32]) ^ (d[36] ^ d[40])))) ^ (((d[41] ^ (d[42] ^ d[46])) ^ (d[47] ^ (d[48] ^ d[52]))) ^ ((d[53] ^ (d[54] ^ d[56])) ^ ((d[57] ^ d[61]) ^ (d[62] ^ d[63])))));
      calc_hsiao_parity[5] = ((((d[3] ^ (d[8] ^ d[12])) ^ (d[15] ^ (d[18] ^ d[19]))) ^ ((d[23] ^ (d[27] ^ d[30])) ^ ((d[33] ^ d[34]) ^ (d[37] ^ d[40])))) ^ (((d[43] ^ (d[44] ^ d[46])) ^ (d[49] ^ (d[50] ^ d[52]))) ^ ((d[53] ^ (d[55] ^ d[56])) ^ ((d[57] ^ d[58]) ^ (d[62] ^ d[63])))));
      calc_hsiao_parity[6] = ((((d[4] ^ (d[9] ^ d[13])) ^ (d[16] ^ (d[18] ^ d[20]))) ^ ((d[24] ^ (d[28] ^ d[31])) ^ ((d[33] ^ d[35]) ^ (d[38] ^ d[41])))) ^ (((d[43] ^ (d[45] ^ d[47])) ^ (d[49] ^ (d[51] ^ d[52]))) ^ ((d[54] ^ (d[55] ^ d[56])) ^ ((d[57] ^ d[58]) ^ (d[59] ^ d[63])))));
      calc_hsiao_parity[7] = ((((d[5] ^ (d[10] ^ d[14])) ^ (d[17] ^ (d[19] ^ d[20]))) ^ ((d[25] ^ (d[29] ^ d[32])) ^ ((d[34] ^ d[35]) ^ (d[39] ^ d[42])))) ^ (((d[44] ^ (d[45] ^ d[48])) ^ (d[50] ^ (d[51] ^ d[53]))) ^ ((d[54] ^ (d[55] ^ d[56])) ^ ((d[57] ^ d[58]) ^ (d[59] ^ d[60])))));
    end
  endfunction

  // ---------------------------------------------------------------------------
  // 2. Combinational ECC Encoder: Generate 8 Check Bits from 64-Bit Data
  // ---------------------------------------------------------------------------
  logic [7:0] enc_chk_bits;
  assign enc_chk_bits = calc_hsiao_parity(data_i);
  assign codeword_o   = {enc_chk_bits, data_i};

  // ---------------------------------------------------------------------------
  // 3. Combinational ECC Decoder: Syndrome Calculation & SECDED Classification
  //    By GF(2) linearity: H*(codeword_i ^ err) = H*codeword_i ^ H*err
  // ---------------------------------------------------------------------------
  logic [71:0] rx_codeword;
  logic [63:0] rx_data;
  logic [7:0]  rx_chk;
  logic [7:0]  cw_syndrome;
  logic [7:0]  err_syndrome;
  logic [7:0]  calc_syndrome;
  logic        syn_nonzero;
  logic        syn_odd_parity;

  assign rx_codeword   = codeword_i ^ err_inject_mask_i;
  assign rx_data       = rx_codeword[63:0];
  assign rx_chk        = rx_codeword[71:64];
  assign cw_syndrome   = codeword_i[71:64] ^ calc_hsiao_parity(codeword_i[63:0]);
  assign err_syndrome  = err_inject_mask_i[71:64] ^ calc_hsiao_parity(err_inject_mask_i[63:0]);
  assign calc_syndrome = cw_syndrome ^ err_syndrome;

  assign syndrome_o     = calc_syndrome;
  assign syn_nonzero    = |calc_syndrome;
  assign syn_odd_parity = ^calc_syndrome;

  // Odd parity syndrome => Single-bit error (correctable)
  // Non-zero even parity syndrome => Double-bit error (uncorrectable)
  assign sec_err_o = syn_nonzero & syn_odd_parity;
  assign ded_err_o = syn_nonzero & (~syn_odd_parity);

  // ---------------------------------------------------------------------------
  // 4. Bit-Flipping Data Error Corrector
  // ---------------------------------------------------------------------------
  always_comb begin
    data_o = rx_data;
    if (sec_err_o) begin
      for (int b = 0; b < 64; b++) begin
        if (calc_syndrome == HSIAO_H_MAT[b*8 +: 8]) begin
          data_o[b] = ~rx_data[b];
        end
      end
    end
  end

  wire _unused_rx_chk = &{1'b0, rx_chk};

endmodule : mlu_sram_secded_ecc
