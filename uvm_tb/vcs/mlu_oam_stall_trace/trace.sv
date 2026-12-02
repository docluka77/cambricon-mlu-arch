`timescale 1ns/1ps
// Passive monitor. Capture signals at the same sampling edge as the routers.
module node_transfer_trace(input logic clk,rst_n,
  input logic [3:0] tx_valid,tx_ready,rx_valid,rx_ready,
  input logic [3:0][127:0] tx_data,rx_data,
  input logic [3:0][4:0] port_valid,port_ready,
  input logic [3:0][4:0][127:0] port_data);
  int cycle;
  always @(posedge clk) if(!rst_n) cycle<=0; else begin
    cycle<=cycle+1;
    for(int c=0;c<4;c++) begin
      if(tx_valid[c] && tx_ready[c])
        $display("INGRESS cycle=%0d chip=%0d payload=%016h",cycle,c,tx_data[c][63:0]);
      if(rx_valid[c] && rx_ready[c])
        $display("EGRESS cycle=%0d chip=%0d payload=%016h",cycle,c,rx_data[c][63:0]);
      for(int p=1;p<5;p++) if(port_valid[c][p] && !port_ready[c][p])
        $display("BLOCKED_HOP cycle=%0d chip=%0d port=%0d payload=%016h",cycle,c,p,port_data[c][p][63:0]);
    end
  end
endmodule
bind mlu_4chip_oam_node node_transfer_trace observer(.clk(clk_i),.rst_n(rst_ni),
  .tx_valid(chip_tx_valid_i),.tx_ready(chip_tx_ready_o),.rx_valid(chip_rx_valid_o),.rx_ready(chip_rx_ready_i),
  .tx_data(chip_tx_flit_i),.rx_data(chip_rx_flit_o),.port_valid(rtr_in_valid),.port_ready(rtr_in_ready),.port_data(rtr_in_flit));
