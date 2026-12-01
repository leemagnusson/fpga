# Build the LiteFury CAN FD card bitstream (project mode, scripted).
#
#   vivado -mode batch -source go.tcl          # or ./go.sh, or ../ci/vivado.sh ...
#
# Environment overrides:
#   CTU_CAN_FD_SRC  path to the CTU CAN FD core's src/ directory
#                   (default: ../third_party/CTU-CAN-FD/src, a git submodule)
#   PCI_VENDOR_ID / PCI_DEVICE_ID   PCI IDs (default 0x1760 / 0xFF00, the IDs the
#                   mainline ctucanfd_pci driver binds to; see README.md)
#   VIVADO_JOBS     parallel jobs for synthesis/implementation (default 4)
#   AXI_DATA_WIDTH  PCIe bridge AXI width, 64 or 128 (default 128)
#   PCIE_GEN        1 or 2: link speed, 2.5 or 5 GT/s (default 1 on the LiteFury,
#                   2 on artix_m2, where it takes 1 us off every register read)
#   PCIE_LANES      1, 2 or 4: lanes in the link (default 4 on the LiteFury, 1 on
#                   artix_m2). The transceivers of the others are left out, which
#                   saves power: about 15 C on the artix_m2 card, see README
#   CAN_CORES       number of CAN cores, 1 to 4 (artix_m2 only; default 4, one per
#                   transceiver; transceivers without a core are held idle)
#   BOARD           litefury (default) or artix_m2: the ../artix_m2_canfd card,
#                   XC7A50T-2CSG325I, constraints generated from its board file
#                   by ../artix_m2_canfd/gen/xdc.py
#   BD_POST_TCL     Tcl file sourced after bd.tcl (experiments)
#   DEBUG_ILA       if set, add the free-licence ILA described in bd.tcl
#   LAT_PROBE       if set, add rtl/debug/lat_probe.v, which times a register
#                   read at six points inside the FPGA (read out with
#                   sw/lat_probe.py; no JTAG needed)
#   CI              if set, skip programming the board at the end
#
# Outputs, named like the other projects in this repo so CI treats them alike:
#   top.bit, top.bin, reports/
# and for artix_m2 golden.bit, golden.bin: the bootloader image for flash
# address 0 (top.bin is then the application image for 0x400000)

set design_name top
set here [file dirname [file normalize [info script]]]
set repo [file normalize $here/..]
source $here/fix_banners.tcl

proc env_or {name default} {
    if {[info exists ::env($name)] && $::env($name) ne ""} { return $::env($name) }
    return $default
}
set ::board [env_or BOARD litefury]
switch $::board {
    litefury { set device xc7a100tfgg484-2L; set ::num_can 1 }
    artix_m2 {
        set device xc7a50tcsg325-2
        set ::num_can [env_or CAN_CORES 4]
        if {$::num_can < 1 || $::num_can > 4} { error "CAN_CORES must be 1 to 4" }
    }
    default  { error "BOARD must be litefury or artix_m2, not $::board" }
}
set ::pci_vendor_id [env_or PCI_VENDOR_ID 0x1760]
set ::pci_device_id [env_or PCI_DEVICE_ID 0xFF00]
set can_src [env_or CTU_CAN_FD_SRC $repo/third_party/CTU-CAN-FD/src]
set jobs    [env_or VIVADO_JOBS 4]
# AXI data width of the PCIe bridge, 64 or 128. Both verified on hardware at
# x4 Gen1 (2026-11-03); 64 leaves about 0.3 ns of slack on the 125 MHz AXI
# clock against 0.07 ns for 128, which is only worth having for Gen2.
set ::axi_data_width [env_or AXI_DATA_WIDTH 128]
# PCIe generation. A register read is a round trip of which the link and the
# PCIe block's share scales with the link's speed: on the artix_m2 card (in a
# Thunderbolt enclosure) 5.25 us at Gen1 and 4.25 us at Gen2, at the same
# temperature (README, "Latency"). Not measured on the LiteFury, which stays
# at Gen1.
set ::pcie_link_speed [expr {[env_or PCIE_GEN [expr {$::board eq "artix_m2" ? 2 : 1}]] == 2 ? "5.0_GT/s" : "2.5_GT/s"}]
set ::pcie_lanes [env_or PCIE_LANES [expr {$::board eq "artix_m2" ? 1 : 4}]]
if {$::pcie_lanes ni {1 2 4}} { error "PCIE_LANES must be 1, 2 or 4" }

if {![file exists $can_src/slf_rtl.yml] && ![info exists ::env(BD_SMOKE_TEST)]} {
    error "CTU CAN FD core not found at $can_src. Fetch the submodule:\n  git submodule update --init\nor set CTU_CAN_FD_SRC."
}

file delete -force ./build
create_project -force canfd ./build -part $device
set_property target_language VHDL [current_project]
add_files [list $here/rtl/flash_ctl.vhd $here/rtl/misc_regs.vhd $here/rtl/irq_bridge.v]
if {[file exists $can_src/slf_rtl.yml]} {
    # Core RTL, in the order of the core's own file list, into its library.
    set fh [open $can_src/slf_rtl.yml r]
    set can_files {}
    foreach line [split [read $fh] "\n"] {
        if {[regexp {^\s*-\s*file:\s*(\S+)} $line -> f]} { lappend can_files $can_src/$f }
    }
    close $fh
    # rtl/ctu_can_fd_top.vhd overrides the core's top level (adds the
    # tx_done/tx_done_txtb_index/sof outputs for the TX timestamp capture
    # block) so the submodule checkout stays pristine; see patches/.
    set can_files [lsearch -all -inline -not -glob $can_files */src/ctu_can_fd_top.vhd]
    lappend can_files $here/rtl/ctu_can_fd_top.vhd
    add_files $can_files
    set_property library ctu_can_fd_rtl [get_files $can_files]
    add_files [list $here/rtl/can_wrap.vhd $here/rtl/can_wrap_bd.v]
}
if {[info exists ::env(DEBUG_ILA)]} { add_files [glob $here/rtl/debug/axi_tap_*.v] }
if {[info exists ::env(LAT_PROBE)]} { add_files $here/rtl/debug/lat_probe.v }
update_compile_order -fileset sources_1

source $here/bd.tcl
# Optional hook for experiments: a Tcl file run after the block design exists
# (e.g. to tweak IP properties); it must leave the design validated and saved.
if {[info exists ::env(BD_POST_TCL)]} { source $::env(BD_POST_TCL) }
if {[info exists ::env(LAT_PROBE)]} { source $here/rtl/debug/lat_probe_bd.tcl }

# Import the wrapper as a static source (the project is recreated on every
# build, so it never goes stale). Its banner, like that of every other file
# Vivado generates, may need repairing: see fix_banners.tcl.
set wrapper [make_wrapper -files [get_files canfd.bd] -top -import]
set_property top canfd_wrapper [current_fileset]
update_compile_order -fileset sources_1

add_files -fileset constrs_1 [list \
    $here/constraints/${::board}_early.xdc \
    $here/constraints/${::board}.xdc \
    $here/constraints/${::board}_impl.xdc]
set_property PROCESSING_ORDER EARLY [get_files ${::board}_early.xdc]
set_property PROCESSING_ORDER LATE  [get_files ${::board}.xdc]
set_property PROCESSING_ORDER LATE  [get_files ${::board}_impl.xdc]
set_property USED_IN {implementation} [get_files ${::board}_impl.xdc]

generate_target all [get_files canfd.bd]
# Everything generated so far: the imported wrapper (canfd.srcs), the block
# design netlist, the SmartConnect's nested block design and the IP output
# products (canfd.gen).
set proj_dir [get_property DIRECTORY [current_project]]
fix_banners $proj_dir
# The out-of-context IP synthesis runs then write black-box stubs
# (*_stub.vhdl, *_stub.v) with the same banner, and synth_1 parses those, so
# repeat the repair inside synth_1 right before synth_design.
set hook $proj_dir/fix_banners_pre_synth.tcl
set fh [open $hook w]
puts $fh "source [list $here/fix_banners.tcl]"
puts $fh "fix_banners [list $proj_dir]"
close $fh
set hook_file [add_files -fileset utils_1 -norecurse $hook]
set_property STEPS.SYNTH_DESIGN.TCL.PRE $hook_file [get_runs synth_1]
# The PCIe bridge is tight at 125 MHz on the -2L speed grade; physical
# optimisation closes it.
set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]
# (set after the strategy, which resets step arguments)
set_property STEPS.WRITE_BITSTREAM.ARGS.BIN_FILE true [get_runs impl_1]

launch_runs synth_1 -jobs $jobs
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { error "synthesis failed" }

if {[info exists ::env(LAT_PROBE)]} {
    set eco [add_files -fileset utils_1 -norecurse $here/rtl/debug/lat_probe_eco.tcl]
    set_property STEPS.OPT_DESIGN.TCL.PRE $eco [get_runs impl_1]
}
launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} { error "implementation failed" }

open_run impl_1
set rep_dir ./reports
file mkdir $rep_dir
check_timing            -file $rep_dir/post_route_timing_check.rpt
report_timing_summary   -file $rep_dir/post_route_timing_summary.rpt
report_clock_utilization -file $rep_dir/post_route_clock_util.rpt
report_clock_interaction -file $rep_dir/post_route_clock_interaction.rpt
report_utilization      -file $rep_dir/post_route_util.rpt
report_io               -file $rep_dir/post_route_io.rpt
# Record where the PCIe lanes landed, to catch a silently ignored LOC.
set fh [open $rep_dir/gt_placement.txt w]
foreach c [get_cells -hierarchical -regexp {.*gtp_channel\.gtpe2_channel_i}] {
    puts $fh "[get_property LOC $c]  $c"
}
close $fh

file copy -force ./build/canfd.runs/impl_1/canfd_wrapper.bit ./${design_name}.bit
file copy -force ./build/canfd.runs/impl_1/canfd_wrapper.bin ./${design_name}.bin
puts "Bitstream: [file normalize ./${design_name}.bit]"

if {$::board eq "artix_m2"} {
    # The same routed design again as the bootloader ("golden") image for flash
    # address 0: its header sends the FPGA on to the application image at
    # APP_ADDR, and the FPGA comes back to this one if that fails to load
    # (MultiBoot with fallback, see README). USR_ACCESS, readable at BAR0
    # 0x4070, tells the host which of the two is running.
    set_property BITSTREAM.CONFIG.NEXT_CONFIG_ADDR 0x00400000 [current_design]
    set_property BITSTREAM.CONFIG.USR_ACCESS 0x474F4C44 [current_design]
    write_bitstream -force -bin_file ./golden.bit
    puts "Bootloader bitstream: [file normalize ./golden.bit]"
}

# Skip board programming when running under CI (no hardware attached)
if {![info exists ::env(CI)]} {
    source $here/program.tcl
}
exit
