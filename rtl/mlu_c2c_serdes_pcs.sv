// =============================================================================
// File: rtl/mlu_c2c_serdes_pcs.sv
// Project: Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
// Description: Cambricon MLU-Link 512 GB/s Chiplet-to-Chiplet (C2C) &
//              Card-to-Card High-Speed SerDes Physical Coding Sublayer (PCS)
//              with Hardware CRC-16-CCITT (0x1021, init 0xFFFF) Framing and
//              Go-Back-N Link-Layer Replay Buffer (REPLAY_DEPTH=8).
// =============================================================================
`include "mlu_pkg.sv"

module mlu_c2c_serdes_pcs #(
  parameter int unsigned REPLAY_DEPTH = 8,
  parameter bit RX_CAN_STALL = 1'b0
) (
  input  logic         clk,
  input  logic         rst_n,

  // Upstream NoC TX Interface
  input  logic         tx_valid_i,
  output logic         tx_ready_o,
  input  logic [127:0] tx_flit_i,

  // High-Speed C2C SerDes TX Link
  output logic         link_tx_valid_o,
  output logic [127:0] link_tx_flit_o,

  // High-Speed C2C SerDes RX Link & Fault Injection
  input  logic         link_rx_valid_i,
  input  logic [127:0] link_rx_flit_i,
  input  logic         err_inject_crc_i,

  // Downstream NoC RX Interface
  output logic         rx_valid_o,
  output logic [127:0] rx_flit_o,

  // Link-Layer ACK / NACK Handshake Outputs
  output logic         ack_valid_o,
  output logic [4:0]   ack_seq_o,
  output logic         nack_valid_o,
  output logic [4:0]   nack_seq_o,

  // Go-Back-N Replay Trigger Interface (from Remote/Local NACK)
  input  logic         replay_trigger_i,
  input  logic [4:0]   replay_seq_i,

  // Link Reliability & RAS Telemetry Counters
  output logic [31:0]  crc_err_cnt_o,
  output logic [31:0]  retransmit_cnt_o,
  input  logic         rx_ready_i // Used when RX_CAN_STALL is enabled
);

  localparam int unsigned BUF_IDX_W = $clog2(REPLAY_DEPTH);

  // ---------------------------------------------------------------------------
  // 1. Hardware Parallel CRC-16-CCITT (Poly = 0x1021, Init = 0xFFFF) over 112b
  //    Explicit 6-level balanced GF(2) XOR binary trees (cuts 112-stage serial
  //    loop depth by 18x while remaining 100% bit-exact & 0-cycle latency).
  // ---------------------------------------------------------------------------
  function automatic logic [15:0] calc_crc16_ccitt(input logic [111:0] data_in);
    calc_crc16_ccitt[0]  = (((((data_in[0] ^ data_in[4]) ^ (data_in[8] ^ (data_in[11] ^ data_in[12]))) ^ ((data_in[19] ^ (data_in[20] ^ data_in[22])) ^ (data_in[26] ^ (data_in[27] ^ data_in[28])))) ^ (((data_in[32] ^ (data_in[33] ^ data_in[35])) ^ (data_in[42] ^ (data_in[48] ^ data_in[49]))) ^ ((data_in[51] ^ (data_in[52] ^ data_in[55])) ^ (data_in[56] ^ (data_in[58] ^ data_in[63]))))) ^ ((((data_in[64] ^ (data_in[65] ^ data_in[66])) ^ (data_in[67] ^ (data_in[70] ^ data_in[72]))) ^ ((data_in[74] ^ (data_in[75] ^ data_in[77])) ^ (data_in[80] ^ (data_in[81] ^ data_in[82])))) ^ (((data_in[84] ^ (data_in[86] ^ data_in[88])) ^ (data_in[95] ^ (data_in[96] ^ data_in[98]))) ^ ((data_in[104] ^ (data_in[106] ^ data_in[107])) ^ (data_in[108] ^ (data_in[109] ^ data_in[110]))))));
    calc_crc16_ccitt[1]  = (((((1'b1 ^ (data_in[1] ^ data_in[5])) ^ (data_in[9] ^ (data_in[12] ^ data_in[13]))) ^ ((data_in[20] ^ (data_in[21] ^ data_in[23])) ^ (data_in[27] ^ (data_in[28] ^ data_in[29])))) ^ (((data_in[33] ^ (data_in[34] ^ data_in[36])) ^ (data_in[43] ^ (data_in[49] ^ data_in[50]))) ^ ((data_in[52] ^ (data_in[53] ^ data_in[56])) ^ (data_in[57] ^ (data_in[59] ^ data_in[64]))))) ^ ((((data_in[65] ^ (data_in[66] ^ data_in[67])) ^ (data_in[68] ^ (data_in[71] ^ data_in[73]))) ^ ((data_in[75] ^ (data_in[76] ^ data_in[78])) ^ (data_in[81] ^ (data_in[82] ^ data_in[83])))) ^ (((data_in[85] ^ (data_in[87] ^ data_in[89])) ^ (data_in[96] ^ (data_in[97] ^ data_in[99]))) ^ ((data_in[105] ^ (data_in[107] ^ data_in[108])) ^ (data_in[109] ^ (data_in[110] ^ data_in[111]))))));
    calc_crc16_ccitt[2]  = (((((data_in[2] ^ data_in[6]) ^ (data_in[10] ^ (data_in[13] ^ data_in[14]))) ^ ((data_in[21] ^ (data_in[22] ^ data_in[24])) ^ (data_in[28] ^ (data_in[29] ^ data_in[30])))) ^ (((data_in[34] ^ (data_in[35] ^ data_in[37])) ^ (data_in[44] ^ (data_in[50] ^ data_in[51]))) ^ ((data_in[53] ^ (data_in[54] ^ data_in[57])) ^ (data_in[58] ^ (data_in[60] ^ data_in[65]))))) ^ ((((data_in[66] ^ data_in[67]) ^ (data_in[68] ^ (data_in[69] ^ data_in[72]))) ^ ((data_in[74] ^ (data_in[76] ^ data_in[77])) ^ (data_in[79] ^ (data_in[82] ^ data_in[83])))) ^ (((data_in[84] ^ (data_in[86] ^ data_in[88])) ^ (data_in[90] ^ (data_in[97] ^ data_in[98]))) ^ ((data_in[100] ^ (data_in[106] ^ data_in[108])) ^ (data_in[109] ^ (data_in[110] ^ data_in[111]))))));
    calc_crc16_ccitt[3]  = (((((1'b1 ^ data_in[3]) ^ (data_in[7] ^ (data_in[11] ^ data_in[14]))) ^ ((data_in[15] ^ (data_in[22] ^ data_in[23])) ^ (data_in[25] ^ (data_in[29] ^ data_in[30])))) ^ (((data_in[31] ^ (data_in[35] ^ data_in[36])) ^ (data_in[38] ^ (data_in[45] ^ data_in[51]))) ^ ((data_in[52] ^ (data_in[54] ^ data_in[55])) ^ (data_in[58] ^ (data_in[59] ^ data_in[61]))))) ^ ((((data_in[66] ^ data_in[67]) ^ (data_in[68] ^ (data_in[69] ^ data_in[70]))) ^ ((data_in[73] ^ (data_in[75] ^ data_in[77])) ^ (data_in[78] ^ (data_in[80] ^ data_in[83])))) ^ (((data_in[84] ^ (data_in[85] ^ data_in[87])) ^ (data_in[89] ^ (data_in[91] ^ data_in[98]))) ^ ((data_in[99] ^ (data_in[101] ^ data_in[107])) ^ (data_in[109] ^ (data_in[110] ^ data_in[111]))))));
    calc_crc16_ccitt[4]  = (((((data_in[4] ^ data_in[8]) ^ (data_in[12] ^ (data_in[15] ^ data_in[16]))) ^ ((data_in[23] ^ (data_in[24] ^ data_in[26])) ^ (data_in[30] ^ (data_in[31] ^ data_in[32])))) ^ (((data_in[36] ^ data_in[37]) ^ (data_in[39] ^ (data_in[46] ^ data_in[52]))) ^ ((data_in[53] ^ (data_in[55] ^ data_in[56])) ^ (data_in[59] ^ (data_in[60] ^ data_in[62]))))) ^ ((((data_in[67] ^ data_in[68]) ^ (data_in[69] ^ (data_in[70] ^ data_in[71]))) ^ ((data_in[74] ^ (data_in[76] ^ data_in[78])) ^ (data_in[79] ^ (data_in[81] ^ data_in[84])))) ^ (((data_in[85] ^ data_in[86]) ^ (data_in[88] ^ (data_in[90] ^ data_in[92]))) ^ ((data_in[99] ^ (data_in[100] ^ data_in[102])) ^ (data_in[108] ^ (data_in[110] ^ data_in[111]))))));
    calc_crc16_ccitt[5]  = ((((((1'b1 ^ data_in[0]) ^ (data_in[4] ^ data_in[5])) ^ ((data_in[8] ^ data_in[9]) ^ (data_in[11] ^ data_in[12]))) ^ (((data_in[13] ^ data_in[16]) ^ (data_in[17] ^ data_in[19])) ^ ((data_in[20] ^ data_in[22]) ^ (data_in[24] ^ data_in[25])))) ^ ((((data_in[26] ^ data_in[28]) ^ (data_in[31] ^ data_in[35])) ^ ((data_in[37] ^ data_in[38]) ^ (data_in[40] ^ data_in[42]))) ^ (((data_in[47] ^ data_in[48]) ^ (data_in[49] ^ data_in[51])) ^ ((data_in[52] ^ data_in[53]) ^ (data_in[54] ^ data_in[55]))))) ^ (((((data_in[57] ^ data_in[58]) ^ (data_in[60] ^ data_in[61])) ^ ((data_in[64] ^ data_in[65]) ^ (data_in[66] ^ data_in[67]))) ^ (((data_in[68] ^ data_in[69]) ^ (data_in[71] ^ data_in[74])) ^ ((data_in[79] ^ data_in[81]) ^ (data_in[84] ^ data_in[85])))) ^ ((((data_in[87] ^ data_in[88]) ^ (data_in[89] ^ data_in[91])) ^ ((data_in[93] ^ data_in[95]) ^ (data_in[96] ^ data_in[98]))) ^ (((data_in[100] ^ data_in[101]) ^ (data_in[103] ^ data_in[104])) ^ ((data_in[106] ^ data_in[107]) ^ (data_in[108] ^ (data_in[110] ^ data_in[111])))))));
    calc_crc16_ccitt[6]  = ((((((1'b1 ^ data_in[1]) ^ (data_in[5] ^ data_in[6])) ^ ((data_in[9] ^ data_in[10]) ^ (data_in[12] ^ data_in[13]))) ^ (((data_in[14] ^ data_in[17]) ^ (data_in[18] ^ data_in[20])) ^ ((data_in[21] ^ data_in[23]) ^ (data_in[25] ^ data_in[26])))) ^ ((((data_in[27] ^ data_in[29]) ^ (data_in[32] ^ data_in[36])) ^ ((data_in[38] ^ data_in[39]) ^ (data_in[41] ^ data_in[43]))) ^ (((data_in[48] ^ data_in[49]) ^ (data_in[50] ^ data_in[52])) ^ ((data_in[53] ^ data_in[54]) ^ (data_in[55] ^ data_in[56]))))) ^ (((((data_in[58] ^ data_in[59]) ^ (data_in[61] ^ data_in[62])) ^ ((data_in[65] ^ data_in[66]) ^ (data_in[67] ^ data_in[68]))) ^ (((data_in[69] ^ data_in[70]) ^ (data_in[72] ^ data_in[75])) ^ ((data_in[80] ^ data_in[82]) ^ (data_in[85] ^ data_in[86])))) ^ ((((data_in[88] ^ data_in[89]) ^ (data_in[90] ^ data_in[92])) ^ ((data_in[94] ^ data_in[96]) ^ (data_in[97] ^ data_in[99]))) ^ (((data_in[101] ^ data_in[102]) ^ (data_in[104] ^ data_in[105])) ^ ((data_in[107] ^ data_in[108]) ^ (data_in[109] ^ data_in[111]))))));
    calc_crc16_ccitt[7]  = (((((data_in[2] ^ (data_in[6] ^ data_in[7])) ^ ((data_in[10] ^ data_in[11]) ^ (data_in[13] ^ data_in[14]))) ^ (((data_in[15] ^ data_in[18]) ^ (data_in[19] ^ data_in[21])) ^ ((data_in[22] ^ data_in[24]) ^ (data_in[26] ^ data_in[27])))) ^ ((((data_in[28] ^ data_in[30]) ^ (data_in[33] ^ data_in[37])) ^ ((data_in[39] ^ data_in[40]) ^ (data_in[42] ^ data_in[44]))) ^ (((data_in[49] ^ data_in[50]) ^ (data_in[51] ^ data_in[53])) ^ ((data_in[54] ^ data_in[55]) ^ (data_in[56] ^ data_in[57]))))) ^ ((((data_in[59] ^ (data_in[60] ^ data_in[62])) ^ ((data_in[63] ^ data_in[66]) ^ (data_in[67] ^ data_in[68]))) ^ (((data_in[69] ^ data_in[70]) ^ (data_in[71] ^ data_in[73])) ^ ((data_in[76] ^ data_in[81]) ^ (data_in[83] ^ data_in[86])))) ^ ((((data_in[87] ^ data_in[89]) ^ (data_in[90] ^ data_in[91])) ^ ((data_in[93] ^ data_in[95]) ^ (data_in[97] ^ data_in[98]))) ^ (((data_in[100] ^ data_in[102]) ^ (data_in[103] ^ data_in[105])) ^ ((data_in[106] ^ data_in[108]) ^ (data_in[109] ^ data_in[110]))))));
    calc_crc16_ccitt[8]  = (((((1'b1 ^ (data_in[3] ^ data_in[7])) ^ ((data_in[8] ^ data_in[11]) ^ (data_in[12] ^ data_in[14]))) ^ (((data_in[15] ^ data_in[16]) ^ (data_in[19] ^ data_in[20])) ^ ((data_in[22] ^ data_in[23]) ^ (data_in[25] ^ data_in[27])))) ^ ((((data_in[28] ^ data_in[29]) ^ (data_in[31] ^ data_in[34])) ^ ((data_in[38] ^ data_in[40]) ^ (data_in[41] ^ data_in[43]))) ^ (((data_in[45] ^ data_in[50]) ^ (data_in[51] ^ data_in[52])) ^ ((data_in[54] ^ data_in[55]) ^ (data_in[56] ^ data_in[57]))))) ^ (((((data_in[58] ^ data_in[60]) ^ (data_in[61] ^ data_in[63])) ^ ((data_in[64] ^ data_in[67]) ^ (data_in[68] ^ data_in[69]))) ^ (((data_in[70] ^ data_in[71]) ^ (data_in[72] ^ data_in[74])) ^ ((data_in[77] ^ data_in[82]) ^ (data_in[84] ^ data_in[87])))) ^ ((((data_in[88] ^ data_in[90]) ^ (data_in[91] ^ data_in[92])) ^ ((data_in[94] ^ data_in[96]) ^ (data_in[98] ^ data_in[99]))) ^ (((data_in[101] ^ data_in[103]) ^ (data_in[104] ^ data_in[106])) ^ ((data_in[107] ^ data_in[109]) ^ (data_in[110] ^ data_in[111]))))));
    calc_crc16_ccitt[9]  = (((((data_in[4] ^ (data_in[8] ^ data_in[9])) ^ ((data_in[12] ^ data_in[13]) ^ (data_in[15] ^ data_in[16]))) ^ (((data_in[17] ^ data_in[20]) ^ (data_in[21] ^ data_in[23])) ^ ((data_in[24] ^ data_in[26]) ^ (data_in[28] ^ data_in[29])))) ^ (((data_in[30] ^ (data_in[32] ^ data_in[35])) ^ ((data_in[39] ^ data_in[41]) ^ (data_in[42] ^ data_in[44]))) ^ (((data_in[46] ^ data_in[51]) ^ (data_in[52] ^ data_in[53])) ^ ((data_in[55] ^ data_in[56]) ^ (data_in[57] ^ data_in[58]))))) ^ ((((data_in[59] ^ (data_in[61] ^ data_in[62])) ^ ((data_in[64] ^ data_in[65]) ^ (data_in[68] ^ data_in[69]))) ^ (((data_in[70] ^ data_in[71]) ^ (data_in[72] ^ data_in[73])) ^ ((data_in[75] ^ data_in[78]) ^ (data_in[83] ^ data_in[85])))) ^ ((((data_in[88] ^ data_in[89]) ^ (data_in[91] ^ data_in[92])) ^ ((data_in[93] ^ data_in[95]) ^ (data_in[97] ^ data_in[99]))) ^ (((data_in[100] ^ data_in[102]) ^ (data_in[104] ^ data_in[105])) ^ ((data_in[107] ^ data_in[108]) ^ (data_in[110] ^ data_in[111]))))));
    calc_crc16_ccitt[10] = (((((data_in[5] ^ (data_in[9] ^ data_in[10])) ^ ((data_in[13] ^ data_in[14]) ^ (data_in[16] ^ data_in[17]))) ^ (((data_in[18] ^ data_in[21]) ^ (data_in[22] ^ data_in[24])) ^ ((data_in[25] ^ data_in[27]) ^ (data_in[29] ^ data_in[30])))) ^ (((data_in[31] ^ (data_in[33] ^ data_in[36])) ^ ((data_in[40] ^ data_in[42]) ^ (data_in[43] ^ data_in[45]))) ^ (((data_in[47] ^ data_in[52]) ^ (data_in[53] ^ data_in[54])) ^ ((data_in[56] ^ data_in[57]) ^ (data_in[58] ^ data_in[59]))))) ^ ((((data_in[60] ^ (data_in[62] ^ data_in[63])) ^ ((data_in[65] ^ data_in[66]) ^ (data_in[69] ^ data_in[70]))) ^ (((data_in[71] ^ data_in[72]) ^ (data_in[73] ^ data_in[74])) ^ ((data_in[76] ^ data_in[79]) ^ (data_in[84] ^ data_in[86])))) ^ (((data_in[89] ^ (data_in[90] ^ data_in[92])) ^ ((data_in[93] ^ data_in[94]) ^ (data_in[96] ^ data_in[98]))) ^ (((data_in[100] ^ data_in[101]) ^ (data_in[103] ^ data_in[105])) ^ ((data_in[106] ^ data_in[108]) ^ (data_in[109] ^ data_in[111]))))));
    calc_crc16_ccitt[11] = (((((1'b1 ^ (data_in[6] ^ data_in[10])) ^ ((data_in[11] ^ data_in[14]) ^ (data_in[15] ^ data_in[17]))) ^ (((data_in[18] ^ data_in[19]) ^ (data_in[22] ^ data_in[23])) ^ ((data_in[25] ^ data_in[26]) ^ (data_in[28] ^ data_in[30])))) ^ (((data_in[31] ^ (data_in[32] ^ data_in[34])) ^ ((data_in[37] ^ data_in[41]) ^ (data_in[43] ^ data_in[44]))) ^ (((data_in[46] ^ data_in[48]) ^ (data_in[53] ^ data_in[54])) ^ ((data_in[55] ^ data_in[57]) ^ (data_in[58] ^ data_in[59]))))) ^ ((((data_in[60] ^ (data_in[61] ^ data_in[63])) ^ ((data_in[64] ^ data_in[66]) ^ (data_in[67] ^ data_in[70]))) ^ (((data_in[71] ^ data_in[72]) ^ (data_in[73] ^ data_in[74])) ^ ((data_in[75] ^ data_in[77]) ^ (data_in[80] ^ data_in[85])))) ^ (((data_in[87] ^ (data_in[90] ^ data_in[91])) ^ ((data_in[93] ^ data_in[94]) ^ (data_in[95] ^ data_in[97]))) ^ (((data_in[99] ^ data_in[101]) ^ (data_in[102] ^ data_in[104])) ^ ((data_in[106] ^ data_in[107]) ^ (data_in[109] ^ data_in[110]))))));
    calc_crc16_ccitt[12] = (((((data_in[0] ^ (data_in[4] ^ data_in[7])) ^ (data_in[8] ^ (data_in[15] ^ data_in[16]))) ^ ((data_in[18] ^ (data_in[22] ^ data_in[23])) ^ (data_in[24] ^ (data_in[28] ^ data_in[29])))) ^ (((data_in[31] ^ (data_in[38] ^ data_in[44])) ^ (data_in[45] ^ (data_in[47] ^ data_in[48]))) ^ ((data_in[51] ^ (data_in[52] ^ data_in[54])) ^ (data_in[59] ^ (data_in[60] ^ data_in[61]))))) ^ ((((data_in[62] ^ (data_in[63] ^ data_in[66])) ^ (data_in[68] ^ (data_in[70] ^ data_in[71]))) ^ ((data_in[73] ^ (data_in[76] ^ data_in[77])) ^ (data_in[78] ^ (data_in[80] ^ data_in[82])))) ^ (((data_in[84] ^ (data_in[91] ^ data_in[92])) ^ (data_in[94] ^ (data_in[100] ^ data_in[102]))) ^ ((data_in[103] ^ (data_in[104] ^ data_in[105])) ^ (data_in[106] ^ (data_in[109] ^ data_in[111]))))));
    calc_crc16_ccitt[13] = (((((1'b1 ^ (data_in[1] ^ data_in[5])) ^ (data_in[8] ^ (data_in[9] ^ data_in[16]))) ^ ((data_in[17] ^ (data_in[19] ^ data_in[23])) ^ (data_in[24] ^ (data_in[25] ^ data_in[29])))) ^ (((data_in[30] ^ (data_in[32] ^ data_in[39])) ^ (data_in[45] ^ (data_in[46] ^ data_in[48]))) ^ ((data_in[49] ^ (data_in[52] ^ data_in[53])) ^ (data_in[55] ^ (data_in[60] ^ data_in[61]))))) ^ ((((data_in[62] ^ (data_in[63] ^ data_in[64])) ^ (data_in[67] ^ (data_in[69] ^ data_in[71]))) ^ ((data_in[72] ^ (data_in[74] ^ data_in[77])) ^ (data_in[78] ^ (data_in[79] ^ data_in[81])))) ^ (((data_in[83] ^ (data_in[85] ^ data_in[92])) ^ (data_in[93] ^ (data_in[95] ^ data_in[101]))) ^ ((data_in[103] ^ (data_in[104] ^ data_in[105])) ^ (data_in[106] ^ (data_in[107] ^ data_in[110]))))));
    calc_crc16_ccitt[14] = (((((data_in[2] ^ data_in[6]) ^ (data_in[9] ^ (data_in[10] ^ data_in[17]))) ^ ((data_in[18] ^ (data_in[20] ^ data_in[24])) ^ (data_in[25] ^ (data_in[26] ^ data_in[30])))) ^ (((data_in[31] ^ (data_in[33] ^ data_in[40])) ^ (data_in[46] ^ (data_in[47] ^ data_in[49]))) ^ ((data_in[50] ^ (data_in[53] ^ data_in[54])) ^ (data_in[56] ^ (data_in[61] ^ data_in[62]))))) ^ ((((data_in[63] ^ (data_in[64] ^ data_in[65])) ^ (data_in[68] ^ (data_in[70] ^ data_in[72]))) ^ ((data_in[73] ^ (data_in[75] ^ data_in[78])) ^ (data_in[79] ^ (data_in[80] ^ data_in[82])))) ^ (((data_in[84] ^ (data_in[86] ^ data_in[93])) ^ (data_in[94] ^ (data_in[96] ^ data_in[102]))) ^ ((data_in[104] ^ (data_in[105] ^ data_in[106])) ^ (data_in[107] ^ (data_in[108] ^ data_in[111]))))));
    calc_crc16_ccitt[15] = (((((1'b1 ^ data_in[3]) ^ (data_in[7] ^ (data_in[10] ^ data_in[11]))) ^ ((data_in[18] ^ (data_in[19] ^ data_in[21])) ^ (data_in[25] ^ (data_in[26] ^ data_in[27])))) ^ (((data_in[31] ^ (data_in[32] ^ data_in[34])) ^ (data_in[41] ^ (data_in[47] ^ data_in[48]))) ^ ((data_in[50] ^ (data_in[51] ^ data_in[54])) ^ (data_in[55] ^ (data_in[57] ^ data_in[62]))))) ^ ((((data_in[63] ^ (data_in[64] ^ data_in[65])) ^ (data_in[66] ^ (data_in[69] ^ data_in[71]))) ^ ((data_in[73] ^ (data_in[74] ^ data_in[76])) ^ (data_in[79] ^ (data_in[80] ^ data_in[81])))) ^ (((data_in[83] ^ (data_in[85] ^ data_in[87])) ^ (data_in[94] ^ (data_in[95] ^ data_in[97]))) ^ ((data_in[103] ^ (data_in[105] ^ data_in[106])) ^ (data_in[107] ^ (data_in[108] ^ data_in[109]))))));
  endfunction

  // ---------------------------------------------------------------------------
  // 2. TX Sequence State & 8-Entry Go-Back-N Replay Buffer
  // ---------------------------------------------------------------------------
  logic [4:0]             tx_seq_q;
  logic                   replay_active_q;
  logic [4:0]             replay_curr_seq_q;
  logic [127:0]           replay_buf_q [0:REPLAY_DEPTH-1];

  mlu_pkg::mlu_noc_flit_t tx_flit_formed;
  logic [15:0]            tx_crc16;
  logic [BUF_IDX_W-1:0]   tx_buf_wr_idx;
  logic [BUF_IDX_W-1:0]   replay_rd_idx;

  // The five-bit sequence must uniquely identify every resident entry.
  // Do not gate ready with NACK: OAM feeds the RX result back in this cycle.
  if (REPLAY_DEPTH < 2 || REPLAY_DEPTH > 16 ||
      (REPLAY_DEPTH & (REPLAY_DEPTH-1)) != 0) begin : g_bad_depth
    initial $fatal(1, "REPLAY_DEPTH must be 2, 4, 8 or 16");
  end
  logic [BUF_IDX_W:0] resident_q;
  logic [4:0] age;
  logic accept_new, replay_hit, save_oldest, saved_q;
  logic [127:0] oldest_q;
  assign tx_ready_o    = !replay_active_q;
  assign accept_new    = tx_valid_i && tx_ready_o;
  assign age           = tx_seq_q - replay_seq_i;
  // Age zero is legal only on immediate feedback for a new transfer.
  assign replay_hit    = replay_trigger_i &&
                         ((age == 0) ? accept_new : (age <= 5'(resident_q)));
  assign save_oldest   = replay_hit && accept_new && (age == 5'(REPLAY_DEPTH));
  assign tx_buf_wr_idx = tx_seq_q[BUF_IDX_W-1:0];
  assign replay_rd_idx = replay_curr_seq_q[BUF_IDX_W-1:0];

  always_comb begin
    tx_flit_formed              = tx_flit_i;
    tx_flit_formed.pkt_seq      = tx_seq_q;
    tx_crc16                    = calc_crc16_ccitt({tx_flit_formed[127:112], tx_flit_formed[95:0]});
    tx_flit_formed.crc16_or_cmd = tx_crc16;

    if (replay_active_q) begin
      link_tx_valid_o = 1'b1;
      link_tx_flit_o  = saved_q ? oldest_q : replay_buf_q[replay_rd_idx];
    end else if (tx_valid_i && tx_ready_o) begin
      link_tx_valid_o = 1'b1;
      link_tx_flit_o  = tx_flit_formed;
    end else begin
      link_tx_valid_o = 1'b0;
      link_tx_flit_o  = '0;
    end
  end

  // ---------------------------------------------------------------------------
  // 3. RX Framing, CRC-16-CCITT Verification & Sequence Continuity Check
  // ---------------------------------------------------------------------------
  logic [4:0]             rx_exp_seq_q;
  logic [127:0]           rx_flit_corrupted;
  mlu_pkg::mlu_noc_flit_t rx_flit_s;
  logic [15:0]            rx_calc_crc16;
  logic                   rx_crc_ok;
  logic                   rx_seq_ok;

  always_comb begin
    // Optional transient bit-flip error injection on bit 0 of received flit
    rx_flit_corrupted = link_rx_flit_i ^ {127'd0, err_inject_crc_i};
    rx_flit_s         = rx_flit_corrupted;
    rx_calc_crc16     = calc_crc16_ccitt({rx_flit_corrupted[127:112], rx_flit_corrupted[95:0]});
    rx_crc_ok         = (rx_calc_crc16 == rx_flit_s.crc16_or_cmd);
    rx_seq_ok         = (rx_flit_s.pkt_seq == rx_exp_seq_q);

  end

  // Present the validated flit independently of downstream ready. The peer
  // retries the current sequence if it cannot enter the router this cycle.
  assign rx_valid_o   = link_rx_valid_i && rx_crc_ok && rx_seq_ok;
  assign rx_flit_o    = rx_valid_o ? rx_flit_s : '0;
  assign ack_valid_o  = rx_valid_o && (!RX_CAN_STALL || rx_ready_i);
  assign nack_valid_o = link_rx_valid_i && !ack_valid_o;
  assign ack_seq_o    = rx_exp_seq_q;
  assign nack_seq_o   = rx_exp_seq_q;

  // ---------------------------------------------------------------------------
  // 4. Sequential State: Replay Buffer, Go-Back-N FSM & Telemetry Counters
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      resident_q        <= '0;
      saved_q           <= 1'b0;
      tx_seq_q          <= 5'd0;
      replay_active_q   <= 1'b0;
      replay_curr_seq_q <= 5'd0;
      rx_exp_seq_q      <= 5'd0;
      crc_err_cnt_o     <= 32'd0;
      retransmit_cnt_o  <= 32'd0;
      for (int i = 0; i < REPLAY_DEPTH; i++) begin
        replay_buf_q[i] <= '0;
      end
    end else begin
      // Normal TX Storage into Circular Replay Buffer
      // Capture the oldest flit before a simultaneous ring overwrite.
      // Only the first replay cycle needs this bypass.
      saved_q <= save_oldest;
      if (save_oldest) oldest_q <= replay_buf_q[tx_buf_wr_idx];
      if (accept_new) begin
        if (resident_q < (BUF_IDX_W+1)'(REPLAY_DEPTH))
          resident_q <= resident_q + 1'b1;
        replay_buf_q[tx_buf_wr_idx] <= tx_flit_formed;
        tx_seq_q                    <= tx_seq_q + 5'd1;
      end

      // Go-Back-N Replay State Machine
      if (replay_active_q) begin
        retransmit_cnt_o <= retransmit_cnt_o + 32'd1;
        if (replay_hit) begin
          replay_curr_seq_q <= replay_seq_i;
        end else if ((replay_curr_seq_q + 5'd1) == tx_seq_q) begin
          replay_active_q <= 1'b0;
        end else begin
          replay_curr_seq_q <= replay_curr_seq_q + 5'd1;
        end
      end else if (replay_hit) begin
        replay_active_q   <= 1'b1;
        replay_curr_seq_q <= replay_seq_i;
      end

      // RX Expected Sequence & Error Counter Updates
      if (link_rx_valid_i) begin
        if (ack_valid_o) begin
          rx_exp_seq_q <= rx_exp_seq_q + 5'd1;
        end else if (!rx_crc_ok || !rx_seq_ok) begin
          crc_err_cnt_o <= crc_err_cnt_o + 32'd1;
        end
      end
    end
  end

endmodule : mlu_c2c_serdes_pcs
