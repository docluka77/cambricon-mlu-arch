set design $::env(BLOCK)
set speed $::env(SPEED)
array set name {after link_slice before link_slice ack mlu_oam_recovery implicit mlu_oam_recovery}
set std(ss) $::env(CORNERS)/sg13g2_stdcell_slow*
set std(tt) $::env(VIEWS)/sg13g2_stdcell_typ*
set std(ff) $::env(CORNERS)/sg13g2_stdcell_fast*
read_liberty [glob $std($speed).lib]
read_verilog $design.v
link_design $name($design)
create_clock -name core -period 20 [get_ports clk]
set_input_delay 0 -clock core [all_inputs -no_clock]
set_output_delay 0 -clock core [all_outputs]
set_input_transition 0.1 [all_inputs -no_clock]
set_load 0.005 [all_outputs]
report_checks -path_delay max -digits 4
report_checks -path_delay min -digits 4
report_worst_slack -max -digits 4
report_worst_slack -min -digits 4
puts STA_DONE
