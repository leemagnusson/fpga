#!/usr/bin/env bash
# Run the terminal testbench (sim/tb_term.vhd) with GHDL. It uses two CTU CAN FD
# controllers as the motor and another node, so the submodule must be checked out:
#   git submodule update --init third_party/CTU-CAN-FD
# Locally without GHDL installed:
#   docker run --rm --user "$(id -u)" -v "$PWD/..":/src -w /src/t1s_trigger hdlc/ghdl:yosys sim/run_term.sh
# Options: --wave writes sim/tb_term.ghw; anything else goes to the GHDL run.
set -euo pipefail
cd "$(dirname "$0")/.."
can_src=${CTU_CAN_FD_SRC:-../third_party/CTU-CAN-FD/src}
[ -f "$can_src/slf_rtl.yml" ] || { echo "CTU CAN FD core not found at $can_src" >&2; exit 2; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
args=()
for a in "$@"; do
    case $a in
        --wave) args+=("--wave=sim/tb_term.ghw") ;;
        *)      args+=("$a") ;;
    esac
done
flags="--std=08 --workdir=$work -P$work"
files=$(sed -n 's/^ *- file: *//p' "$can_src/slf_rtl.yml" | sed "s#^#$can_src/#")
# shellcheck disable=SC2086
ghdl -a $flags --work=ctu_can_fd_rtl $files
ghdl -a $flags --work=unisim ../ci/unisim_stub.vhd
rtl="rtl/t1s_pkg.vhd rtl/oversample_in.vhd rtl/edge_time.vhd rtl/sqi_calc.vhd rtl/clk_gen.vhd rtl/t1s_sqi.vhd rtl/dme_rx.vhd rtl/t1s_pcs_rx.vhd rtl/plca_track.vhd rtl/pulse_stretch.vhd \
     rtl/seg7.vhd rtl/t1s_monitor.vhd rtl/proto_detect.vhd rtl/canfd_rx.vhd rtl/can_src.vhd rtl/can_meter.vhd rtl/tap_snap.vhd rtl/oled_font_pkg.vhd rtl/bcd_rate.vhd rtl/trig_screen.vhd \
     rtl/oled_ssd1331.vhd rtl/oled_status.vhd rtl/vga_pkg.vhd rtl/vga_clk.vhd rtl/vga_scope.vhd rtl/vga_status.vhd rtl/vga_rally.vhd rtl/canfd_tx.vhd rtl/ps2_kbd.vhd rtl/uart.vhd rtl/ansi_keys.vhd rtl/term_font_pkg.vhd rtl/term.vhd rtl/vga_term.vhd rtl/vga_plot.vhd rtl/top.vhd"
# shellcheck disable=SC2086
ghdl -a $flags $rtl sim/tb_term.vhd
ghdl --elab-run $flags tb_term --ieee-asserts=disable-at-0 --assert-level=failure "${args[@]}"
