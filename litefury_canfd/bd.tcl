# Block design for the LiteFury CAN FD card (and, with BOARD=artix_m2, the artix_m2_canfd card). Sourced by go.tcl inside an open
# project that already has the RTL files and the CTU CAN FD IP repository.
#
#   host <-PCIe x4 Gen1-> axi_pcie_0 --M_AXI--> smartconnect --+--> misc_regs (BAR0)
#                                                               +--> can_wrap_bd (AXI-Lite to APB) --> CTU CAN FD (BAR1)
#                                                               +--> ... one per core ($::num_can), 0x4000 apart in BAR1
#   200 MHz sys_clk -> clk_wiz -> 80 MHz CAN/APB clock
#   CAN irq -> irq_bridge -> axi_pcie INTX_MSI_Request

# Newest version of an IP in the catalog.
proc ipv {name} {
    set defs [get_ipdefs -all -filter "NAME == $name"]
    if {[llength $defs] == 0} { error "IP $name not found in catalog" }
    return [lindex [lsort -dictionary $defs] end]
}

create_bd_design canfd

# ---- external ports -------------------------------------------------------
set pcie_mgt    [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:pcie_7x_mgt_rtl:1.0 pcie_mgt]
set pcie_refclk [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 pcie_refclk]
set_property CONFIG.FREQ_HZ 100000000 $pcie_refclk
if {$::board eq "artix_m2"} {
    # artix_m2_canfd card: 100 MHz single-ended oscillator
    set sys_clk [create_bd_port -dir I -type clk -freq_hz 100000000 sys_clk]
} else {
    set sys_clk [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 sys_clk]
    set_property CONFIG.FREQ_HZ 200000000 $sys_clk
}
set perst [create_bd_port -dir I -type rst pcie_perst_n]
set_property CONFIG.POLARITY ACTIVE_LOW $perst
create_bd_port -dir O -from 3 -to 0 leds
# CAN transceiver pins: the LiteFury has one (can_tx, can_rx, can_stby); the
# artix_m2 card has four (can<i>_tx, can<i>_rx, can<i>_stby).
if {$::board eq "artix_m2"} {
    set can_pins {}
    for {set i 0} {$i < 4} {incr i} { lappend can_pins [list can${i}_tx can${i}_rx can${i}_stby] }
} else {
    set can_pins [list [list can_tx can_rx can_stby]]
}
foreach p $can_pins {
    lassign $p tx rx stby
    create_bd_port -dir O $tx
    create_bd_port -dir I $rx
    create_bd_port -dir O $stby
}

# ---- PCIe ------------------------------------------------------------------
set refclk_buf [create_bd_cell -type ip -vlnv [ipv util_ds_buf] pcie_refclk_buf]
set_property CONFIG.C_BUF_TYPE IBUFDSGTE $refclk_buf

set pcie [create_bd_cell -type ip -vlnv [ipv axi_pcie] axi_pcie_0]
set_property -dict [list \
    CONFIG.NO_OF_LANES X$::pcie_lanes \
    CONFIG.MAX_LINK_SPEED $::pcie_link_speed \
    CONFIG.PCIE_BLK_LOCN {X0Y0} \
    CONFIG.REF_CLK_FREQ {100_MHz} \
    CONFIG.XLNX_REF_BOARD {None} \
    CONFIG.VENDOR_ID $::pci_vendor_id \
    CONFIG.DEVICE_ID $::pci_device_id \
    CONFIG.REV_ID {0x01} \
    CONFIG.SUBSYSTEM_VENDOR_ID $::pci_vendor_id \
    CONFIG.SUBSYSTEM_ID $::pci_device_id \
    CONFIG.M_AXI_DATA_WIDTH $::axi_data_width \
    CONFIG.S_AXI_DATA_WIDTH $::axi_data_width \
    CONFIG.S_AXI_SUPPORTS_NARROW_BURST {false} \
    CONFIG.AXIBAR_NUM {1} \
    CONFIG.BAR0_ENABLED {true} CONFIG.BAR0_TYPE {Memory} CONFIG.BAR0_SCALE {Kilobytes} \
    CONFIG.BAR0_SIZE [expr {$::board eq "artix_m2" ? 64 : 32}] \
    CONFIG.PCIEBAR2AXIBAR_0 {0x00000000} \
    CONFIG.BAR1_ENABLED {true} CONFIG.BAR1_TYPE {Memory} CONFIG.BAR1_SCALE {Kilobytes} \
    CONFIG.BAR1_SIZE [expr {$::num_can == 1 ? 16 : $::num_can == 2 ? 32 : 64}] \
    CONFIG.PCIEBAR2AXIBAR_1 {0x00010000} \
    CONFIG.MSI_DECODE_ENABLED {true} \
    CONFIG.NUM_MSI_REQ {0} \
    CONFIG.INTERRUPT_PIN {true} \
] $pcie
# S_AXI (AXI to PCIe) is unused; without narrow-burst support its read
# completion logic is small enough for Gen2 to close timing (2026-11-03).
# Class code 0x0C09 = serial bus controller, CANbus. Not all IP versions let
# this be set directly; it is cosmetic, so ignore failure.
catch { set_property -dict [list CONFIG.ENABLE_CLASS_CODE {true} CONFIG.CLASS_CODE {0x0C0900}] $pcie }

connect_bd_intf_net $pcie_refclk [get_bd_intf_pins $refclk_buf/CLK_IN_D]
connect_bd_net [get_bd_pins $refclk_buf/IBUF_OUT] [get_bd_pins $pcie/REFCLK]
connect_bd_intf_net $pcie_mgt [get_bd_intf_pins $pcie/pcie_7x_mgt]

# Reset for the PCIe/AXI clock domain: released once the bridge's MMCM locks.
set rst_pcie [create_bd_cell -type ip -vlnv [ipv proc_sys_reset] rst_pcie]
connect_bd_net [get_bd_pins $pcie/axi_aclk_out] [get_bd_pins $rst_pcie/slowest_sync_clk]
connect_bd_net $perst [get_bd_pins $rst_pcie/ext_reset_in]
connect_bd_net [get_bd_pins $pcie/mmcm_lock] [get_bd_pins $rst_pcie/dcm_locked]
connect_bd_net [get_bd_pins $rst_pcie/peripheral_aresetn] [get_bd_pins $pcie/axi_aresetn]

# ---- CAN clock: 200 MHz on-board oscillator -> 80 MHz ------------------------
# 80 MHz makes both 1 Mbit/s (80 tq) and 8 Mbit/s (10 tq) integer divisions.
set clk [create_bd_cell -type ip -vlnv [ipv clk_wiz] clk_wiz_0]
set_property -dict [list \
    CONFIG.PRIM_SOURCE [expr {$::board eq "artix_m2" ? "Single_ended_clock_capable_pin" : "Differential_clock_capable_pin"}] \
    CONFIG.PRIM_IN_FREQ [expr {$::board eq "artix_m2" ? "100.000" : "200.000"}] \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {80.000} \
    CONFIG.USE_LOCKED {true} \
    CONFIG.USE_RESET {false} \
] $clk
if {$::board eq "artix_m2"} {
    connect_bd_net $sys_clk [get_bd_pins $clk/clk_in1]
} else {
    connect_bd_intf_net $sys_clk [get_bd_intf_pins $clk/CLK_IN1_D]
}

set rst_can [create_bd_cell -type ip -vlnv [ipv proc_sys_reset] rst_can]
connect_bd_net [get_bd_pins $clk/clk_out1] [get_bd_pins $rst_can/slowest_sync_clk]
connect_bd_net $perst [get_bd_pins $rst_can/ext_reset_in]
connect_bd_net [get_bd_pins $clk/locked] [get_bd_pins $rst_can/dcm_locked]

# ---- AXI fabric ---------------------------------------------------------------
set smc [create_bd_cell -type ip -vlnv [ipv smartconnect] axi_smc]
set num_mi [expr {[info exists ::env(BD_SMOKE_TEST)] ? 1 : 1 + $::num_can}]
# artix_m2: one more port, to the bridge's own control registers (below)
set ctl_mi [expr {$::board eq "artix_m2" ? $num_mi : -1}]
if {$ctl_mi >= 0} { incr num_mi }
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI $num_mi CONFIG.NUM_CLKS [expr {$ctl_mi >= 0 ? 3 : 2}]] $smc
connect_bd_intf_net [get_bd_intf_pins $pcie/M_AXI] [get_bd_intf_pins $smc/S00_AXI]
connect_bd_net [get_bd_pins $pcie/axi_aclk_out] [get_bd_pins $smc/aclk]
connect_bd_net [get_bd_pins $clk/clk_out1]     [get_bd_pins $smc/aclk1]
connect_bd_net [get_bd_pins $rst_pcie/peripheral_aresetn] [get_bd_pins $smc/aresetn]
if {$ctl_mi >= 0} {
    # The bridge's AXI4-Lite control interface, reachable from the host at BAR0
    # 0x8000. What it is here for is the PHY Status/Control register (0x144, PG055):
    # link width, rate and LTSSM state, and a directed change of the link width at
    # run time (sw/flash.py link).
    connect_bd_net [get_bd_pins $pcie/axi_ctl_aclk_out] [get_bd_pins $smc/aclk2]
    connect_bd_intf_net [get_bd_intf_pins $smc/M0${ctl_mi}_AXI] [get_bd_intf_pins $pcie/S_AXI_CTL]
}

# ---- BAR0: board registers ----------------------------------------------------
set misc [create_bd_cell -type module -reference misc_regs misc_regs_0]
set_property CONFIG.NUM_CORES $::num_can $misc
if {$::board eq "artix_m2"} {
    # Configuration flash on BAR0 for firmware updates over PCIe (rtl/flash_ctl.vhd, sw/flash.py).
    set_property CONFIG.HAS_FLASH {true} $misc
    foreach {p dir} {flash_cs_n O flash_mosi O flash_miso I flash_wp_n O flash_hold_n O} {
        create_bd_port -dir $dir $p
        connect_bd_net [get_bd_ports $p] [get_bd_pins $misc/$p]
    }
}
connect_bd_intf_net [get_bd_intf_pins $smc/M00_AXI] [get_bd_intf_pins $misc/s_axi]
connect_bd_net [get_bd_pins $clk/clk_out1] [get_bd_pins $misc/s_axi_aclk]
connect_bd_net [get_bd_pins $rst_can/peripheral_aresetn] [get_bd_pins $misc/s_axi_aresetn]
connect_bd_net [get_bd_pins $pcie/user_link_up] [get_bd_pins $misc/link_up]
connect_bd_net [get_bd_pins $misc/leds] [get_bd_ports leds]

# ---- BAR1: CTU CAN FD core ---------------------------------------------------------
# rtl/can_wrap_bd.v presents an AXI4-Lite slave and bridges it to the core's
# APB4 port; rtl/can_wrap.vhd instantiates the core (library ctu_can_fd_rtl).
# Transceivers with a core run in normal mode (STBY low); the rest are held
# recessive and in standby.
set zero [create_bd_cell -type ip -vlnv [ipv xlconstant] const_0]
set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {0}] $zero
set one [create_bd_cell -type ip -vlnv [ipv xlconstant] const_1]
set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {1}] $one
# BD_SMOKE_TEST in the environment builds everything except the CAN cores, to
# check the PCIe side and constraints without the submodule present.
set smoke [info exists ::env(BD_SMOKE_TEST)]
if {$smoke} { puts "BD_SMOKE_TEST set: leaving the CTU CAN FD cores out" }
set ncores [expr {$smoke ? 0 : $::num_can}]

# The cores' interrupts as one vector for misc_regs (LED) and irq_bridge.
set irqs [create_bd_cell -type ip -vlnv [ipv xlconcat] can_irqs]
set_property CONFIG.NUM_PORTS $::num_can $irqs
set cans {}
for {set i 0} {$i < [llength $can_pins]} {incr i} {
    lassign [lindex $can_pins $i] tx rx stby
    if {$i < $ncores} {
        set can [create_bd_cell -type module -reference can_wrap_bd ctu_can_fd_$i]
        lappend cans $can
        connect_bd_intf_net [get_bd_intf_pins $smc/M0[expr {$i + 1}]_AXI] [get_bd_intf_pins $can/s_axi]
        connect_bd_net [get_bd_pins $clk/clk_out1] [get_bd_pins $can/s_axi_aclk]
        connect_bd_net [get_bd_pins $rst_can/peripheral_aresetn] [get_bd_pins $can/s_axi_aresetn]
        connect_bd_net [get_bd_pins $misc/timestamp] [get_bd_pins $can/timestamp]
        connect_bd_net [get_bd_pins $can/can_tx] [get_bd_ports $tx]
        connect_bd_net [get_bd_ports $rx] [get_bd_pins $can/can_rx]
        connect_bd_net [get_bd_pins $can/irq] [get_bd_pins $irqs/In$i]
        connect_bd_net [get_bd_pins $zero/dout] [get_bd_ports $stby]
    } elseif {$smoke && $i == 0} {
        connect_bd_net [get_bd_pins $zero/dout] [get_bd_ports $stby]   ;# as the old smoke build: tx undriven
    } else {
        connect_bd_net [get_bd_pins $one/dout] [get_bd_ports $tx] [get_bd_ports $stby]
    }
}
if {$smoke} {
    for {set i 0} {$i < $::num_can} {incr i} { connect_bd_net [get_bd_pins $zero/dout] [get_bd_pins $irqs/In$i] }
}
connect_bd_net [get_bd_pins $irqs/dout] [get_bd_pins $misc/can_irq]

# ---- interrupt ----------------------------------------------------------------
set irq [create_bd_cell -type module -reference irq_bridge irq_bridge_0]
set_property CONFIG.NUM_IRQ $::num_can $irq
connect_bd_net [get_bd_pins $pcie/axi_aclk_out] [get_bd_pins $irq/clk]
connect_bd_net [get_bd_pins $rst_pcie/peripheral_aresetn] [get_bd_pins $irq/resetn]
connect_bd_net [get_bd_pins $irqs/dout] [get_bd_pins $irq/irq_in]
connect_bd_net [get_bd_pins $misc/irq_enable] [get_bd_pins $irq/irq_enable]
connect_bd_net [get_bd_pins $pcie/MSI_enable] [get_bd_pins $irq/msi_enable]
connect_bd_net [get_bd_pins $pcie/INTX_MSI_Grant] [get_bd_pins $irq/grant]
connect_bd_net [get_bd_pins $irq/req] [get_bd_pins $pcie/INTX_MSI_Request]
connect_bd_net [get_bd_pins $irq/msi_vector_num] [get_bd_pins $pcie/MSI_Vector_Num]

# ---- address map: BAR0 -> 0x0000_0000 (32 KB), BAR1 -> 0x0001_0000 (16 KB per core) --
# (axi_pcie maps PCIe BAR0/BAR1 to these AXI addresses, see PCIEBAR2AXIBAR_*;
# the driver expects the cores 0x4000 apart)
set m_axi [get_bd_addr_spaces $pcie/M_AXI]
create_bd_addr_seg -range 32K -offset 0x00000000 $m_axi [get_bd_addr_segs $misc/s_axi/reg0] SEG_misc_regs
if {$ctl_mi >= 0} {
    create_bd_addr_seg -range 32K -offset 0x00008000 $m_axi [get_bd_addr_segs $pcie/S_AXI_CTL/CTL0] SEG_pcie_ctl
}
set i 0
foreach can $cans {
    create_bd_addr_seg -range 16K -offset [format 0x%08X [expr {0x00010000 + $i * 0x4000}]] $m_axi \
        [get_bd_addr_segs $can/s_axi/reg0] SEG_ctu_can_fd_$i
    incr i
}

# ---- optional debug: DEBUG_ILA=1 adds an ILA (free-licence flavour) -------------
# The BASIC licence allows one ILA with at most 5 probe ports and no System ILA
# on an interface, so rtl/debug/axi_tap_*.v monitor the AXI links and bundle
# them into a few wide vectors. The ILA runs on axi_aclk (125 MHz) and samples
# the 80 MHz AXI-Lite side asynchronously, which is fine for debugging since
# every 80 MHz state lasts longer than one 125 MHz sample.
#   probe0 tap_pcie ctl (bit 0 = arvalid)   probe1 tap_pcie araddr
#   probe2 tap_pcie rdata                   probe3 {tap_can1 ctl, tap_can0 ctl, stat[4:0]}
#   probe4 {tap_can1 rdata, tap_can0 rdata} stat = {rst_pcie_n, mmcm_lock, link_up, clk_locked, rst_can_n}
# Probe file: build/canfd.runs/impl_1/canfd_wrapper.ltx.
if {[info exists ::env(DEBUG_ILA)]} {
    puts "DEBUG_ILA set: adding ILA"
    set tap_p [create_bd_cell -type module -reference axi_tap_mm tap_pcie]
    connect_bd_intf_net -intf_net [get_bd_intf_nets -of_objects [get_bd_intf_pins $pcie/M_AXI]] \
        [get_bd_intf_pins $pcie/M_AXI] [get_bd_intf_pins $tap_p/s_axi]
    connect_bd_net [get_bd_pins $pcie/axi_aclk_out] [get_bd_pins $tap_p/s_axi_aclk]
    set stat [create_bd_cell -type ip -vlnv [ipv xlconcat] dbg_stat]
    set_property CONFIG.NUM_PORTS 5 $stat
    connect_bd_net [get_bd_pins $rst_can/peripheral_aresetn]  [get_bd_pins $stat/In0]
    connect_bd_net [get_bd_pins $clk/locked]                  [get_bd_pins $stat/In1]
    connect_bd_net [get_bd_pins $pcie/user_link_up]           [get_bd_pins $stat/In2]
    connect_bd_net [get_bd_pins $pcie/mmcm_lock]              [get_bd_pins $stat/In3]
    connect_bd_net [get_bd_pins $rst_pcie/peripheral_aresetn] [get_bd_pins $stat/In4]
    set cctl [create_bd_cell -type ip -vlnv [ipv xlconcat] dbg_can_ctl]
    set_property CONFIG.NUM_PORTS 3 $cctl
    connect_bd_net [get_bd_pins $stat/dout] [get_bd_pins $cctl/In0]
    set crd [create_bd_cell -type ip -vlnv [ipv xlconcat] dbg_can_rd]
    set_property CONFIG.NUM_PORTS 2 $crd
    set i 0
    foreach mi [list M00_AXI M01_AXI] {
        set t [create_bd_cell -type module -reference axi_tap_lite tap_can$i]
        connect_bd_intf_net -intf_net [get_bd_intf_nets -of_objects [get_bd_intf_pins $smc/$mi]] \
            [get_bd_intf_pins $smc/$mi] [get_bd_intf_pins $t/s_axi]
        connect_bd_net [get_bd_pins $clk/clk_out1] [get_bd_pins $t/s_axi_aclk]
        connect_bd_net [get_bd_pins $t/ctl]   [get_bd_pins $cctl/In[expr {$i+1}]]
        connect_bd_net [get_bd_pins $t/rdata] [get_bd_pins $crd/In$i]
        incr i
    }
    set ila [create_bd_cell -type ip -vlnv [ipv ila] ila_dbg]
    set_property -dict [list CONFIG.C_MONITOR_TYPE {Native} CONFIG.C_NUM_OF_PROBES {5} \
        CONFIG.C_DATA_DEPTH {1024} CONFIG.C_PROBE0_WIDTH {61} CONFIG.C_PROBE1_WIDTH {32} \
        CONFIG.C_PROBE2_WIDTH {128} CONFIG.C_PROBE3_WIDTH {97} CONFIG.C_PROBE4_WIDTH {64}] $ila
    connect_bd_net [get_bd_pins $pcie/axi_aclk_out] [get_bd_pins $ila/clk]
    connect_bd_net [get_bd_pins $tap_p/ctl]    [get_bd_pins $ila/probe0]
    connect_bd_net [get_bd_pins $tap_p/araddr] [get_bd_pins $ila/probe1]
    connect_bd_net [get_bd_pins $tap_p/rdata]  [get_bd_pins $ila/probe2]
    connect_bd_net [get_bd_pins $cctl/dout]    [get_bd_pins $ila/probe3]
    connect_bd_net [get_bd_pins $crd/dout]     [get_bd_pins $ila/probe4]
}

regenerate_bd_layout
validate_bd_design
save_bd_design
