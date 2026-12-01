# LAT_PROBE=1: runs before opt_design. Connects the probe's taps to nets
# inside the AXI PCIe bridge (pins of the PCIE_2_1 primitive and the bridge's
# AXI master port), which have no pin in the block design.
set pcie [get_cells -hier -filter {REF_NAME == PCIE_2_1}]
set lp   [lindex [get_cells -quiet -hier -filter {REF_NAME == lat_probe || ORIG_REF_NAME == lat_probe}] 0]
if {$lp eq ""} { set lp [get_cells -quiet -hier -filter {NAME =~ */lat_probe_0}] }
set br   [get_cells -hier -filter {NAME =~ */axi_pcie_0}]
if {[llength $pcie] != 1 || [llength $lp] != 1 || [llength $br] != 1} {
    error "lat_probe_eco: found PCIE_2_1 '$pcie', probe '$lp', bridge '$br'"
}
proc lp_tap {probe_pin src_pin} {
    set pin [get_pins $probe_pin]
    set net [get_nets -of_objects [get_pins $src_pin]]
    if {$pin eq "" || $net eq ""} { error "lat_probe_eco: $probe_pin <- $src_pin: not found" }
    set old [get_nets -quiet -of_objects $pin]
    if {$old ne ""} { disconnect_net -net $old -objects $pin }
    connect_net -hier -net $net -objects $pin
}
for {set i 0} {$i < 16} {incr i} {
    lp_tap $lp/pipe_rx_data[$i] $pcie/PIPERX0DATA[$i]
    lp_tap $lp/pipe_tx_data[$i] $pcie/PIPETX0DATA[$i]
}
for {set i 0} {$i < 2} {incr i} {
    lp_tap $lp/pipe_rx_k[$i] $pcie/PIPERX0CHARISK[$i]
    lp_tap $lp/pipe_tx_k[$i] $pcie/PIPETX0CHARISK[$i]
}
lp_tap $lp/pipe_rx_idle $pcie/PIPERX0ELECIDLE
lp_tap $lp/pipe_tx_idle $pcie/PIPETX0ELECIDLE
foreach {p s} {trn_rsof TRNRSOF trn_rsrc_rdy TRNRSRCRDY trn_rdst_rdy TRNRDSTRDY
               trn_tsof TRNTSOF trn_tsrc_rdy TRNTSRCRDY trn_tdst_rdy TRNTDSTRDY} {
    lp_tap $lp/$p $pcie/$s
}
foreach {p s} {m_arvalid m_axi_arvalid m_arready m_axi_arready m_rvalid m_axi_rvalid m_rready m_axi_rready} {
    lp_tap $lp/$p $br/$s
}
# the PIPE clock: the same net as the AXI clock at 2.5 GT/s, twice as fast at 5
lp_tap $lp/clk $pcie/PIPECLK
puts "lat_probe_eco: taps connected, probe clock [get_clocks -quiet -of_objects [get_pins $lp/clk]]"
