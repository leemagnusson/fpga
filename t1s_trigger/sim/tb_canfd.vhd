-- Testbench for the CAN FD side of the trigger monitor.
--
-- Two CTU CAN FD controllers (third_party/CTU-CAN-FD, an independent, full
-- implementation) form a real little bus: node A sends, node B receives and
-- acknowledges. The monitor only listens. So every frame, stuff bit and CRC
-- the decoder has to agree with was produced by someone else's logic.
--
--   node A --tx--+
--                +-- wired-AND bus --+--> both nodes' rx
--   node B --tx--+                   +--> tap receiver model --> canfd_rx (core alone)
--                                    |                      +--> top (autodetect, triggers)
--                                    +--> CAN Pmod model (a transceiver's RXD) --> top, connector JC
--
-- The receiver model turns dominant into one of the two Pmod receiver outputs
-- going low, and lets go of it late (RX_LATE_NS), which is what the low RS-485
-- thresholds do with a slow recessive edge.
--
-- Bit rates: 1 Mbit/s nominal (75 % sample point, NOM_SP_TQ), 8 Mbit/s data phase (70 %).
-- The defaults are what a real bus showed: 75 % nodes, release 80 ns late.
-- Other buses:
--   -gRX_LATE_NS=4 -gBOUNCE_NS=17   a fast transmitter on a bus that rings, as measured: the tap sees
--                                   the bus let go 4 ns after the bit, for 6 ns, then 17 ns of dominant
--                                   again. Needs cfg_win 0 (the default)
--   -gRX_LATE_NS=118 -gCATCH=1 -gWIN=2   only 7 ns of a lone recessive data bit are left, which the
--                                   decoder has to catch between two clock edges
--   -gNOTCH_NS=6                    6 ns of recessive 20 ns after every edge to dominant (a reflection;
--                                   cfg_hold)
-- Prints "TB PASSED" and stops, or fails an assertion. Needs the CTU core in
-- library ctu_can_fd_rtl (see sim/run_canfd.sh).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.finish;

library ctu_can_fd_rtl;
use ctu_can_fd_rtl.can_types_pkg.all;

entity tb_canfd is
    generic (
        RX_LATE_NS : natural := 80;    -- extra delay of the tap receiver on dominant -> recessive, ns
        NOM_SP_TQ  : natural := 15;    -- the nodes' nominal sample point in 50 ns quanta of 20 (15: 75 %)
        -- the decoder's run-time settings, for the core alone and as the top level's power-up values
        CATCH      : natural range 0 to 1 := 0;     -- catch recessive pulses shorter than a clock
        FILT       : natural range 1 to 3 := 2;     -- edge filter
        NSP        : natural := 130;                -- nominal sample point, half clocks
        HOLD       : natural range 0 to 7 := 5;     -- no recessive for this many clocks after a falling edge
        WIN        : natural range 0 to 2 := 0;     -- recessive this many clocks after a bit still counts for it
        -- a reflection: NOTCH_NS of recessive at the tap, NOTCH_AT_NS after every edge to dominant (0: none)
        NOTCH_NS    : natural := 0;
        NOTCH_AT_NS : natural := 20;
        -- ringing: after the tap sees the bus let go it sees 6 ns of recessive, then BOUNCE_NS of dominant
        -- again, and only then recessive (0: none)
        BOUNCE_NS   : natural := 0
    );
end entity tb_canfd;

architecture sim of tb_canfd is
    constant RX_LATE : time := RX_LATE_NS * 1 ns;

    signal clk    : std_logic := '0';         -- 100 MHz, the monitor
    signal clkc   : std_logic := '0';         -- 160 MHz + 0.3 %, the CAN nodes
    signal rst_n  : std_logic := '0';
    signal done   : boolean := false;

    -- register access, one per node
    type t_reg is record
        data : std_logic_vector(31 downto 0);
        adr  : std_logic_vector(15 downto 0);
        wr   : std_logic;
    end record;
    constant REG_IDLE : t_reg := ((others => '0'), (others => '0'), '0');
    signal ra, rb : t_reg := REG_IDLE;

    signal txa, txb, rxa, rxb : std_logic := '1';
    signal bus_lvl   : std_logic := '1';      -- '0' dominant
    signal force_dom : std_logic := '0';      -- a disturbance on the real bus
    signal mon_flip  : std_logic := '0';      -- a bit error only the monitor sees
    signal line_dom  : std_logic := '0';      -- what the tap receivers see
    signal notch     : std_logic := '0';      -- ... less this
    signal swap      : std_logic := '0';      -- CANH/CANL swapped at the tap
    signal t1s_mode  : std_logic := '0';      -- drive the pins like a T1S bus instead
    signal t1s_rx, t1s_rxn : std_logic := '1';
    signal pin_rx, pin_rxn : std_logic;
    signal mon_rxd   : std_logic;
    -- the CAN Pmod on JC: a TCAN3414's RXD (55 ns behind the bus, typical in its data sheet)
    signal pmod_on   : std_logic := '0';      -- plugged in
    signal tap_off   : std_logic := '0';      -- the tap shows nothing
    signal pm_rxd, pm_txd, pm_led : std_logic;
    signal n_ptx     : natural := 0;
    -- can_src alone, for the way back to a 10BASE-T1S bus
    signal s_main, s_watch, s_t1s : std_logic := '0';
    signal s_use, s_restart : std_logic;

    -- the decoder alone
    signal ev_sof, ev_arb, ev_fdf, ev_brs, ev_esi, ev_ack, ev_nak, ev_ok, ev_ovl,
           ev_crc_err, ev_stuff_err, ev_form_err : std_logic;
    signal busy, data_phase, c_ide, c_fdf, c_brs : std_logic;
    signal c_id  : std_logic_vector(28 downto 0);
    signal c_dlc : std_logic_vector(3 downto 0);
    signal n_sof, n_arb, n_fdf, n_brs, n_esi, n_ack, n_nak, n_ok, n_ovl,
           n_crc, n_stuff, n_form : natural := 0;

    -- the whole design
    signal sw   : std_logic_vector(15 downto 0) := (others => '0');
    signal led  : std_logic_vector(15 downto 0);
    signal seg  : std_logic_vector(6 downto 0);
    signal dp   : std_logic;
    signal an   : std_logic_vector(3 downto 0);
    signal trig0, trig1, trig2, trig3 : std_logic;
    signal n_trig0, n_trig1 : natural := 0;
    signal n_fast_seen : natural := 0;        -- TRIG2 found high inside a data phase

    signal errors : natural := 0;

    type t_bytes is array (natural range <>) of std_logic_vector(7 downto 0);
begin
    clk  <= not clk after 5 ns when not done else '0';
    -- the nodes' clock is 0.3 % fast, so the monitor has to follow their edges to stay in step
    clkc <= not clkc after 3116 ps when not done else '0';

    -- ---- the two CAN nodes ---------------------------------------------------
    node_a : entity ctu_can_fd_rtl.ctu_can_fd_top
        port map (
            clk_sys => clkc, rst_n => rst_n, rst_n_out => open, scan_mode => '0',
            data_in => ra.data, data_out => open, adress => ra.adr,
            scs => '1', srd => '0', swr => ra.wr, sbe => "1111",
            int => open, can_tx => txa, can_rx => rxa, test_probe => open,
            timestamp => (others => '0'));

    node_b : entity ctu_can_fd_rtl.ctu_can_fd_top
        port map (
            clk_sys => clkc, rst_n => rst_n, rst_n_out => open, scan_mode => '0',
            data_in => rb.data, data_out => open, adress => rb.adr,
            scs => '1', srd => '0', swr => rb.wr, sbe => "1111",
            int => open, can_tx => txb, can_rx => rxb, test_probe => open,
            timestamp => (others => '0'));

    -- ---- the bus and the tap ---------------------------------------------------
    bus_lvl <= transport (txa and txb and not force_dom) after 5 ns;
    rxa <= transport bus_lvl after 5 ns;
    rxb <= transport bus_lvl after 8 ns;

    process (bus_lvl)
    begin
        if bus_lvl = '0' then
            line_dom <= transport '1' after 8 ns;
        elsif BOUNCE_NS = 0 then
            line_dom <= transport '0' after 8 ns + RX_LATE;
        else
            line_dom <= transport '0' after 8 ns + RX_LATE, '1' after 14 ns + RX_LATE,
                                  '0' after 14 ns + RX_LATE + BOUNCE_NS * 1 ns;
        end if;
    end process;

    process (bus_lvl)
    begin
        if bus_lvl = '0' and NOTCH_NS /= 0 then
            notch <= transport '1' after 8 ns + NOTCH_AT_NS * 1 ns, '0' after 8 ns + (NOTCH_AT_NS + NOTCH_NS) * 1 ns;
        end if;
    end process;

    mon_rxd <= not ((line_dom and not notch) xor mon_flip);
    pin_rxn <= t1s_rxn when t1s_mode = '1' else '1' when tap_off = '1' else mon_rxd when swap = '0' else '1';
    pin_rx  <= t1s_rx  when t1s_mode = '1' else '1' when tap_off = '1' else mon_rxd when swap = '1' else '1';
    pm_rxd  <= transport (bus_lvl or not pmod_on) after 55 ns;
    process (pm_txd) begin if falling_edge(pm_txd) then n_ptx <= n_ptx + 1; end if; end process;

    dut_src : entity work.can_src
        generic map (HOLD_CLKS => 100)
        port map (clk => clk, main_good => s_main, watch_good => s_watch, t1s_good => s_t1s,
                  use_pmod => s_use, restart => s_restart);

    -- ---- devices under test -----------------------------------------------------
    dut_core : entity work.canfd_rx
        port map (
            clk => clk, en => '1', rxd => mon_rxd,
            ev_sof => ev_sof, ev_arb => ev_arb, ev_fdf => ev_fdf, ev_brs => ev_brs, ev_esi => ev_esi,
            ev_ack => ev_ack, ev_nak => ev_nak, ev_ok => ev_ok, ev_ovl => ev_ovl,
            ev_crc_err => ev_crc_err, ev_stuff_err => ev_stuff_err, ev_form_err => ev_form_err,
            busy => busy, data_phase => data_phase, id => c_id, ide => c_ide,
            fdf => c_fdf, brs => c_brs, dlc => c_dlc,
            cfg_nsp => to_unsigned(NSP, 9), cfg_filt => to_unsigned(FILT, 2),
            cfg_catch => std_logic(to_unsigned(CATCH, 1)(0)), cfg_hold => to_unsigned(HOLD, 3),
            cfg_win => to_unsigned(WIN, 2));

    dut_top : entity work.top
        generic map (G_SIM => true, G_VMODE => 0, G_RX_NSP => NSP / 2, G_RX_FILT => FILT, G_RX_CATCH => CATCH,
                     G_RX_HOLD => HOLD, G_RX_WIN => WIN, G_PMOD_HOLD => 50_000)
        port map (
            clk => clk, sw => sw, led => led,
            btnC => '0', btnU => '0', btnD => '0', btnL => '0', btnR => '0',
            seg => seg, dp => dp, an => an,
            ja1_rx => pin_rx, ja2_trig0 => trig0, ja3_trig1 => trig1,
            ja4_trig2 => trig2, ja7_trig3 => trig3, ja8_de => open, ja9_txd => open,
            ja10_rxn => pin_rxn,
            jc3_stb => open, jc4_txd => pm_txd, jc9_led => pm_led, jc10_rxd => pm_rxd);

    process (clk)
    begin
        if rising_edge(clk) then
            if ev_sof = '1'       then n_sof   <= n_sof + 1;   end if;
            if ev_arb = '1'       then n_arb   <= n_arb + 1;   end if;
            if ev_fdf = '1'       then n_fdf   <= n_fdf + 1;   end if;
            if ev_brs = '1'       then n_brs   <= n_brs + 1;   end if;
            if ev_esi = '1'       then n_esi   <= n_esi + 1;   end if;
            if ev_ack = '1'       then n_ack   <= n_ack + 1;   end if;
            if ev_nak = '1'       then n_nak   <= n_nak + 1;   end if;
            if ev_ok = '1'        then n_ok    <= n_ok + 1;    end if;
            if ev_ovl = '1'       then n_ovl   <= n_ovl + 1;   end if;
            if ev_crc_err = '1'   then n_crc   <= n_crc + 1;   end if;
            if ev_stuff_err = '1' then n_stuff <= n_stuff + 1; end if;
            if ev_form_err = '1'  then n_form  <= n_form + 1;  end if;
        end if;
    end process;

    process (trig0) begin if rising_edge(trig0) then n_trig0 <= n_trig0 + 1; end if; end process;
    process (trig1) begin if rising_edge(trig1) then n_trig1 <= n_trig1 + 1; end if; end process;

    -- TRIG2 must be high a little after every bit-rate switch the core reports
    process
    begin
        wait until rising_edge(clk) and ev_brs = '1';
        wait for 500 ns;
        if trig2 = '1' then n_fast_seen <= n_fast_seen + 1; end if;
    end process;

    stimulus : process
        alias top_mode_can is << signal dut_top.mode_can : std_logic >>;
        alias top_use_pmod is << signal dut_top.use_pmod : std_logic >>;

        procedure pulse(signal s : out std_logic) is
        begin
            wait until rising_edge(clk);
            s <= '1';
            wait until rising_edge(clk);
            s <= '0';
            wait until rising_edge(clk);
        end procedure;

        procedure check(name : string; actual, expected : integer) is
        begin
            if actual /= expected then
                report "CHECK FAILED: " & name & " = " & integer'image(actual) &
                       ", expected " & integer'image(expected) severity error;
                errors <= errors + 1;
                wait for 0 ns;
            end if;
        end procedure;

        function b2i(b : std_logic) return integer is
        begin
            if b = '1' then return 1; else return 0; end if;
        end function;

        function bool2i(b : boolean) return integer is
        begin
            if b then return 1; else return 0; end if;
        end function;

        procedure wr(node : character; adr : natural; d : std_logic_vector(31 downto 0)) is
        begin
            wait until rising_edge(clkc);
            if node = 'A' then
                ra <= (d, std_logic_vector(to_unsigned(adr, 16)), '1');
            else
                rb <= (d, std_logic_vector(to_unsigned(adr, 16)), '1');
            end if;
            wait until rising_edge(clkc);
            ra.wr <= '0'; rb.wr <= '0';
        end procedure;

        -- 1 Mbit/s: 50 ns quanta, 1 + 8 + PH1 + PH2 = 20, sampled after NOM_SP_TQ of them.
        -- 8 Mbit/s: 12.5 ns quanta, 1 + 3 + 3 + 3 = 10, sampled at 70 %.
        constant BTR    : std_logic_vector(31 downto 0) :=
            std_logic_vector(to_unsigned(2, 5) & to_unsigned(8, 8) & to_unsigned(20 - NOM_SP_TQ, 6)
                             & to_unsigned(NOM_SP_TQ - 9, 6) & to_unsigned(8, 7));
        constant BTR_FD : std_logic_vector(31 downto 0) :=
            std_logic_vector(to_unsigned(2, 5) & to_unsigned(2, 8) & '0' & to_unsigned(3, 5) & '0' & to_unsigned(3, 5) & '0' & to_unsigned(3, 6));
        -- MODE: FD on, receive buffer auto mode. SETTINGS: enable; node A also gives up after one attempt
        constant MODE_A   : std_logic_vector(31 downto 0) := x"00410210";
        constant MODE_B   : std_logic_vector(31 downto 0) := x"00400210";
        constant MODE_OFF : std_logic_vector(31 downto 0) := x"00000210";

        procedure setup(node : character; mode : std_logic_vector(31 downto 0)) is
        begin
            wr(node, 16#024#, BTR);
            wr(node, 16#028#, BTR_FD);
            wr(node, 16#004#, mode);
        end procedure;

        -- data patterns
        function payload(n : natural; kind : natural) return t_bytes is
            variable p : t_bytes(0 to 63) := (others => x"00");
        begin
            for i in 0 to 63 loop
                case kind is
                    when 0 => p(i) := x"00";
                    when 1 => p(i) := x"FF";
                    when 2 => p(i) := x"55";
                    when others => p(i) := std_logic_vector(to_unsigned((i * 37 + 11 * kind) mod 256, 8));
                end case;
            end loop;
            if kind = 4 and n >= 2 then p(n - 2) := x"55"; p(n - 1) := x"1F"; end if;   -- ends in five ones
            if kind = 5 and n >= 2 then p(n - 2) := x"55"; p(n - 1) := x"E0"; end if;   -- ends in five zeros
            return p;
        end function;

        function nbytes(dlc : natural; fd : boolean) return natural is
        begin
            if not fd then
                if dlc > 8 then return 8; else return dlc; end if;
            end if;
            case dlc is
                when 9 => return 12; when 10 => return 16; when 11 => return 20; when 12 => return 24;
                when 13 => return 32; when 14 => return 48; when 15 => return 64;
                when others => return dlc;
            end case;
        end function;

        -- load a frame into node A's transmit buffer 1 and start it
        procedure send(id : natural; ext, fd, brs, rtr : boolean; dlc, kind : natural) is
            variable ff : std_logic_vector(31 downto 0) := (others => '0');
            variable iw : std_logic_vector(31 downto 0) := (others => '0');
            variable p  : t_bytes(0 to 63);
            variable n  : natural;
        begin
            ff(3 downto 0) := std_logic_vector(to_unsigned(dlc, 4));
            if rtr then ff(5) := '1'; end if;
            if ext then ff(6) := '1'; end if;
            if fd  then ff(7) := '1'; end if;
            if brs then ff(9) := '1'; end if;
            if ext then
                iw(28 downto 0) := std_logic_vector(to_unsigned(id, 29));
            else
                iw(28 downto 18) := std_logic_vector(to_unsigned(id, 11));
            end if;
            n := nbytes(dlc, fd);
            p := payload(n, kind);
            wr('A', 16#100#, ff);
            wr('A', 16#104#, iw);
            wr('A', 16#108#, x"00000000");
            wr('A', 16#10C#, x"00000000");
            for w in 0 to (n + 3) / 4 - 1 loop
                wr('A', 16#110# + 4 * w, p(4 * w + 3) & p(4 * w + 2) & p(4 * w + 1) & p(4 * w));
            end loop;
            wr('A', 16#074#, x"00000102");          -- set ready, buffer 1
        end procedure;

        -- send one frame and check that the monitor decodes it as good
        procedure good(name : string; id : natural; ext, fd, brs, rtr : boolean; dlc, kind : natural) is
            variable ok0, sof0, brs0, fdf0 : natural;
            variable idv : std_logic_vector(28 downto 0);
            variable errs0 : natural;
        begin
            ok0 := n_ok; sof0 := n_sof; brs0 := n_brs; fdf0 := n_fdf;
            errs0 := n_crc + n_stuff + n_form + n_nak + n_ovl;
            send(id, ext, fd, brs, rtr, dlc, kind);
            wait until n_ok /= ok0 for 1 ms;
            wait for 4 us;                              -- into the intermission
            check(name & ": good frames", n_ok - ok0, 1);
            check(name & ": frame starts", n_sof - sof0, 1);
            check(name & ": errors", n_crc + n_stuff + n_form + n_nak + n_ovl - errs0, 0);
            check(name & ": FD frames", n_fdf - fdf0, bool2i(fd));
            check(name & ": rate switches", n_brs - brs0, bool2i(brs));
            if ext then
                idv := std_logic_vector(to_unsigned(id, 29));
            else
                idv := std_logic_vector(to_unsigned(id, 11)) & (17 downto 0 => '0');
            end if;
            check(name & ": id", to_integer(unsigned(c_id)), to_integer(unsigned(idv)));
            check(name & ": ide", b2i(c_ide), bool2i(ext));
            check(name & ": dlc", to_integer(unsigned(c_dlc)), dlc);
            check(name & ": data phase over", b2i(data_phase), 0);
            wait for 10 us;
        end procedure;

        variable ok0, crc0, stf0, frm0, nak0, t0, sof0 : natural;
    begin
        -- TRIG0 on good frames; ID switches = 3
        sw <= (4 => '1', 15 downto 12 => "0011", others => '0');
        wait for 100 ns;
        rst_n <= '1';
        wait for 200 ns;
        setup('A', MODE_A);
        setup('B', MODE_B);
        wait for 20 us;                                 -- both nodes need 11 recessive bits first
        check("power-up mode is T1S", b2i(top_mode_can), 0);

        -- ---- good frames of every shape -------------------------------------
        good("classic 0x555", 16#555#, false, false, false, false, 8, 2);
        check("mode is CAN after one frame", b2i(top_mode_can), 1);
        good("classic 0x123", 16#123#, false, false, false, false, 8, 3);
        check("top: good frames (first one spent on detection)", n_trig0, 1);
        check("top: ID low nibble on the LEDs", to_integer(unsigned(led(15 downto 12))), 3);
        good("classic extended", 16#1ABCDE5#, true, false, false, false, 3, 3);
        good("classic zeros", 16#000#, false, false, false, false, 8, 0);
        good("classic ones", 16#7EF#, false, false, false, false, 8, 1);
        good("classic remote", 16#321#, false, false, false, true, 4, 0);
        good("classic dlc 0", 16#0F0#, false, false, false, false, 0, 0);
        for k in 6 to 12 loop                           -- some of these end the CRC on a stuff bit
            good("classic pattern " & integer'image(k), 16#100# + k, false, false, false, false, 8, k);
        end loop;
        good("FD 12 no BRS", 16#2AA#, false, true, false, false, 9, 3);
        good("FD 64 BRS", 16#155#, false, true, true, false, 15, 3);
        good("FD 16 BRS extended zeros", 16#0000001#, true, true, true, false, 10, 0);
        good("FD 20 BRS ones", 16#7FF#, false, true, true, false, 11, 1);
        good("FD 0 BRS", 16#040#, false, true, true, false, 0, 0);
        good("FD 2 BRS ends 11111", 16#2A5#, false, true, true, false, 2, 4);
        good("FD 2 BRS ends 00000", 16#2A5#, false, true, true, false, 2, 5);
        good("FD 32 BRS", 16#3C3#, false, true, true, false, 13, 6);
        good("FD 48 BRS", 16#1F1F1F1#, true, true, true, false, 14, 7);
        good("FD 24 BRS zeros", 16#000#, false, true, true, false, 12, 0);
        good("FD 8 BRS", 16#701#, false, true, true, false, 8, 8);
        for k in 1 to 8 loop                            -- every short length, mixed patterns
            good("FD short " & integer'image(k), 16#400# + k, false, true, true, false, k, 8 + k);
        end loop;
        check("top: frame-start pulses on TRIG1", n_trig1, n_sof - 1);
        check("top: good-frame pulses on TRIG0", n_trig0, n_ok - 1);
        check("top: TRIG2 high in every data phase", n_fast_seen, n_brs);
        check("top: TRIG2 low between frames", b2i(trig2), 0);

        -- ---- a bit error only the monitor sees: CRC error, nothing else ------
        ok0 := n_ok; crc0 := n_crc; stf0 := n_stuff; frm0 := n_form;
        send(16#555#, false, false, false, false, 8, 2);
        wait until falling_edge(bus_lvl);               -- SOF
        wait for 27 us;                                 -- SOF + 19 header bits + 8 data bits: flip data bit 8
        mon_flip <= '1';
        wait for 1 us;
        mon_flip <= '0';
        wait for 200 us;
        check("flipped bit: CRC errors", n_crc - crc0, 1);
        check("flipped bit: good frames", n_ok - ok0, 0);
        check("flipped bit: stuff/form errors", n_stuff + n_form - stf0 - frm0, 0);

        -- ---- a disturbance on the bus: the sender raises an error flag -------
        ok0 := n_ok; stf0 := n_stuff; frm0 := n_form; sof0 := n_sof;
        send(16#555#, false, false, false, false, 8, 2);
        wait until falling_edge(bus_lvl);
        wait for 30.2 us;
        force_dom <= '1';                               -- hold the bus dominant over a recessive data bit
        wait for 1 us;
        force_dom <= '0';
        wait for 250 us;
        check("bus error: good frames", n_ok - ok0, 0);
        check("bus error: stuff errors (the error flag)", n_stuff - stf0, 1);
        check("bus error: frame starts", n_sof - sof0, 1);

        -- recovery: the next frame decodes
        good("after the error frame", 16#123#, false, true, true, false, 15, 3);

        -- ---- nobody acknowledges ------------------------------------------------
        wr('B', 16#004#, MODE_OFF);
        wait for 5 us;
        ok0 := n_ok; nak0 := n_nak; frm0 := n_form;
        send(16#2AA#, false, false, false, false, 2, 3);
        wait for 250 us;
        check("no ACK: missing-ACK events", n_nak - nak0, 1);
        check("no ACK: good frames", n_ok - ok0, 0);
        check("no ACK: form errors (error flag in the ACK delimiter)", n_form - frm0, 1);
        setup('B', MODE_B);
        wait for 30 us;
        good("after re-enabling node B", 16#124#, false, true, true, false, 9, 3);

        -- ---- CANH/CANL swapped at the tap ------------------------------------
        swap <= '1';
        wait for 20 us;
        t0 := n_trig0;
        good("swapped, first", 16#125#, false, true, true, false, 4, 3);     -- the top level re-learns on this one
        good("swapped, second", 16#126#, false, true, true, false, 4, 3);
        check("top: decodes on the other receiver", n_trig0 - t0, 1);
        check("mode is still CAN", b2i(top_mode_can), 1);

        -- ---- back to a T1S bus: both receivers, alternating every 40 ns -------
        t1s_mode <= '1';
        for i in 1 to 40 loop
            t1s_rx <= '0'; t1s_rxn <= '1'; wait for 40 ns;
            t1s_rx <= '1'; t1s_rxn <= '0'; wait for 40 ns;
        end loop;
        t1s_rx <= '1'; t1s_rxn <= '1';
        wait for 1 us;
        check("mode is T1S after T1S activity", b2i(top_mode_can), 0);
        t1s_mode <= '0';
        swap <= '0';
        wait for 20 us;
        good("CAN again", 16#127#, false, false, false, false, 1, 3);
        check("mode is CAN again", b2i(top_mode_can), 1);

        -- ---- the CAN Pmod on JC -------------------------------------------------
        -- It is on the same bus here. Plugged in and idle it changes nothing; one good
        -- frame on it and it is the bus in use.
        check("CAN Pmod: not in use at first", b2i(top_use_pmod), 0);
        pmod_on <= '1';
        wait for 50 us;
        check("CAN Pmod: an idle bus does not select it", b2i(top_use_pmod), 0);
        t0 := n_trig0;
        good("CAN Pmod, first", 16#128#, false, true, true, false, 15, 3);   -- spent on the change
        check("CAN Pmod: in use after one good frame", b2i(top_use_pmod), 1);
        check("CAN Pmod: its LED", b2i(pm_led), 1);
        check("CAN Pmod: mode is CAN", b2i(top_mode_can), 1);
        tap_off <= '1';                                 -- from here the top level can only read the Pmod
        good("CAN Pmod, classic", 16#129#, false, false, false, false, 8, 3);
        good("CAN Pmod, FD 64 BRS", 16#12A#, false, true, true, false, 15, 7);
        good("CAN Pmod, FD 1 BRS", 16#12B#, true, true, true, false, 1, 9);
        check("top: decodes on the CAN Pmod", n_trig0 - t0, 3);
        -- a quiet bus stays in use, however long, while the tap shows nothing
        wait for 800 us;
        check("CAN Pmod: still in use after a quiet time", b2i(top_use_pmod), 1);
        good("CAN Pmod, after the quiet time", 16#12C#, false, true, true, false, 4, 3);
        check("top: still decodes on the CAN Pmod", n_trig0 - t0, 4);
        -- both live: the Pmod stays in use
        tap_off <= '0';
        good("both live, 1", 16#12D#, false, true, true, false, 4, 3);
        good("both live, 2", 16#12E#, false, true, true, false, 4, 3);
        check("CAN Pmod: in use while both are live", b2i(top_use_pmod), 1);
        -- unplugged (the pin reads recessive): after the hold time the next good frame on
        -- the tap hands over
        pmod_on <= '0';
        wait for 100 us;
        good("unplugged, within the hold time", 16#12F#, false, true, true, false, 4, 3);
        check("CAN Pmod: still in use within the hold time", b2i(top_use_pmod), 1);
        wait for 600 us;
        t0 := n_trig0;
        good("unplugged, first on the tap", 16#130#, false, true, true, false, 4, 3);   -- spent on the change
        check("tap in use again", b2i(top_use_pmod), 0);
        check("CAN Pmod: its LED is off", b2i(pm_led), 0);
        good("unplugged, second on the tap", 16#131#, false, true, true, false, 4, 3);
        check("top: decodes on the tap again", n_trig0 - t0, 1);
        check("mode is CAN on the tap", b2i(top_mode_can), 1);
        -- and it comes back at once
        pmod_on <= '1';
        wait for 50 us;
        good("plugged in again", 16#132#, false, true, true, false, 4, 3);
        check("CAN Pmod: in use again", b2i(top_use_pmod), 1);
        check("CAN Pmod: the monitor never drove its TXD", n_ptx, 0);
        check("CAN Pmod: TXD rests recessive", b2i(pm_txd), 1);

        -- ---- can_src alone: the way back to a 10BASE-T1S bus ------------------------
        check("can_src: starts on the tap", b2i(s_use), 0);
        pulse(s_t1s); pulse(s_main);
        check("can_src: only a good frame on the Pmod selects it", b2i(s_use), 0);
        pulse(s_watch);
        check("can_src: Pmod selected", b2i(s_use), 1);
        pulse(s_t1s); pulse(s_watch);
        check("can_src: tap traffic within the hold time changes nothing", b2i(s_use), 1);
        wait for 800 ns;
        pulse(s_main);                                  -- a Pmod frame starts the hold time again
        wait for 800 ns;
        pulse(s_t1s);
        check("can_src: still the Pmod", b2i(s_use), 1);
        wait for 1200 ns;
        check("can_src: a quiet Pmod stays selected", b2i(s_use), 1);
        pulse(s_t1s);
        check("can_src: T1S traffic after the hold time: tap", b2i(s_use), 0);

        wait for 100 ns;
        report "decoder totals: " & integer'image(n_sof) & " frame starts, " & integer'image(n_ok) & " good, " &
               integer'image(n_fdf) & " FD, " & integer'image(n_brs) & " rate switches, " &
               integer'image(n_ack) & " ACK, " & integer'image(n_nak) & " no ACK, " &
               integer'image(n_crc) & " CRC, " & integer'image(n_stuff) & " stuff, " &
               integer'image(n_form) & " form, " & integer'image(n_ovl) & " overload, " & integer'image(n_esi) & " ESI";
        report "top level: " & integer'image(n_trig0) & " TRIG0, " & integer'image(n_trig1) & " TRIG1";
        if errors = 0 then
            report "TB PASSED";
        else
            report integer'image(errors) & " checks failed" severity failure;
        end if;
        done <= true;
        wait for 1 ns;
        finish;
    end process;
end architecture sim;
