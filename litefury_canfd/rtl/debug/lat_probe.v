// Where a register read spends its time inside the FPGA (LAT_PROBE=1 builds).
//
// After the host arms it (a write to misc_regs' PROBE register), the next
// read request is timed at six points on its way through, in periods of the
// PIPE clock (8 ns on a 2.5 GT/s link, 4 ns at 5 GT/s):
//
//   t0  its first symbol (STP) comes out of the transceiver into the PCIe block
//   t1  the PCIe block hands the request to the AXI bridge
//   t2  the bridge puts the read address on its AXI master port
//   t3  the read data is back at that port (SmartConnect, clock crossing to the
//       80 MHz register clock, the register itself, and the way back)
//   t4  the bridge hands the completion to the PCIe block
//   t5  the completion's first symbol goes into the transceiver
//
// Also counted: how often the transmitter and the receiver went electrically
// idle (a link that sleeps between accesses, L0s, would show here).
//
// The tap inputs are nets inside the bridge IP that no block design pin
// reaches; rtl/debug/lat_probe_eco.tcl connects them in the netlist after
// synthesis (until then they are open, hence DONT_TOUCH). arm_tgl comes from
// the register clock and the results go back to it: the results stand still
// long before they are read.
`timescale 1 ns / 1 ps
`default_nettype none

(* DONT_TOUCH = "true" *)
module lat_probe (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
    input  wire        clk,
    input  wire        arm_tgl,
    output reg         done = 1'b0,
    output wire [127:0] data,

    input  wire [15:0] pipe_rx_data,
    input  wire [1:0]  pipe_rx_k,
    input  wire        pipe_rx_idle,
    input  wire [15:0] pipe_tx_data,
    input  wire [1:0]  pipe_tx_k,
    input  wire        pipe_tx_idle,
    input  wire        trn_rsof,
    input  wire        trn_rsrc_rdy,
    input  wire        trn_rdst_rdy,
    input  wire        trn_tsof,
    input  wire        trn_tsrc_rdy,
    input  wire        trn_tdst_rdy,
    input  wire        m_arvalid,
    input  wire        m_arready,
    input  wire        m_rvalid,
    input  wire        m_rready
);
    localparam [7:0] STP = 8'hFB;   // K27.7, start of a TLP

    (* ASYNC_REG = "TRUE" *) reg [2:0] arm_s = 3'b000;
    reg [15:0] cnt = 16'd0;
    reg [2:0]  st = 3'd0;
    reg [15:0] t0 = 0, t1 = 0, t2 = 0, t3 = 0, t4 = 0, t5 = 0;
    reg [15:0] tx_idles = 0, rx_idles = 0;
    reg        tx_idle_d = 1'b0, rx_idle_d = 1'b0;

    // Every tap through one register first (the same delay for all of
    // them), so that the probe does not load the bridge's own paths.
    reg [15:0] rxd = 0, txd = 0;
    reg [1:0]  rxk = 0, txk = 0;
    reg        rx_idle = 0, tx_idle = 0;
    reg        ev_rx = 0, ev_tx = 0, ev_ar = 0, ev_r = 0;

    wire rx_stp = (rxk[0] && rxd[7:0] == STP) || (rxk[1] && rxd[15:8] == STP);
    wire tx_stp = (txk[0] && txd[7:0] == STP) || (txk[1] && txd[15:8] == STP);

    always @(posedge clk) begin
        rxd <= pipe_rx_data; rxk <= pipe_rx_k; rx_idle <= pipe_rx_idle;
        txd <= pipe_tx_data; txk <= pipe_tx_k; tx_idle <= pipe_tx_idle;
        ev_rx <= trn_rsof && trn_rsrc_rdy && trn_rdst_rdy;
        ev_tx <= trn_tsof && trn_tsrc_rdy && trn_tdst_rdy;
        ev_ar <= m_arvalid && m_arready;
        ev_r  <= m_rvalid && m_rready;

        arm_s <= {arm_s[1:0], arm_tgl};
        cnt   <= cnt + 16'd1;
        tx_idle_d <= tx_idle;
        rx_idle_d <= rx_idle;
        if (tx_idle && !tx_idle_d) tx_idles <= tx_idles + 16'd1;
        if (rx_idle && !rx_idle_d) rx_idles <= rx_idles + 16'd1;
        case (st)
            3'd1: if (rx_stp) begin t0 <= cnt; st <= 3'd2; end
            3'd2: if (ev_rx)  begin t1 <= cnt; st <= 3'd3; end
            3'd3: if (ev_ar)  begin t2 <= cnt; st <= 3'd4; end
            3'd4: if (ev_r)   begin t3 <= cnt; st <= 3'd5; end
            3'd5: if (ev_tx)  begin t4 <= cnt; st <= 3'd6; end
            3'd6: if (tx_stp) begin t5 <= cnt; st <= 3'd0; done <= 1'b1; end
            default: ;
        endcase
        if (arm_s[2] != arm_s[1]) begin
            st   <= 3'd1;
            done <= 1'b0;
        end
    end

    assign data = {rx_idles, tx_idles, t5, t4, t3, t2, t1, t0};
endmodule

`default_nettype wire
