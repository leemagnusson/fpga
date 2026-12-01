# LAT_PROBE=1: the latency probe into the block design (see lat_probe.v).
# Sourced by go.tcl after bd.tcl; the tap inputs stay open here.
set lp [create_bd_cell -type module -reference lat_probe lat_probe_0]
connect_bd_net [get_bd_pins axi_pcie_0/axi_aclk_out] [get_bd_pins $lp/clk]
connect_bd_net [get_bd_pins misc_regs_0/probe_arm]  [get_bd_pins $lp/arm_tgl]
connect_bd_net [get_bd_pins $lp/done] [get_bd_pins misc_regs_0/probe_done]
connect_bd_net [get_bd_pins $lp/data] [get_bd_pins misc_regs_0/probe_data]
validate_bd_design
save_bd_design
