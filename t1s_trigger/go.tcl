# Build the 10BASE-T1S trigger monitor for the Basys 3 (non-project flow,
# like bml1/*). Run with ./go.sh or: ../ci/vivado.sh -mode batch -source go.tcl
set design_name top
set device xc7a35tcpg236-1
set_part $device

source top_rtl_list.tcl

read_xdc ./constraints/${design_name}_timing.xdc
# From the environment: VMODE picks the VGA mode (see rtl/vga_pkg.vhd; default 1080p), and
# SC_RING_AW the depth of the bus view's recording, 2**n columns (rtl/vga_scope.vhd; default 12)
set generics {}
if {[info exists ::env(VMODE)]}      { lappend generics -generic G_VMODE=$::env(VMODE) }
if {[info exists ::env(SC_RING_AW)]} { lappend generics -generic G_SC_RING_AW=$::env(SC_RING_AW) }
synth_design -top $design_name -part $device {*}$generics
read_xdc ./constraints/${design_name}_physical.xdc
opt_design
place_design
route_design
# Now and then the router leaves a few tens of ps of hold violation (a block RAM address pin
# next to its register, on the 148.5 MHz pixel clock). Fix what is left and route again.
if {[get_property SLACK [get_timing_paths -hold]] < 0} {
    puts "hold violations after routing: fixing"
    phys_opt_design -hold_fix
    route_design
}
write_checkpoint -force routed_design

set rep_dir ./reports
file mkdir $rep_dir
check_timing             -file $rep_dir/post_route_timing_check.rpt
report_timing_summary    -file $rep_dir/post_route_timing_summary.rpt
report_clock_utilization -file $rep_dir/post_route_clock_util.rpt
report_utilization       -file $rep_dir/post_route_util.rpt
report_io                -file $rep_dir/post_route_io.rpt

write_bitstream -force -bin_file ${design_name}.bit

# Skip board programming when running under CI (no hardware attached)
if {![info exists ::env(CI)]} {
    source program.tcl
}
exit
