module tb_chip_mpu_pin;
  import uvm_pkg::*; import chip_mem_tests::*;
  bit clk; always #5 clk=~clk;
  mlu_chip_top_if v(clk);
  mlu_chip_top_dut_wrap #(.INJECT_MPU_SRAM(1)) dut(v);
  initial begin uvm_config_db#(virtual mlu_chip_top_if)::set(null,"*","vif",v); run_test(); end
endmodule
