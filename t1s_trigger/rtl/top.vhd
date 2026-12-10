-- Basys 3 top level: 10BASE-T1S / CAN FD line monitor with switch-selected
-- trigger outputs. The same tap Pmod works on either bus; proto_detect tells
-- them apart and the events of the bus in use drive the triggers, LEDs,
-- counters and the OLED. A CAN Pmod with a real transceiver on JC takes over
-- as the bus in use while good frames arrive on it (can_src).
-- See README.md for the switch, LED and Pmod assignments.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.t1s_pkg.all;
use work.trig_screen_pkg.all;
use work.vga_pkg.all;

entity top is
    generic (
        OLED_CLKS_PER_MS : positive := 100_000;   -- display timing (shrunk by the simulation)
        OLED_SPI_DIV     : positive := 16;
        G_SIM            : boolean  := false;     -- behavioural clocks / samplers instead of MMCM and ISERDES
        SQI_FLOOR2_X256  : natural  := 0;         -- receiver jitter floor for the SQI+ scale, ns^2 x 256
        G_VMODE          : natural  := 2;         -- VGA mode (vga_pkg): 0 640x480, 1 720p, 2 1080p, 3 1920x2160@30, 4 1280x1024
        -- the CAN decoder's timing settings at power-up (the terminal's /r 1 to 5, see canfd_rx.vhd)
        G_RX_NSP         : natural range 50 to 85 := 65;
        G_RX_FILT        : natural range 1 to 3 := 2;
        G_RX_CATCH       : natural range 0 to 1 := 0;
        G_RX_HOLD        : natural range 0 to 7 := 5;
        G_RX_WIN         : natural range 0 to 2 := 0;
        G_PMOD_HOLD      : positive := 300_000_000;  -- the CAN Pmod counts as running this many clocks after its last
                                                     -- good frame (can_src; shrunk by the simulation)
        G_SC_RING_AW     : positive := 12;        -- bus view: its recording is 2**this columns; more lets triggers come
                                                  -- closer together for longer before one is dropped (vga_scope)
        TERM_CLK_HZ      : positive := 100_000_000;  -- the terminal's idea of a second (shrunk by the simulation)
        UART_BAUD        : positive := 115_200
    );
    port (
        clk        : in  std_logic;                      -- 100 MHz
        sw         : in  std_logic_vector(15 downto 0);
        led        : out std_logic_vector(15 downto 0);
        btnC, btnU, btnD, btnL, btnR : in std_logic;
        seg        : out std_logic_vector(6 downto 0);
        dp         : out std_logic;
        an         : out std_logic_vector(3 downto 0);
        -- Pmod JA (t1s_tap Pmod)
        ja1_rx      : in  std_logic;   -- receiver U1 output (low: line negative)
        ja2_trig0   : out std_logic;   -- switch-selected trigger
        ja3_trig1   : out std_logic;   -- beacon (T1S) / start of frame (CAN)
        ja4_trig2   : out std_logic;   -- level: transmit-opportunity marker (T1S, see t1s_monitor) / data phase (CAN)
        ja7_trig3   : out std_logic;   -- any error
        ja8_de      : out std_logic;   -- RS-485 driver enable: high while the terminal drives a dominant CAN bit
        ja9_txd     : out std_logic;   -- RS-485 driver data: which way dominant is on this bus
        ja10_rxn    : in  std_logic;   -- receiver U2 output (low: line positive)
        -- Pmod JC, the four pins at its 3.3 V end (the CAN Pmod, pmod/can_pmod)
        jc3_stb     : out std_logic;         -- transceiver standby: held low, normal mode
        jc4_txd     : out std_logic;         -- low drives the bus dominant (through the board's TX jumper)
        jc9_led     : out std_logic;         -- the board's LED: lit while it is the bus in use
        jc10_rxd    : in  std_logic := '1';  -- bus level from the transceiver, low = dominant
        -- Pmod JB (Digilent Pmod OLEDrgb)
        jb1_cs      : out std_logic;
        jb2_mosi    : out std_logic;
        jb4_sck     : out std_logic;
        jb7_dc      : out std_logic;
        jb8_res     : out std_logic;
        jb9_vccen   : out std_logic;
        jb10_pmoden : out std_logic;
        -- VGA connector: status screen
        vga_r, vga_g, vga_b : out std_logic_vector(3 downto 0);
        vga_hs, vga_vs      : out std_logic;
        -- terminal: keyboard on the USB socket (arrives as PS/2), and the USB serial port
        ps2_clk, ps2_data   : in  std_logic := '1';
        uart_rxd            : in  std_logic := '1';
        uart_txd            : out std_logic
    );
end entity top;

architecture rtl of top is
    -- switch-selectable conditions, index = switch number
    constant N_COND : natural := 12;
    constant N_MODES : natural := 6;        -- seven-segment display modes
    signal cond   : std_logic_vector(N_COND - 1 downto 0);
    signal ev_beacon, ev_commit, ev_ssd, ev_sfd, ev_esd_ok, ev_esd_err,
           ev_esd_jab, ev_burst, ev_crc_err, ev_runt, ev_proto_err, ev_hb,
           ev_node : std_logic;
    signal carrier, in_packet, plca_synced : std_logic;
    signal tx_id : unsigned(7 downto 0);
    signal frame_octets : unsigned(15 downto 0);
    signal sel_id : unsigned(7 downto 0);

    signal any_err  : std_logic;
    signal t_cond, c_cond : std_logic_vector(N_COND - 1 downto 0);   -- conditions of each bus
    signal t_any_err, c_any_err : std_logic;
    signal t_to_mark : std_logic;

    -- protocol autodetect and the CAN FD decoder
    signal mode_can, can_rxd : std_logic;
    -- the CAN Pmod on JC and the second decoder, which watches the interface not in use
    signal det_can, det_rxd : std_logic;              -- what proto_detect makes of the tap
    signal use_pmod, src_restart : std_logic;
    signal w_rxd, w_ack_dom : std_logic;
    signal c_ack_q, w_ack_q : std_logic := '0';
    signal main_good, watch_good, t1s_good : std_logic;
    signal c_en, w_en : std_logic;
    signal tx_dom    : std_logic;
    signal pm_txd    : std_logic := '1';
    signal pm_led    : std_logic := '0';
    signal v_rx, v_rxn : std_logic;                   -- the line as the bus view draws it
    signal c_sof, c_arb, c_fdf, c_brs, c_esi, c_ack, c_nak, c_ok, c_ovl,
           c_crc, c_stuff, c_form : std_logic;
    signal c_busy, c_fast, c_ide : std_logic;
    signal c_id     : std_logic_vector(28 downto 0);
    signal c_idlow  : std_logic_vector(3 downto 0);
    signal c_idlast : std_logic_vector(3 downto 0) := (others => '0');
    signal blink    : std_logic := '0';
    signal activity : std_logic;
    signal slot13   : std_logic;
    signal trig_hit : std_logic;
    signal trig_short, trig_long : std_logic;
    signal led_cond : std_logic_vector(9 downto 0);
    signal led_carrier : std_logic;

    -- buttons: sampled every 1 ms, rising-edge detected
    signal ms_tick  : std_logic := '0';
    signal ms_cnt   : unsigned(16 downto 0) := (others => '0');
    signal btn_s0, btn_s1, btn_q, btn_prev : std_logic_vector(4 downto 0) := (others => '0');
    signal btn_press : std_logic_vector(4 downto 0) := (others => '0');

    -- statistics
    signal sec_tick  : std_logic := '0';
    signal sec_cnt   : unsigned(26 downto 0) := (others => '0');
    signal frames_acc, beacons_acc : unsigned(15 downto 0) := (others => '0');
    signal frames_ps, beacons_ps   : unsigned(15 downto 0) := (others => '0');
    signal crc_errs, proto_errs    : unsigned(15 downto 0) := (others => '0');
    signal mode      : unsigned(2 downto 0) := (others => '0');
    signal oled_ev   : std_logic_vector(N_RATES - 1 downto 0);
    signal rates     : t_rates(0 to N_RATES - 1);
    -- bus view: what each decoder makes of the line
    signal t_state   : std_logic_vector(3 downto 0);
    signal t_in_data, t_octet_stb, t_sym_stb : std_logic;
    signal t_octet   : std_logic_vector(7 downto 0);
    signal c_state   : std_logic_vector(4 downto 0);
    signal c_in_data, c_byte_stb, c_bit_stb, c_bit_stuff : std_logic;
    signal c_byte    : std_logic_vector(7 downto 0);
    signal c_fld, c_fld_stb : std_logic;
    signal c_fld_val : std_logic_vector(31 downto 0);
    signal c_fld_nd  : std_logic_vector(3 downto 0);
    signal sc_in_fld, sc_fld_stb : std_logic;
    signal sc_state  : std_logic_vector(4 downto 0);
    signal sc_in_data, sc_byte_stb, sc_tick, sc_tick_red : std_logic;
    signal sc_byte   : std_logic_vector(7 downto 0);
    -- the game (vga_rally)
    signal msg_start : std_logic;
    signal px_x, px_y : unsigned(11 downto 0);
    signal px_frame, game_on : std_logic;
    signal game_rgb  : std_logic_vector(11 downto 0);
    -- the terminal
    constant TERM_S    : positive := VMODES(G_VMODE).h_act / 640;
    function term_rows_f return positive is
        variable r : positive := VMODES(G_VMODE).v_act / (16 * TERM_S);
    begin
        if r > 32 then return 32; else return r; end if;
    end function;
    constant TERM_ROWS : positive := term_rows_f;
    signal can_pos   : std_logic;
    signal c_idle, c_ack_dom : std_logic;
    signal kb_key, ser_key, ser_raw, key : std_logic_vector(7 downto 0);
    signal kb_stb, ser_stb, ser_raw_stb, key_stb : std_logic;
    signal kb_dvorak : std_logic;
    signal t_we      : std_logic;
    signal t_addr    : std_logic_vector(11 downto 0);
    signal t_data, t_ch : std_logic_vector(7 downto 0);
    signal t_ch_stb  : std_logic;
    signal t_top, t_crow : std_logic_vector(4 downto 0);
    signal t_ccol    : std_logic_vector(6 downto 0);
    signal term_on, term_ack : std_logic;
    signal term_rgb  : std_logic_vector(11 downto 0);
    signal ktx_go, ktx_done, ktx_ok, ktx_dom, ktx_active : std_logic;
    signal ktx_id    : std_logic_vector(10 downto 0);
    signal ktx_dlc    : std_logic_vector(3 downto 0);
    signal ktx_addr   : std_logic_vector(5 downto 0);
    signal ktx_data   : std_logic_vector(7 downto 0);
    signal ovl_on    : std_logic;
    signal n_sof, n_good, n_err, n_nak, n_ackd : unsigned(31 downto 0) := (others => '0');
    signal ack_d     : std_logic := '0';
    signal tx_why    : std_logic_vector(15 downto 0);
    signal t_stats   : std_logic_vector(255 downto 0);
    signal kb_raw    : std_logic_vector(63 downto 0);
    signal plot_on, plot_clr, smp_stb, lab_we, plot_area : std_logic;
    signal sc_fade   : std_logic_vector(2 downto 0);
    -- CAN decoder settings and the pulse meter (terminal: /r, /m)
    signal rx_nsp    : std_logic_vector(8 downto 0);
    signal rx_filt   : std_logic_vector(1 downto 0);
    signal rx_catch  : std_logic;
    signal rx_hold   : std_logic_vector(2 downto 0);
    signal rx_win    : std_logic_vector(1 downto 0);
    signal m_snap    : std_logic;
    signal m_hist    : std_logic_vector(407 downto 0);
    signal s_rx, s_rxn : std_logic_vector(7 downto 0);
    -- the 1 ns recording (terminal: /x)
    signal x_id      : std_logic_vector(11 downto 0);
    signal x_arm, x_done : std_logic;
    signal x_trig    : std_logic := '0';
    signal x_addr    : std_logic_vector(7 downto 0);
    signal x_data    : std_logic_vector(15 downto 0);
    signal sc_clear  : std_logic;
    signal smp       : std_logic_vector(127 downto 0);
    signal lab_addr, lab_data : std_logic_vector(7 downto 0);
    signal pstats    : std_logic_vector(383 downto 0);
    signal plot_rgb  : std_logic_vector(11 downto 0);
    signal ovl_rgb   : std_logic_vector(11 downto 0);
    signal pclk      : std_logic;
    signal disp_val  : std_logic_vector(15 downto 0);
    signal disp_dp   : std_logic_vector(3 downto 0);
    signal disp_pair : std_logic;

    -- timing-jitter SQI+ (one result per transmission)
    signal clk_fast, clk_f90, clk_div, clk_locked : std_logic;
    signal rx_p, rxn_p : std_logic;                   -- receiver pins after the ISERDES pass-through
    signal sqi       : unsigned(4 downto 0);
    signal sqi_valid, var_valid : std_logic;
    signal var_x256  : unsigned(19 downto 0);
    signal sqi_last  : unsigned(4 downto 0) := (others => '0');
    signal sqi_min_acc, sqi_min_1s : unsigned(4 downto 0) := (others => '1');
    signal sqi_var   : unsigned(15 downto 0) := (others => '0');
begin
    u_clk : entity work.clk_gen
        generic map (G_SIM => G_SIM)
        port map (clk_in => clk, clk_fast => clk_fast, clk_f90 => clk_f90, clk_div => clk_div, locked => clk_locked);

    u_sqi : entity work.t1s_sqi
        generic map (G_SIM => G_SIM, FLOOR2_X256 => SQI_FLOOR2_X256)
        port map (clk => clk, clk_fast => clk_fast, clk_f90 => clk_f90, clk_div => clk_div,
                  rx_i => ja1_rx, rxn_i => ja10_rxn, rx_o => rx_p, rxn_o => rxn_p,
                  s_rx_o => s_rx, s_rxn_o => s_rxn,
                  sqi => sqi, sqi_valid => sqi_valid, var_x256 => var_x256, var_valid => var_valid,
                  edge_dbg => open);

    sel_id <= resize(unsigned(sw(15 downto 12)), 8);

    u_mon : entity work.t1s_monitor
        port map (
            clk => clk, rx_i => rx_p, rxn_i => rxn_p, sel_id => sel_id,
            ev_beacon => ev_beacon, ev_commit => ev_commit, ev_ssd => ev_ssd,
            ev_sfd => ev_sfd, ev_esd_ok => ev_esd_ok, ev_esd_err => ev_esd_err,
            ev_esd_jab => ev_esd_jab, ev_burst => ev_burst, ev_crc_err => ev_crc_err,
            ev_runt => ev_runt, ev_proto_err => ev_proto_err, ev_hb => ev_hb,
            ev_node => ev_node, carrier => carrier, in_packet => in_packet,
            plca_synced => plca_synced, to_mark => t_to_mark, tx_id => tx_id, frame_octets => frame_octets,
            dbg_state => t_state, in_data => t_in_data, octet => t_octet, octet_stb => t_octet_stb,
            sym_stb => t_sym_stb);

    -- ---- which bus is it, and the CAN FD decoder ---------------------------
    u_det : entity work.proto_detect
        port map (clk => clk, rx_i => rx_p, rxn_i => rxn_p, mode_can => det_can, can_rxd => det_rxd, can_pos => can_pos);

    -- ---- tap or CAN Pmod -------------------------------------------------------
    -- The decoder below reads the interface in use and a second one watches the other
    -- for frames with a good CRC. can_src picks: the CAN Pmod whenever it is running.
    u_src : entity work.can_src
        generic map (HOLD_CLKS => G_PMOD_HOLD)
        port map (clk => clk, main_good => main_good, watch_good => watch_good, t1s_good => t1s_good,
                  use_pmod => use_pmod, restart => src_restart);

    mode_can <= det_can or use_pmod;
    can_rxd  <= jc10_rxd when use_pmod = '1' else det_rxd;
    w_rxd    <= det_rxd  when use_pmod = '1' else jc10_rxd;
    c_en     <= mode_can and not src_restart;
    w_en     <= not src_restart;

    -- a decoder raises ack_dom in the ACK slot of a frame whose CRC it found good,
    -- acknowledged or not: that is a good frame here
    process (clk)
    begin
        if rising_edge(clk) then
            c_ack_q <= c_ack_dom;
            w_ack_q <= w_ack_dom;
        end if;
    end process;
    main_good  <= c_ack_dom and not c_ack_q;
    watch_good <= w_ack_dom and not w_ack_q;
    t1s_good   <= ev_beacon or ev_esd_ok;

    u_watch : entity work.canfd_rx
        port map (
            clk => clk, en => w_en, rxd => w_rxd, ack_dom => w_ack_dom,
            cfg_nsp => unsigned(rx_nsp), cfg_filt => unsigned(rx_filt), cfg_catch => rx_catch,
            cfg_hold => unsigned(rx_hold), cfg_win => unsigned(rx_win));

    u_can : entity work.canfd_rx
        port map (
            clk => clk, en => c_en, rxd => can_rxd,
            ev_sof => c_sof, ev_arb => c_arb, ev_fdf => c_fdf, ev_brs => c_brs, ev_esi => c_esi,
            ev_ack => c_ack, ev_nak => c_nak, ev_ok => c_ok, ev_ovl => c_ovl,
            ev_crc_err => c_crc, ev_stuff_err => c_stuff, ev_form_err => c_form,
            busy => c_busy, data_phase => c_fast, id => c_id, ide => c_ide,
            fdf => open, brs => open, dlc => open,
            dbg_state => c_state, in_data => c_in_data, rx_byte => c_byte, rx_byte_stb => c_byte_stb,
            bit_stb => c_bit_stb, bit_stuff => c_bit_stuff,
            fld => c_fld, fld_val => c_fld_val, fld_nd => c_fld_nd, fld_stb => c_fld_stb,
            idle => c_idle, ack_dom => c_ack_dom,
            cfg_nsp => unsigned(rx_nsp), cfg_filt => unsigned(rx_filt), cfg_catch => rx_catch,
            cfg_hold => unsigned(rx_hold), cfg_win => unsigned(rx_win));

    -- how long the short pulses are (1 ns samples, in their clock domain)
    u_meter : entity work.can_meter
        port map (clk => clk_div, s_rx => s_rx, s_rxn => s_rxn, can_pos => can_pos, snap => m_snap, hist => m_hist);

    -- the tap at 1 ns, from the bit-rate switch of a frame the terminal asked for
    process (clk)
    begin
        if rising_edge(clk) then
            if c_brs = '1' and (x_id(11) = '1' or (c_ide = '0' and c_id(28 downto 18) = x_id(10 downto 0))) then
                x_trig <= not x_trig;
            end if;
        end if;
    end process;
    u_snap : entity work.tap_snap
        port map (clk => clk_div, s_rx => s_rx, s_rxn => s_rxn, arm => x_arm, trig => x_trig, done => x_done,
                  rclk => clk, raddr => x_addr, rdata => x_data);

    -- the four ID switches are compared with the low four bits of the identifier
    c_idlow <= c_id(3 downto 0) when c_ide = '1' else c_id(21 downto 18);

    -- ---- trigger conditions, index = switch -------------------------------
    t_cond(0)  <= ev_beacon;
    t_cond(1)  <= ev_commit;
    t_cond(2)  <= ev_ssd;
    t_cond(3)  <= ev_sfd;
    t_cond(4)  <= ev_esd_ok;
    t_cond(5)  <= ev_esd_err;
    t_cond(6)  <= ev_esd_jab;
    t_cond(7)  <= ev_burst;
    t_cond(8)  <= ev_crc_err;
    t_cond(9)  <= ev_proto_err or ev_runt;
    t_cond(10) <= '0';                      -- SW10 selects the pulse width
    t_cond(11) <= ev_node;
    t_any_err  <= ev_esd_err or ev_esd_jab or ev_crc_err or ev_proto_err or ev_runt;

    -- the same switches on a CAN bus; 4, 8 and 9 keep their meaning
    c_cond(0)  <= c_sof;
    c_cond(1)  <= c_fdf;
    c_cond(2)  <= c_brs;
    c_cond(3)  <= c_ack;
    c_cond(4)  <= c_ok;
    c_cond(5)  <= c_esi;
    c_cond(6)  <= c_nak;
    c_cond(7)  <= c_ovl;
    c_cond(8)  <= c_crc;
    c_cond(9)  <= c_stuff or c_form;
    c_cond(10) <= '0';
    c_cond(11) <= c_arb when c_idlow = sw(15 downto 12) else '0';
    c_any_err  <= c_crc or c_stuff or c_form or c_nak;

    activity <= c_busy when mode_can = '1' else carrier;
    slot13   <= (c_arb and c_ide) when mode_can = '1' else ev_hb;
    cond    <= c_cond when mode_can = '1' else t_cond;
    any_err <= c_any_err when mode_can = '1' else t_any_err;

    trig_hit <= '1' when (cond and sw(N_COND - 1 downto 0)) /= (cond'range => '0') else '0';

    u_trig_short : entity work.pulse_stretch generic map (LEN => 10)   port map (clk, trig_hit, trig_short);
    u_trig_long  : entity work.pulse_stretch generic map (LEN => 100)  port map (clk, trig_hit, trig_long);
    ja2_trig0 <= trig_long when sw(10) = '1' else trig_short;

    u_trig1 : entity work.pulse_stretch generic map (LEN => 10) port map (clk, cond(0), ja3_trig1);
    process (clk)
    begin
        if rising_edge(clk) then
            if mode_can = '1' then ja4_trig2 <= c_fast; else ja4_trig2 <= t_to_mark; end if;
        end if;
    end process;
    u_trig3 : entity work.pulse_stretch generic map (LEN => 10) port map (clk, any_err,   ja7_trig3);

    -- The tap's RS-485 driver as a CAN transmitter: enabled for a dominant bit, off (bus
    -- released) for a recessive one. Its data pin sets which way it drives, to match the
    -- way dominant looks on this bus. Dominant bits come from the terminal's frames and,
    -- if switched on there, the acknowledge of other nodes' frames.
    -- With the CAN Pmod in use they go to its transceiver instead (low: dominant) and
    -- the tap's driver stays off.
    tx_dom <= ktx_dom or (c_ack_dom and term_ack and not ktx_active);
    process (clk)
    begin
        if rising_edge(clk) then
            ja8_de  <= mode_can and not use_pmod and tx_dom;
            ja9_txd <= can_pos;
            pm_txd  <= not (use_pmod and tx_dom);
            pm_led  <= use_pmod;
        end if;
    end process;
    jc3_stb <= '0';
    jc4_txd <= pm_txd;
    jc9_led <= pm_led;

    -- ---- LEDs ----------------------------------------------------------------
    g_led : for i in 0 to 9 generate
        u_s : entity work.pulse_stretch generic map (LEN => C_CLK_HZ / 20)   -- 50 ms
            port map (clk, cond(i), led_cond(i));
    end generate;
    u_led_car : entity work.pulse_stretch generic map (LEN => C_CLK_HZ / 20)
        port map (clk, activity, led_carrier);

    led(9 downto 0)   <= led_cond;
    led(10)           <= blink when mode_can = '1' else plca_synced;   -- blinking: CAN mode
    led(11)           <= led_carrier;
    led(15 downto 12) <= c_idlast when mode_can = '1' else std_logic_vector(tx_id(3 downto 0));

    -- ---- buttons -------------------------------------------------------------
    process (clk)
    begin
        if rising_edge(clk) then
            ms_tick <= '0';
            if ms_cnt = C_CLK_HZ / 1000 - 1 then
                ms_cnt  <= (others => '0');
                ms_tick <= '1';
            else
                ms_cnt <= ms_cnt + 1;
            end if;
            btn_s0 <= btnC & btnU & btnD & btnL & btnR;
            btn_s1 <= btn_s0;
            btn_press <= (others => '0');
            if ms_tick = '1' then
                btn_q    <= btn_s1;
                btn_prev <= btn_q;
                btn_press <= btn_q and not btn_prev;
            end if;
        end if;
    end process;

    -- ---- statistics and display ------------------------------------------------
    process (clk)
    begin
        if rising_edge(clk) then
            sec_tick <= '0';
            if sec_cnt = C_CLK_HZ - 1 then
                sec_cnt  <= (others => '0');
                sec_tick <= '1';
            else
                sec_cnt <= sec_cnt + 1;
            end if;

            if sec_tick = '1' then
                blink <= not blink;
            end if;
            if c_arb = '1' then
                c_idlast <= c_idlow;
            end if;

            if sec_tick = '1' then
                frames_ps  <= frames_acc;
                beacons_ps <= beacons_acc;
                frames_acc  <= (others => '0');
                beacons_acc <= (others => '0');
            else
                if cond(4) = '1' and frames_acc /= 65535 then      -- good frames
                    frames_acc <= frames_acc + 1;
                end if;
                if cond(0) = '1' and beacons_acc /= 65535 then     -- beacons (T1S) / frame starts (CAN)
                    beacons_acc <= beacons_acc + 1;
                end if;
            end if;

            if btn_press(4) = '1' then          -- btnC: reset counters
                crc_errs   <= (others => '0');
                proto_errs <= (others => '0');
            else
                if cond(8) = '1' and crc_errs /= 65535 then
                    crc_errs <= crc_errs + 1;
                end if;
                if cond(9) = '1' and proto_errs /= 65535 then
                    proto_errs <= proto_errs + 1;
                end if;
            end if;

            if btn_press(3) = '1' then          -- btnU
                if mode = N_MODES - 1 then mode <= (others => '0'); else mode <= mode + 1; end if;
            elsif btn_press(2) = '1' then       -- btnD
                if mode = 0 then mode <= to_unsigned(N_MODES - 1, 3); else mode <= mode - 1; end if;
            end if;

            -- SQI+: last transmission, and the worst of the last second
            if sqi_valid = '1' and mode_can = '0' then
                sqi_last <= sqi;
                if sqi < sqi_min_acc then
                    sqi_min_acc <= sqi;
                end if;
            end if;
            if var_valid = '1' then
                if var_x256(19 downto 16) /= 0 then
                    sqi_var <= (others => '1');
                else
                    sqi_var <= var_x256(15 downto 0);
                end if;
            end if;
            if sec_tick = '1' then
                sqi_min_1s  <= sqi_min_acc;
                sqi_min_acc <= (others => '1');
            end if;
        end if;
    end process;

    with mode select disp_val <=
        std_logic_vector(frames_ps)  when "000",  -- good frames per second
        std_logic_vector(beacons_ps) when "001",  -- beacons per second
        std_logic_vector(crc_errs)   when "010",  -- CRC errors since reset
        std_logic_vector(proto_errs) when "011",  -- protocol errors since reset
        "000" & std_logic_vector(sqi_min_1s) & "000" & std_logic_vector(sqi_last) when "100",  -- SQI+ worst/1 s, last
        std_logic_vector(sqi_var)    when others; -- jitter variance S*256/N of the last transmission
    disp_pair <= '1' when mode = 4 else '0';      -- two two-digit numbers
    disp_dp <= "0001" when mode = 0 else
               "0010" when mode = 1 else
               "0100" when mode = 2 else
               "1000" when mode = 3 else
               "0011" when mode = 4 else
               "1100";

    u_seg : entity work.seg7
        port map (clk => clk, value => disp_val, pair => disp_pair, dp => disp_dp, seg => seg, dp_o => dp, an => an);

    -- ---- OLED status screen (Pmod JB) -------------------------------------------
    -- slot 13: heartbeat runs (T1S) / frames with an extended identifier (CAN)
    oled_ev <= slot13 & any_err & trig_hit & cond(11) & cond(9 downto 0);

    u_oled : entity work.oled_status
        generic map (CLKS_PER_MS => OLED_CLKS_PER_MS, SPI_DIV => OLED_SPI_DIV)
        port map (clk => clk, sec_tick => sec_tick, sw => sw, plca_synced => plca_synced, mode_can => mode_can,
                  events => oled_ev, sqi_last => sqi_last, sqi_min => sqi_min_1s, frame => open, rates_o => rates,
                  cs_n => jb1_cs, mosi => jb2_mosi, sck => jb4_sck, dc => jb7_dc,
                  res_n => jb8_res, vccen => jb9_vccen, pmoden => jb10_pmoden);

    -- ---- VGA status screen --------------------------------------------------------
    -- Easter egg: all switches up and a motor on the bus, see vga_rally
    msg_start <= c_sof when mode_can = '1' else ev_sfd;
    u_game : entity work.vga_rally
        generic map (H_ACT => VMODES(G_VMODE).h_act, V_ACT => VMODES(G_VMODE).v_act, SCALE => VMODES(G_VMODE).scale,
                     FPS => VMODES(G_VMODE).fps, WIN_CLKS => C_CLK_HZ / 2)
        port map (clk => clk, sw => sw, mode_can => mode_can, byte => sc_byte, byte_stb => sc_byte_stb,
                  frame_start => msg_start, frame_ok => cond(4), can_id => c_id(28 downto 18), can_ide => c_ide,
                  pclk => pclk, px_x => px_x, px_y => px_y, px_frame => px_frame, rgb => game_rgb, on_o => game_on);

    -- the bus view shows the decoder of the bus in use
    sc_state    <= c_state     when mode_can = '1' else '0' & t_state;
    sc_in_data  <= c_in_data   when mode_can = '1' else t_in_data;
    sc_byte     <= c_byte      when mode_can = '1' else t_octet;
    sc_byte_stb <= c_byte_stb  when mode_can = '1' else t_octet_stb;
    sc_tick     <= c_bit_stb   when mode_can = '1' else t_sym_stb;
    sc_tick_red <= c_bit_stuff when mode_can = '1' else '0';
    sc_in_fld   <= c_fld and mode_can;          -- CAN identifier and CRC, shown like the bytes
    sc_fld_stb  <= c_fld_stb and mode_can;
    -- its line trace: the tap's two receivers, or the CAN Pmod's RXD drawn as "line positive"
    v_rx  <= '1'      when use_pmod = '1' else rx_p;
    v_rxn <= jc10_rxd when use_pmod = '1' else rxn_p;

    u_vclk : entity work.vga_clk
        generic map (G_SIM => G_SIM, MODE => G_VMODE)
        port map (clk_in => clk, pclk => pclk, locked => open);

    u_vga : entity work.vga_status
        generic map (MODE => G_VMODE, CLK_HZ => C_CLK_HZ, SC_RING_AW => G_SC_RING_AW)
        port map (clk => clk, sw => sw, plca_synced => plca_synced, mode_can => mode_can,
                  rates => rates, sqi_last => sqi_last, sqi_min => sqi_min_1s, sqi => sqi, sqi_valid => sqi_valid,
                  ev_good => cond(4), ev_start => cond(0), ev_err => any_err, activity => activity,
                  faster => btn_press(0), slower => btn_press(1), hold => '0',     -- BTNR, BTNL
                  sc_rx => v_rx, sc_rxn => v_rxn, sc_state => sc_state, sc_in_data => sc_in_data,
                  sc_byte => sc_byte, sc_byte_stb => sc_byte_stb, sc_tick => sc_tick, sc_tick_red => sc_tick_red,
                  sc_in_fld => sc_in_fld, sc_fld_val => c_fld_val, sc_fld_nd => c_fld_nd, sc_fld_stb => sc_fld_stb,
                  sc_trig => trig_hit, sc_fade => sc_fade, sc_clear => sc_clear,
                  px_x => px_x, px_y => px_y, px_frame => px_frame, ovl_on => ovl_on, ovl_rgb => ovl_rgb,
                  pclk => pclk, vga_r => vga_r, vga_g => vga_g, vga_b => vga_b, vga_hs => vga_hs, vga_vs => vga_vs);

    -- ---- terminal (see term.vhd) ----------------------------------------------------
    u_kbd : entity work.ps2_kbd
        port map (clk => clk, ps2_clk => ps2_clk, ps2_data => ps2_data, dvorak => kb_dvorak, key => kb_key, key_stb => kb_stb, raw => kb_raw);
    u_uart : entity work.uart
        generic map (CLK_HZ => C_CLK_HZ, BAUD => UART_BAUD, FIFO_AW => 13)
        port map (clk => clk, rxd => uart_rxd, txd => uart_txd, rx => ser_raw, rx_stb => ser_raw_stb,
                  tx => t_ch, tx_stb => t_ch_stb);
    u_ansi : entity work.ansi_keys
        generic map (GAP => TERM_CLK_HZ / 50)
        port map (clk => clk, rx => ser_raw, rx_stb => ser_raw_stb, key => ser_key, key_stb => ser_stb);
    key     <= kb_key when kb_stb = '1' else ser_key;
    key_stb <= kb_stb or ser_stb;

    u_term : entity work.term
        generic map (CLK_HZ => TERM_CLK_HZ, ROWS => TERM_ROWS, DEF_NSP => G_RX_NSP, DEF_FILT => G_RX_FILT,
                     DEF_CATCH => G_RX_CATCH, DEF_HOLD => G_RX_HOLD, DEF_WIN => G_RX_WIN)
        port map (clk => clk, key => key, key_stb => key_stb,
                  scr_we => t_we, scr_addr => t_addr, scr_data => t_data,
                  top_row => t_top, cur_row => t_crow, cur_col => t_ccol, on_o => term_on,
                  out_ch => t_ch, out_stb => t_ch_stb,
                  mode_can => mode_can, use_pmod => use_pmod, rx_byte => c_byte, rx_byte_stb => c_byte_stb, rx_sof => c_sof, rx_ok => c_ok,
                  rx_id => c_id(28 downto 18), rx_ide => c_ide,
                  tx_go => ktx_go, tx_id => ktx_id, tx_dlc => ktx_dlc, tx_addr => ktx_addr, tx_data => ktx_data,
                  tx_done => ktx_done, tx_ok => ktx_ok, ack_en => term_ack, dvorak => kb_dvorak,
                  plot_on => plot_on, plot_clr => plot_clr, smp => smp, smp_stb => smp_stb,
                  lab_we => lab_we, lab_addr => lab_addr, lab_data => lab_data, pstats => pstats, stats => t_stats,
                  fade => sc_fade, fade_clr => sc_clear,
                  rx_nsp => rx_nsp, rx_filt => rx_filt, rx_catch => rx_catch, rx_hold => rx_hold, rx_win => rx_win, m_snap => m_snap, m_hist => m_hist,
                  x_id => x_id, x_arm => x_arm, x_done => x_done, x_addr => x_addr, x_data => x_data);

    u_tx : entity work.canfd_tx
        port map (clk => clk, en => mode_can, rxd => can_rxd, bus_idle => c_idle,
                  go => ktx_go, id => ktx_id, dlc => ktx_dlc, d_addr => ktx_addr, d_in => ktx_data,
                  busy => open, active => ktx_active, done => ktx_done, ok => ktx_ok, dom => ktx_dom, why => tx_why);

    u_vterm : entity work.vga_term
        generic map (H_ACT => VMODES(G_VMODE).h_act, V_ACT => VMODES(G_VMODE).v_act, ROWS => TERM_ROWS)
        port map (clk => clk, scr_we => t_we, scr_addr => t_addr, scr_data => t_data,
                  top_row => t_top, cur_row => t_crow, cur_col => t_ccol,
                  pclk => pclk, px_x => px_x, px_y => px_y, px_frame => px_frame, rgb => term_rgb);

    -- counts for the terminal's /b
    process (clk)
    begin
        if rising_edge(clk) then
            ack_d <= c_ack_dom and term_ack and not ktx_active;
            if c_sof = '1' then n_sof <= n_sof + 1; end if;
            if c_ok = '1' then n_good <= n_good + 1; end if;
            if (c_crc or c_stuff or c_form) = '1' then n_err <= n_err + 1; end if;
            if c_nak = '1' then n_nak <= n_nak + 1; end if;
            if (c_ack_dom and term_ack and not ktx_active) = '1' and ack_d = '0' then n_ackd <= n_ackd + 1; end if;
        end if;
    end process;
    t_stats <= std_logic_vector(n_sof) & std_logic_vector(n_good) & std_logic_vector(n_err) & std_logic_vector(n_nak)
               & std_logic_vector(n_ackd) & x"0000" & tx_why & kb_raw;

    u_plot : entity work.vga_plot
        generic map (H_ACT => VMODES(G_VMODE).h_act, V_ACT => VMODES(G_VMODE).v_act,
                     H_TOT => VMODES(G_VMODE).h_act + VMODES(G_VMODE).h_fp + VMODES(G_VMODE).h_sync + VMODES(G_VMODE).h_bp,
                     ROWS => TERM_ROWS)
        port map (clk => clk, clear => plot_clr, smp => smp, smp_stb => smp_stb,
                  lab_we => lab_we, lab_addr => lab_addr, lab_data => lab_data, stats => pstats,
                  pclk => pclk, px_x => px_x, px_y => px_y, px_frame => px_frame, rgb => plot_rgb, area => plot_area);

    -- the terminal goes over the status screen and the game, and the plot over the
    -- upper rows of the terminal
    ovl_on  <= term_on or game_on;
    ovl_rgb <= plot_rgb when term_on = '1' and plot_on = '1' and plot_area = '1' else
               term_rgb when term_on = '1' else game_rgb;
end architecture rtl;
