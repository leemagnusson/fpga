#!/usr/bin/env bash
# Open-source build checks for every project in this repo, using GHDL and
# Yosys. This is what .github/workflows/ci.yml runs on GitHub-hosted runners,
# where Vivado is not available. Run it locally with:
#
#   docker run --rm -v "$PWD":/src -w /src hdlc/ghdl:yosys ci/check.sh
#
# What it checks:
#   * bml1/ch4, bml1/ch5 : synthesise top.vhd (GHDL + Yosys) and top.v (Yosys)
#                          for Artix-7, which catches syntax/elaboration errors
#                          and non-synthesisable constructs.
#   * bml1/seg, bml1/seg2: synthesise the seven-segment designs the same way.
#   * can_timing         : run the can_sim testbench in GHDL.
#   * litefury_canfd     : analyse the glue RTL, and the CTU CAN FD core if the
#                          submodule is checked out (the PCIe IP needs Vivado).
#   * t1s_trigger        : run the self-checking testbenches in GHDL (the CAN FD
#                          one only with the CTU CAN FD submodule) and
#                          synthesise the top level for Artix-7.
#   * loose tutorial files in bml1/ : analyse only.
#
# Not checked (known broken scratch files):
#   * bml1/a.vhd            - missing semicolons, stray tokens
#   * src/bcd_counter.vhd   - "+" on std_logic_vector with no numeric package
#   * src/bcd_count4.vhd    - anonymous array type in a port declaration
set -euo pipefail
cd "$(dirname "$0")/.."

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

GHDL_FLAGS="--std=08 -fsynopsys --workdir=$WORK -P$WORK"

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }

# Yosys is run quietly; the post-synthesis cell count is written to a file
# and printed so the log stays readable.
synth_stat() {
    local script=$1
    yosys -q -m ghdl -p "$script; tee -q -o $WORK/stat.txt stat"
    awk '/^=== top ===/{p=1} /^=== design hierarchy ===/{p=0} p' "$WORK/stat.txt"
}

group "Compile unisim stub library (ci/unisim_stub.vhd)"
ghdl -a $GHDL_FLAGS --work=unisim ci/unisim_stub.vhd
endgroup

for proj in bml1/ch4 bml1/ch5; do
    group "$proj: synthesise top.vhd for Artix-7 (GHDL + Yosys)"
    synth_stat "ghdl $GHDL_FLAGS $proj/top.vhd -e top; synth_xilinx -top top"
    endgroup

    group "$proj: synthesise top.v for Artix-7 (Yosys)"
    synth_stat "read_verilog $proj/top.v; synth_xilinx -top top"
    endgroup
done

# the seven-segment designs live beside their project directories
for src in bml1/seg.vhd bml1/seg2.vhd; do
    group "$src: synthesise for Artix-7 (GHDL + Yosys)"
    synth_stat "ghdl $GHDL_FLAGS $src -e top; synth_xilinx -top top"
    endgroup
done

group "can_timing: run can_sim testbench (GHDL)"
ghdl -a $GHDL_FLAGS can_timing/can_timing.vhd can_timing/can_sim.vhd
# One full message cycle is 15001 clocks at 66.6 ns, about 1 ms. Run two.
ghdl --elab-run $GHDL_FLAGS can_sim --stop-time=2ms --assert-level=error
echo "can_sim ran to 2 ms without errors"
endgroup

group "litefury_canfd: analyse glue logic (GHDL + Yosys)"
ghdl -a $GHDL_FLAGS litefury_canfd/rtl/flash_ctl.vhd litefury_canfd/rtl/misc_regs.vhd
# Flash access and reboot registers against an SPI slave model and the ICAPE2 stub.
ghdl -a $GHDL_FLAGS litefury_canfd/sim/flash_tb.vhd
ghdl --elab-run $GHDL_FLAGS flash_tb --assert-level=error | grep -c ' ok ' | sed 's/$/ flash_tb checks passed/'
yosys -q -p "read_verilog litefury_canfd/rtl/irq_bridge.v; synth_xilinx -top irq_bridge"
echo "ok: litefury_canfd/rtl"
endgroup

can_src=${CTU_CAN_FD_SRC:-third_party/CTU-CAN-FD/src}
if [ -f "$can_src/slf_rtl.yml" ]; then
    group "litefury_canfd: analyse CTU CAN FD core (GHDL, library ctu_can_fd_rtl)"
    files=$(sed -n 's/^ *- file: *//p' "$can_src/slf_rtl.yml" | sed "s#^#$can_src/#")
    # As in litefury_canfd/go.tcl: the project overrides the core's top level
    # (adds the tx_done/tx_done_txtb_index/sof outputs), so compile
    # rtl/ctu_can_fd_top.vhd in place of the submodule's copy.
    files=$(echo "$files" | sed 's#^.*/ctu_can_fd_top\.vhd$#litefury_canfd/rtl/ctu_can_fd_top.vhd#')
    # shellcheck disable=SC2086
    ghdl -a --std=08 --work=ctu_can_fd_rtl --workdir="$WORK" -P"$WORK" $files
    echo "ok: $(echo "$files" | wc -l) files"
    ghdl -a $GHDL_FLAGS litefury_canfd/rtl/can_wrap.vhd
    ghdl -e $GHDL_FLAGS can_wrap
    echo "ok: litefury_canfd/rtl/can_wrap.vhd elaborates against the core"
    yosys -q -p "read_verilog litefury_canfd/rtl/can_wrap_bd.v; proc"
    echo "ok: litefury_canfd/rtl/can_wrap_bd.v parses"
    endgroup
else
    echo "note: CTU CAN FD core not present ($can_src); run 'git submodule update --init' to check it too"
fi

group "t1s_trigger: run tb_top (GHDL)"
t1s_rtl="t1s_trigger/rtl/t1s_pkg.vhd t1s_trigger/rtl/oversample_in.vhd t1s_trigger/rtl/edge_time.vhd \
    t1s_trigger/rtl/sqi_calc.vhd t1s_trigger/rtl/clk_gen.vhd t1s_trigger/rtl/t1s_sqi.vhd t1s_trigger/rtl/dme_rx.vhd t1s_trigger/rtl/t1s_pcs_rx.vhd \
    t1s_trigger/rtl/plca_track.vhd t1s_trigger/rtl/pulse_stretch.vhd t1s_trigger/rtl/seg7.vhd \
    t1s_trigger/rtl/t1s_monitor.vhd t1s_trigger/rtl/proto_detect.vhd t1s_trigger/rtl/canfd_rx.vhd t1s_trigger/rtl/can_src.vhd t1s_trigger/rtl/can_meter.vhd t1s_trigger/rtl/tap_snap.vhd t1s_trigger/rtl/oled_font_pkg.vhd t1s_trigger/rtl/bcd_rate.vhd \
    t1s_trigger/rtl/trig_screen.vhd t1s_trigger/rtl/oled_ssd1331.vhd t1s_trigger/rtl/oled_status.vhd \
    t1s_trigger/rtl/vga_pkg.vhd t1s_trigger/rtl/vga_clk.vhd t1s_trigger/rtl/vga_scope.vhd t1s_trigger/rtl/vga_status.vhd t1s_trigger/rtl/vga_rally.vhd t1s_trigger/rtl/canfd_tx.vhd t1s_trigger/rtl/ps2_kbd.vhd t1s_trigger/rtl/uart.vhd t1s_trigger/rtl/ansi_keys.vhd t1s_trigger/rtl/term_font_pkg.vhd t1s_trigger/rtl/term.vhd t1s_trigger/rtl/vga_term.vhd t1s_trigger/rtl/vga_plot.vhd t1s_trigger/rtl/top.vhd"
# shellcheck disable=SC2086
ghdl -a $GHDL_FLAGS $t1s_rtl t1s_trigger/sim/tb_top.vhd t1s_trigger/sim/tb_oled.vhd t1s_trigger/sim/tb_sqi.vhd t1s_trigger/sim/tb_seg7.vhd t1s_trigger/sim/tb_vga.vhd t1s_trigger/sim/tb_scope.vhd t1s_trigger/sim/tb_rally.vhd t1s_trigger/sim/tb_vterm.vhd t1s_trigger/sim/tb_ps2.vhd
ghdl --elab-run $GHDL_FLAGS tb_top --ieee-asserts=disable-at-0 --assert-level=error
endgroup

group "t1s_trigger: run tb_seg7 (GHDL), decimal seven-segment display"
ghdl --elab-run $GHDL_FLAGS tb_seg7 --assert-level=error
endgroup

group "t1s_trigger: run tb_sqi (GHDL), timing-jitter SQI+"
ghdl --elab-run $GHDL_FLAGS tb_sqi --ieee-asserts=disable-at-0 --assert-level=error
endgroup

group "t1s_trigger: run tb_vga (GHDL), VGA status screen (640x480 T1S, 1280x720 CAN, frame-locked columns)"
ghdl --elab-run $GHDL_FLAGS tb_vga --assert-level=error -gPPM_FILE=/dev/null
ghdl --elab-run $GHDL_FLAGS tb_vga --assert-level=error -gMODE=1 -gCAN=true -gPPM_FILE=/dev/null
ghdl --elab-run $GHDL_FLAGS tb_vga --assert-level=error -gREAL_FRAMES=4 -gPPM_FILE=/dev/null
ghdl --elab-run $GHDL_FLAGS tb_vga --assert-level=error -gFADE=4 -gPPM_FILE=/dev/null
endgroup

group "t1s_trigger: run tb_scope (GHDL), the bus view: every trigger read back, the picture of all of them, fading"
ghdl --elab-run $GHDL_FLAGS tb_scope --assert-level=error
endgroup

group "t1s_trigger: run tb_rally (GHDL), the game in the VGA screen"
ghdl --elab-run $GHDL_FLAGS tb_rally --assert-level=error -gPPM_FILE=/dev/null

group "t1s_trigger: run tb_vterm and tb_ps2 (GHDL), the terminal's text screen and keyboard"
ghdl --elab-run $GHDL_FLAGS tb_vterm --assert-level=error
ghdl --elab-run $GHDL_FLAGS tb_vterm --assert-level=error -gPLOT=true
ghdl --elab-run $GHDL_FLAGS tb_ps2 --assert-level=error
endgroup

group "t1s_trigger: run tb_oled (GHDL), OLED status display"
ghdl --elab-run $GHDL_FLAGS tb_oled --ieee-asserts=disable-at-0 --assert-level=error -gPPM_FILE=/dev/null
endgroup

if [ -f "$can_src/slf_rtl.yml" ]; then
    group "t1s_trigger: run tb_canfd (GHDL), CAN FD decoder against two CTU CAN FD nodes"
    # own work directory: it needs the unmodified core, not the litefury top level compiled above
    CTU_CAN_FD_SRC=$(cd "$can_src" && pwd) t1s_trigger/sim/run_canfd.sh
    endgroup
    group "t1s_trigger: run tb_canfd again, a fast transmitter on a bus that rings (as measured)"
    CTU_CAN_FD_SRC=$(cd "$can_src" && pwd) t1s_trigger/sim/run_canfd.sh -gRX_LATE_NS=4 -gBOUNCE_NS=17
    endgroup
    group "t1s_trigger: run tb_term (GHDL), the terminal against two CTU CAN FD nodes"
    CTU_CAN_FD_SRC=$(cd "$can_src" && pwd) t1s_trigger/sim/run_term.sh
    endgroup
else
    echo "note: skipping t1s_trigger tb_canfd and tb_term, they need the CTU CAN FD core ($can_src)"
fi

group "t1s_trigger: synthesise top for Artix-7 (GHDL + Yosys)"
synth_stat "ghdl $GHDL_FLAGS $t1s_rtl -e top; synth_xilinx -top top"
endgroup

group "bml1 loose tutorial sources: analyse only"
for f in bml1/top2.v bml1/top3.v; do
    yosys -q -p "read_verilog $f; synth_xilinx -top top"
    echo "ok: $f"
done
endgroup

echo "All checks passed."
