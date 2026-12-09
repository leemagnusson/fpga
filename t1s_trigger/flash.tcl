# Write top.bin (from go.tcl) to the Basys 3's SPI flash, so the design loads
# at power-on with jumper JP1 on QSPI. Run with:
#   ../ci/vivado.sh -mode batch -source flash.tcl
#
# The Basys 3 shipped with two flash chips. FLASH_PART in the environment
# picks one; on an ID mismatch try the other:
#   mx25l3273f-spi-x1_x2_x4  Macronix, newer boards (default)
#   s25fl032p-spi-x1_x2_x4   Spansion, older boards
set flash_part mx25l3273f-spi-x1_x2_x4
if {[info exists ::env(FLASH_PART)]} {
    set flash_part $::env(FLASH_PART)
}

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target
set dev [lindex [get_hw_devices xc7a35t_0] 0]
current_hw_device $dev

create_hw_cfgmem -hw_device $dev [lindex [get_cfgmem_parts $flash_part] 0]
set cfg [get_property PROGRAM.HW_CFGMEM $dev]
set_property PROGRAM.FILES [list top.bin] $cfg
set_property PROGRAM.ADDRESS_RANGE use_file $cfg
set_property PROGRAM.UNUSED_PIN_TERMINATION pull-none $cfg
set_property PROGRAM.BLANK_CHECK 0 $cfg
set_property PROGRAM.ERASE 1 $cfg
set_property PROGRAM.CFG_PROGRAM 1 $cfg
set_property PROGRAM.VERIFY 1 $cfg
set_property PROGRAM.CHECKSUM 0 $cfg

# Load Vivado's helper design that bridges JTAG to the flash, then write.
create_hw_bitstream -hw_device $dev [get_property PROGRAM.HW_CFGMEM_BITFILE $dev]
program_hw_devices $dev
program_hw_cfgmem -hw_cfgmem $cfg

# Reload the FPGA from the flash, as a power cycle would.
boot_hw_device $dev
exit
