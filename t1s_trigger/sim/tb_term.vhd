-- Testbench for the terminal (term, canfd_tx, the acknowledge of canfd_rx) in
-- the whole design, on a CAN FD bus with two CTU CAN FD controllers: node A
-- plays the motor (node 3), node B is another node that only acknowledges.
-- Keys go in and text comes out through the serial port.
--
-- Checked: what the terminal sends (identifier, length, data, as the
-- stand-alone decoder sees it, and that a real controller acknowledges it),
-- what it prints for text, MotorStatus and enumerate answers, the
-- acknowledge it gives when asked to, and the message when nobody answers.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.finish;

library ctu_can_fd_rtl;
use ctu_can_fd_rtl.can_types_pkg.all;

entity tb_term is
end entity tb_term;

architecture sim of tb_term is
    constant BAUD     : positive := 2_000_000;
    constant BIT_T    : time := 500 ns;
    constant RX_LATE  : time := 100 ns;
    constant CR       : character := character'val(13);
    constant LF       : character := character'val(10);
    constant ESC      : character := character'val(27);
    constant NL       : string := character'val(13) & character'val(10);   -- a line end as the terminal prints it
    constant BS       : character := character'val(8);

    signal clk    : std_logic := '0';
    signal clkc   : std_logic := '0';
    signal rst_n  : std_logic := '0';

    type t_reg is record
        data : std_logic_vector(31 downto 0);
        adr  : std_logic_vector(15 downto 0);
        wr   : std_logic;
    end record;
    constant REG_IDLE : t_reg := ((others => '0'), (others => '0'), '0');
    signal ra, rb : t_reg := REG_IDLE;

    signal txa, txb, rxa, rxb : std_logic := '1';
    signal bus_lvl  : std_logic := '1';
    signal line_dom : std_logic := '0';
    signal mon_rxd  : std_logic;
    signal de, txd  : std_logic;
    signal dut_dom  : std_logic;
    -- the CAN Pmod on JC: a TCAN3414 on the same bus (typical delays from its data sheet)
    signal pmod_on  : std_logic := '0';       -- plugged in
    signal tap_off  : std_logic := '0';       -- the tap shows nothing
    signal tap_rxn  : std_logic;
    signal pm_txd, pm_rxd, pm_led : std_logic;
    signal pm_bus   : std_logic := '1';
    signal n_de, n_ptx : natural := 0;        -- dominant bits driven through the tap, through the CAN Pmod
    signal ser_in   : std_logic := '1';
    signal ser_out  : std_logic;

    -- the stand-alone decoder: what was on the bus
    signal ev_sof, ev_ok : std_logic;
    signal c_id     : std_logic_vector(28 downto 0);
    signal c_dlc    : std_logic_vector(3 downto 0);
    signal c_byte   : std_logic_vector(7 downto 0);
    signal c_bstb   : std_logic;
    type t_bytes is array (natural range <>) of std_logic_vector(7 downto 0);
    signal fr       : t_bytes(0 to 63) := (others => x"00");
    signal fr_n     : natural := 0;
    signal n_ok     : natural := 0;
    signal last_id  : natural := 0;
    signal last_n   : natural := 0;

    -- what the terminal printed
    signal outbuf   : string(1 to 16000) := (others => ' ');
    signal out_n    : natural := 0;
begin
    clk  <= not clk after 5 ns;
    clkc <= not clkc after 3.116 ns;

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

    -- the bus: the two nodes and the tap's driver (dominant is "positive" here, so the
    -- driver has to be pointed that way to count)
    dut_dom <= '1' when de = '1' and txd = '1' else '0';
    process (pm_txd, pmod_on)
    begin
        if pmod_on = '0' or pm_txd /= '0' then
            pm_bus <= transport '1' after 65 ns;
        else
            pm_bus <= transport '0' after 46 ns;
        end if;
    end process;
    pm_rxd  <= transport (bus_lvl or not pmod_on) after 55 ns;
    tap_rxn <= '1' when tap_off = '1' else mon_rxd;
    process (de)     begin if rising_edge(de)      then n_de  <= n_de + 1;  end if; end process;
    process (pm_txd) begin if falling_edge(pm_txd) then n_ptx <= n_ptx + 1; end if; end process;

    bus_lvl <= transport (txa and txb and not dut_dom and pm_bus) after 5 ns;
    rxa <= transport bus_lvl after 5 ns;
    rxb <= transport bus_lvl after 8 ns;
    process (bus_lvl)
    begin
        if bus_lvl = '0' then
            line_dom <= transport '1' after 8 ns;
        else
            line_dom <= transport '0' after 8 ns + RX_LATE;
        end if;
    end process;
    mon_rxd <= not line_dom;

    dut_core : entity work.canfd_rx
        port map (
            clk => clk, en => '1', rxd => mon_rxd,
            ev_sof => ev_sof, ev_arb => open, ev_fdf => open, ev_brs => open, ev_esi => open,
            ev_ack => open, ev_nak => open, ev_ok => ev_ok, ev_ovl => open,
            ev_crc_err => open, ev_stuff_err => open, ev_form_err => open,
            busy => open, data_phase => open, id => c_id, ide => open,
            fdf => open, brs => open, dlc => c_dlc,
            dbg_state => open, in_data => open, rx_byte => c_byte, rx_byte_stb => c_bstb,
            bit_stb => open, bit_stuff => open, fld => open, fld_val => open, fld_nd => open, fld_stb => open,
            idle => open, ack_dom => open);

    dut_top : entity work.top
        generic map (G_SIM => true, G_VMODE => 0, TERM_CLK_HZ => 1_000_000, UART_BAUD => BAUD, G_PMOD_HOLD => 50_000)
        port map (
            clk => clk, sw => (others => '0'), led => open,
            btnC => '0', btnU => '0', btnD => '0', btnL => '0', btnR => '0',
            seg => open, dp => open, an => open,
            ja1_rx => '1', ja2_trig0 => open, ja3_trig1 => open,
            ja4_trig2 => open, ja7_trig3 => open, ja8_de => de, ja9_txd => txd,
            ja10_rxn => tap_rxn,
            jc3_stb => open, jc4_txd => pm_txd, jc9_led => pm_led, jc10_rxd => pm_rxd,
            uart_rxd => ser_in, uart_txd => ser_out);

    -- frames as the decoder saw them
    process (clk)
    begin
        if rising_edge(clk) then
            if ev_sof = '1' then
                fr_n <= 0;
            elsif c_bstb = '1' and fr_n < 64 then
                fr(fr_n) <= c_byte;
                fr_n <= fr_n + 1;
            end if;
            if ev_ok = '1' then
                n_ok    <= n_ok + 1;
                last_id <= to_integer(unsigned(c_id(28 downto 18)));
                last_n  <= fr_n;
            end if;
        end if;
    end process;

    -- the serial output, collected
    process
        variable v : std_logic_vector(7 downto 0);
    begin
        wait until falling_edge(ser_out);
        wait for BIT_T * 1.5;
        for i in 0 to 7 loop
            v(i) := ser_out;
            wait for BIT_T;
        end loop;
        outbuf(out_n + 1) <= character'val(to_integer(unsigned(v)));
        out_n <= out_n + 1;
    end process;

    stim : process
        variable errors : natural := 0;
        variable mark   : natural := 0;         -- output before this has been looked at
        variable ok0    : natural;
        variable mh     : std_logic_vector(407 downto 0);
        variable nrec, ndom, nat : natural;
        variable de0, ptx0 : natural;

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

        -- 1 Mbit/s sampled at 75 %, 8 Mbit/s at 70 % (see tb_canfd)
        constant BTR    : std_logic_vector(31 downto 0) :=
            std_logic_vector(to_unsigned(2, 5) & to_unsigned(8, 8) & to_unsigned(5, 6) & to_unsigned(6, 6) & to_unsigned(8, 7));
        constant BTR_FD : std_logic_vector(31 downto 0) :=
            std_logic_vector(to_unsigned(2, 5) & to_unsigned(2, 8) & '0' & to_unsigned(3, 5) & '0' & to_unsigned(3, 5) & '0' & to_unsigned(3, 6));
        constant MODE_ONCE : std_logic_vector(31 downto 0) := x"00410210";    -- one attempt per frame
        constant MODE_ON   : std_logic_vector(31 downto 0) := x"00400210";
        constant MODE_OFF  : std_logic_vector(31 downto 0) := x"00000210";

        procedure setup(node : character; mode : std_logic_vector(31 downto 0)) is
        begin
            wr(node, 16#024#, BTR);
            wr(node, 16#028#, BTR_FD);
            wr(node, 16#004#, mode);
        end procedure;

        -- node A sends a CAN FD frame with bit-rate switch
        procedure send(id : natural; n : natural; p : t_bytes) is
            variable ff : std_logic_vector(31 downto 0) := (others => '0');
            variable iw : std_logic_vector(31 downto 0) := (others => '0');
            variable q  : t_bytes(0 to 63) := (others => x"00");
            variable dlc : natural;
        begin
            case n is
                when 12 => dlc := 9; when 16 => dlc := 10; when 20 => dlc := 11; when 24 => dlc := 12;
                when 32 => dlc := 13; when 48 => dlc := 14; when 64 => dlc := 15;
                when others => dlc := n;
            end case;
            ff(3 downto 0) := std_logic_vector(to_unsigned(dlc, 4));
            ff(7) := '1'; ff(9) := '1';
            iw(28 downto 18) := std_logic_vector(to_unsigned(id, 11));
            q(0 to p'length - 1) := p;
            wr('A', 16#100#, ff);
            wr('A', 16#104#, iw);
            wr('A', 16#108#, x"00000000");
            wr('A', 16#10C#, x"00000000");
            for w in 0 to (n + 3) / 4 - 1 loop
                wr('A', 16#110# + 4 * w, q(4 * w + 3) & q(4 * w + 2) & q(4 * w + 1) & q(4 * w));
            end loop;
            wr('A', 16#074#, x"00000102");
        end procedure;

        function txt(s : string) return t_bytes is
            variable r : t_bytes(0 to s'length - 1);
        begin
            for i in 0 to s'length - 1 loop
                r(i) := std_logic_vector(to_unsigned(character'pos(s(s'low + i)), 8));
            end loop;
            return r;
        end function;

        procedure typ(s : string) is
            variable v : std_logic_vector(7 downto 0);
        begin
            for i in s'range loop
                v := std_logic_vector(to_unsigned(character'pos(s(i)), 8));
                ser_in <= '0'; wait for BIT_T;
                for b in 0 to 7 loop
                    ser_in <= v(b); wait for BIT_T;
                end loop;
                ser_in <= '1'; wait for BIT_T * 2;
            end loop;
        end procedure;

        -- wait for the terminal to print s (in what it printed since the last check)
        procedure expect(name : string; s : string; t : time := 5 ms) is
            variable found : boolean := false;
            variable t0 : time := now;
        begin
            loop
                for i in mark + 1 to out_n - s'length + 1 loop
                    if outbuf(i to i + s'length - 1) = s then
                        found := true;
                        mark := i + s'length - 1;
                        exit;
                    end if;
                end loop;
                exit when found or now - t0 > t;
                wait for 20 us;
            end loop;
            if found then
                report name & ": ok";
            else
                report name & ": '" & s & "' not printed; since the last check: '" & outbuf(mark + 1 to out_n) & "'" severity error;
                errors := errors + 1;
                mark := out_n;
            end if;
        end procedure;

        -- wait for the next good frame on the bus and compare it
        procedure frame(name : string; id : natural; n : natural; t : time := 5 ms) is
            variable t0 : time := now;
        begin
            while n_ok = ok0 and now - t0 < t loop
                wait until rising_edge(clk);
            end loop;
            wait until rising_edge(clk);
            if n_ok = ok0 then
                report name & ": no frame" severity error; errors := errors + 1;
            elsif last_id /= id or last_n /= n then
                report name & ": frame " & to_hstring(to_unsigned(last_id, 12)) & " with " & integer'image(last_n)
                       & " bytes, expected " & to_hstring(to_unsigned(id, 12)) & " with " & integer'image(n) severity error;
                errors := errors + 1;
            else
                report name & ": frame ok";
            end if;
            ok0 := n_ok;
        end procedure;

        procedure bytes(name : string; at : natural; p : t_bytes) is
        begin
            for i in 0 to p'length - 1 loop
                if fr(at + i) /= p(p'low + i) then
                    report name & ": byte " & integer'image(at + i) & " is " & to_hstring(fr(at + i))
                           & ", expected " & to_hstring(p(p'low + i)) severity error;
                    errors := errors + 1;
                end if;
            end loop;
        end procedure;

        variable st : t_bytes(0 to 63) := (others => x"00");
        variable lp : t_bytes(0 to 15);
    begin
        wait for 200 ns;
        rst_n <= '1';
        wait for 1 us;
        setup('A', MODE_ON);
        setup('B', MODE_ON);
        wait for 300 us;                         -- the nodes join the bus

        -- a first frame, so that the design knows it is a CAN bus
        ok0 := n_ok;
        send(16#183#, 64, st);
        frame("first frame", 16#183#, 64);
        wait for 100 us;

        typ("x");                                -- the first key brings the terminal up
        typ("/n 3" & CR);
        expect("select node", "can 3> ");

        -- ---- text ------------------------------------------------------------------
        ok0 := n_ok;
        typ("kp" & CR);
        frame("text out", 16#203#, 3);
        bytes("text out", 0, txt("kp") & x"00");
        send(16#283#, 8, txt("1.25") & x"00");
        frame("text in", 16#283#, 8);
        expect("text in", NL & "1.25" & NL);
        expect("prompt after text", "can 3> ");

        -- ---- editing and history (cursor keys as the serial port sends them) --------------
        -- "xp", left, "k" in front of the p, home, delete: "kp"
        typ("xp" & ESC & "[D" & "k" & ESC & "[H" & ESC & "[3~" & CR);
        frame("edited line", 16#203#, 3);
        bytes("edited line", 0, txt("kp") & x"00");
        wait for 3 ms;
        -- "kd", backspace, end, then "i" appended: "ki"; up twice is the first "kp" again, down is the edited one
        typ("kd" & BS & "i" & CR);
        frame("backspace", 16#203#, 3);
        bytes("backspace", 0, txt("ki") & x"00");
        wait for 3 ms;
        typ(ESC & "[A" & ESC & "[A" & ESC & "[A" & CR);
        frame("history, three back", 16#203#, 3);
        bytes("history, three back", 0, txt("kp") & x"00");
        wait for 3 ms;
        typ(ESC & "[A" & ESC & "[A" & ESC & "[B" & "x" & ESC & "[D" & ESC & "[D" & ESC & "[C" & "y" & CR);
        frame("history, then edit", 16#203#, 5);
        bytes("history, then edit", 0, txt("kpyx") & x"00");
        wait for 3 ms;
        -- an empty line sends the last text again, also with a command typed in between
        typ("/n 3" & CR & CR);
        frame("empty line", 16#203#, 5);
        bytes("empty line", 0, txt("kpyx") & x"00");
        wait for 3 ms;
        mark := out_n;

        -- a long line, and an answer as a "long packet"
        typ("abcdefghijklmnopqrstuvwxyz 0123456789" & CR);
        frame("long text out", 16#203#, 48);
        bytes("long text out", 0, txt("abcdefghijklmnopqrstuvwxyz 0123456789") & x"00");
        lp := (x"00", x"02", x"00", x"00", x"06", x"00", x"01", x"00", others => x"00");
        lp(8 to 13) := txt("long" & LF & "x");
        send(16#283#, 16, lp);
        frame("long packet in", 16#283#, 16);
        expect("long packet in", "long" & NL & "x" & NL);

        -- ---- MotorStatus ------------------------------------------------------------
        wait for 3 ms;
        st(8 to 11)  := (x"79", x"E9", x"F6", x"42");      -- motor_position 123.456
        st(12 to 15) := (x"00", x"00", x"C0", x"BF");      -- joint_position -1.5
        st(16 to 19) := (x"6F", x"12", x"83", x"3A");      -- iq 0.001
        st(20 to 23) := (x"00", x"00", x"00", x"80");      -- torque -0
        st(24) := x"03";                                   -- mode
        st(28 to 31) := (x"01", x"00", x"00", x"80");      -- error
        st(48 to 51) := (x"00", x"00", x"80", x"7F");      -- motor_velocity inf
        typ("/s" & CR);
        frame("status request", 16#183#, 0);
        send(16#183#, 64, st);
        frame("status", 16#183#, 64);
        expect("status line", "pos 123.456  jpos -1.500  iq 0.001  tq 0.000  vel nan  mode 03  err 80000001");
        st(48 to 51) := (x"00", x"00", x"C8", x"C2");      -- -100

        -- watch: asks by itself, prints on one line
        typ("/w" & CR);
        frame("watch request", 16#183#, 0);
        send(16#183#, 64, st);
        frame("watch status", 16#183#, 64);
        expect("watch line", character'val(13) & "pos 123.456  jpos -1.500  iq 0.001  tq 0.000  vel -100.000  mode 03");
        frame("watch request 2", 16#183#, 0);
        typ(" ");
        expect("watch stopped", "can 3> ");
        wait for 3 ms;
        ok0 := n_ok;

        -- ---- plot: asks for a status again and again, and stops when told to -------------------
        typ("/g" & CR);
        frame("plot request", 16#183#, 0);
        frame("plot request 2", 16#183#, 0);
        typ("/g 1000" & CR);
        frame("plot request, faster", 16#183#, 0);
        typ("/g 7x" & CR);
        expect("bad plot speed", "? /h for help");
        typ("/g" & CR);
        wait for 3 ms;
        ok0 := n_ok;
        wait for 2 ms;
        if n_ok /= ok0 then
            report "the plot still asks after it was switched off" severity error; errors := errors + 1;
        end if;
        mark := out_n;

        -- ---- MotorCommand ------------------------------------------------------------
        typ("/p -0.25" & CR);
        frame("position command", 16#083#, 48);
        bytes("position command", 4, (x"03", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
                                      x"00", x"00", x"80", x"BE", x"00", x"00", x"00", x"00"));
        expect("sent", "sent");
        typ("/c 1.5  " & CR);
        frame("current command", 16#083#, 48);
        bytes("current command", 4, (x"02", x"00", x"00", x"00", x"00", x"00", x"C0", x"3F", x"00", x"00", x"00", x"00"));
        typ("/v 1000" & CR);
        frame("velocity command", 16#083#, 48);
        bytes("velocity command", 4, (x"06", x"00", x"00", x"00", x"00", x"00", x"00", x"00",
                                      x"00", x"00", x"00", x"00", x"00", x"00", x"7A", x"44"));
        typ("/t 0.001" & CR);
        frame("torque command", 16#083#, 48);
        -- 0.001 as 12-bit fixed point is 4/4096 = 0.0009765625
        bytes("torque command", 4, t_bytes'(x"04", x"00", x"00", x"00"));
        bytes("torque command", 20, t_bytes'(x"00", x"00", x"80", x"3A"));
        typ("/d" & CR);
        frame("damped", 16#083#, 48);
        bytes("damped", 4, (x"01", x"00", x"00", x"00", x"00", x"00", x"00", x"00"));
        typ("/p 1e3" & CR & "/q" & CR & "/v 600000" & CR);
        expect("junk after a number", "? /h for help");
        expect("bad command", "? /h for help");
        expect("range", "number out of range");
        wait for 1 ms;
        if n_ok /= ok0 then
            report "a refused command sent a frame" severity error; errors := errors + 1;
            ok0 := n_ok;
        end if;
        mark := out_n;

        -- ---- bus view fade -----------------------------------------------------------------
        typ("/f 4" & CR);
        expect("fade set", "bus view fade set");
        if << signal dut_top.sc_fade : std_logic_vector(2 downto 0) >> /= "100" then
            report "/f 4 did not set the fade" severity error; errors := errors + 1;
        end if;
        typ("/f 8" & CR);
        expect("fade out of range", "number out of range");
        typ("/f" & CR);
        expect("fade list", "/f 7  all triggers, never fading");
        if << signal dut_top.sc_fade : std_logic_vector(2 downto 0) >> /= "100" then
            report "a refused /f changed the fade" severity error; errors := errors + 1;
        end if;
        typ("/f 0" & CR);
        expect("fade off", "bus view fade set");
        mark := out_n;

        -- ---- CAN decoder settings -------------------------------------------------------------
        typ("/r" & CR);
        expect("settings: sample point", "it (50..85):                  65" & NL);
        expect("settings: filter", "gree (1..3):                  2" & NL);
        expect("settings: catch", "ns (0, 1):                    0" & NL);
        expect("settings: hold", " 10 ns after an edge (0..7):  5" & NL);
        expect("settings: window", "ate is the bit before (0..2): 0" & NL);
        typ("/r 1 70" & CR);
        expect("sample point set", "it (50..85):                  70" & NL);
        typ("/r 1 90" & CR);
        expect("sample point out of range", "number out of range");
        typ("/r 6 1" & CR);
        expect("no such setting", "number out of range");
        typ("/r 2" & CR);
        expect("setting without a value", "? /h for help");
        typ("/r 2 3" & CR);
        expect("filter set", "gree (1..3):                  3" & NL);
        typ("/r 3 1" & CR);
        expect("catch on", "ns (0, 1):                    1" & NL);
        typ("/r 4 7" & CR);
        expect("hold set", " 10 ns after an edge (0..7):  7" & NL);
        typ("/r 4 8" & CR);
        expect("hold out of range", "number out of range");
        typ("/r 5 2" & CR);
        expect("window set", "ate is the bit before (0..2): 2" & NL);
        if << signal dut_top.rx_nsp : std_logic_vector(8 downto 0) >> /= std_logic_vector(to_unsigned(140, 9))
           or << signal dut_top.rx_filt : std_logic_vector(1 downto 0) >> /= "11"
           or << signal dut_top.rx_catch : std_logic >> /= '1'
           or << signal dut_top.rx_hold : std_logic_vector(2 downto 0) >> /= "111"
           or << signal dut_top.rx_win : std_logic_vector(1 downto 0) >> /= "10" then
            report "the settings are not what was typed" severity error; errors := errors + 1;
        end if;
        typ("/r 1 65" & CR);
        typ("/r 2 2" & CR);
        typ("/r 3 0" & CR);
        typ("/r 4 5" & CR);
        typ("/r 5 0" & CR);
        expect("settings back", "ate is the bit before (0..2): 0" & NL);
        mark := out_n;

        -- ---- the 1 ns recording: nothing yet, then armed ------------------------------------------
        typ("/x" & CR);
        expect("no recording yet", "nothing recorded");
        typ("/x 2048" & CR);
        expect("recording armed", "waiting for that frame");

        -- ---- pulse meter: the frames so far had lone recessive data bits, 125 ns less RX_LATE long ----
        typ("/m" & CR);
        expect("meter heading", "ns    0   4   8");
        expect("meter rows", NL & "dom 000 000");
        wait for 200 us;
        mh := << signal dut_top.m_hist : std_logic_vector(407 downto 0) >>;
        nrec := 0; ndom := 0; nat := 0;
        for i in 0 to 16 loop
            nrec := nrec + to_integer(unsigned(mh(12 * i + 11 downto 12 * i)));
            ndom := ndom + to_integer(unsigned(mh(12 * (17 + i) + 11 downto 12 * (17 + i))));
        end loop;
        for i in 5 to 7 loop                -- 20 to 31 ns
            nat := nat + to_integer(unsigned(mh(12 * i + 11 downto 12 * i)));
        end loop;
        report "meter: " & integer'image(nrec) & " short recessive pulses, " & integer'image(nat) &
               " of them 20 to 31 ns, " & integer'image(ndom) & " short dominant pulses";
        -- (a dominant pulse or two come from this testbench's own bus: a node switched off mid-bit)
        if nrec = 0 or nat /= nrec or ndom > 3 then
            report "meter: expected recessive pulses of about 25 ns and next to nothing else" severity error; errors := errors + 1;
        end if;
        mark := out_n;

        -- ---- enumerate ------------------------------------------------------------------
        typ("/e" & CR);
        frame("enumerate", 16#7FF#, 0);
        send(16#783#, 0, st);
        frame("enumerate answer", 16#783#, 0);
        expect("enumerate answer", "node 3" & NL);
        expect("prompt after enumerate", "can 3> ", 8 ms);

        -- the enumerate answer was rate-switched, so the recording armed above has run. (Printing it
        -- takes 5 ms of 1100 characters, too long for this test; it was checked on the board.)
        if << signal dut_top.x_done : std_logic >> /= '1' then
            report "the 1 ns recording did not run" severity error; errors := errors + 1;
        else
            report "recording done: ok";
        end if;

        -- ---- acknowledge ----------------------------------------------------------------
        -- with node B gone nobody acknowledges node A; then the terminal does
        setup('B', MODE_OFF);
        typ("/a" & CR);
        expect("acknowledge on", "acknowledge on");
        ok0 := n_ok;
        send(16#283#, 8, txt("acked") & x"00");
        frame("acknowledged by the terminal", 16#283#, 8);
        expect("acknowledged text", "acked");
        -- and the terminal's own frames are acknowledged by node A
        typ("ok" & CR);
        frame("text to a lone node", 16#203#, 3);
        typ("/a" & CR);
        expect("acknowledge off", "acknowledge off");

        -- ---- the CAN Pmod on JC -----------------------------------------------------------
        -- A transceiver on the same bus. After one good frame on it the terminal uses it both
        -- ways: it reads the Pmod (the tap is then made to show nothing) and its frames and
        -- acknowledges leave through the Pmod, with the tap's driver off.
        setup('B', MODE_ON);
        wait for 300 us;
        if pm_led /= '0' or n_ptx /= 0 then
            report "the CAN Pmod's pins moved before it was plugged in" severity error; errors := errors + 1;
        end if;
        pmod_on <= '1';
        ok0 := n_ok;
        send(16#283#, 8, txt("first") & x"00");
        frame("frame with the CAN Pmod plugged in", 16#283#, 8);
        wait for 100 us;
        if << signal dut_top.use_pmod : std_logic >> /= '1' or pm_led /= '1' then
            report "the CAN Pmod was not taken into use" severity error; errors := errors + 1;
        else
            report "CAN Pmod in use: ok";
        end if;
        tap_off <= '1';
        mark := out_n;
        de0 := n_de; ptx0 := n_ptx;
        send(16#283#, 8, txt("viapm") & x"00");
        frame("frame read through the CAN Pmod", 16#283#, 8);
        expect("text in through the CAN Pmod", "viapm");
        typ("pm" & CR);
        frame("text out through the CAN Pmod", 16#203#, 3);
        expect("prompt on the CAN Pmod", "canp 3> ");
        -- the terminal's acknowledge goes the same way
        setup('B', MODE_OFF);
        typ("/a" & CR);
        expect("acknowledge on", "acknowledge on");
        ok0 := n_ok;
        send(16#283#, 8, txt("ackpm") & x"00");
        frame("acknowledged through the CAN Pmod", 16#283#, 8);
        typ("/a" & CR);
        expect("acknowledge off", "acknowledge off");
        if n_de /= de0 then
            report "the tap's driver was used with the CAN Pmod in use" severity error; errors := errors + 1;
        elsif n_ptx = ptx0 then
            report "nothing was driven through the CAN Pmod" severity error; errors := errors + 1;
        else
            report "transmit through the CAN Pmod only: ok";
        end if;
        -- unplugged: it stays the bus in use until the tap shows a live bus again (here: at once,
        -- the hold time has long passed), and the terminal is back on the tap
        pmod_on <= '0';
        tap_off <= '0';
        setup('B', MODE_ON);
        wait for 700 us;
        ok0 := n_ok;
        de0 := n_de;
        send(16#283#, 8, txt("tap") & x"00");
        frame("frame on the tap, CAN Pmod unplugged", 16#283#, 8);
        wait for 100 us;
        if << signal dut_top.use_pmod : std_logic >> /= '0' or pm_led /= '0' then
            report "the CAN Pmod is still in use after the tap came back" severity error; errors := errors + 1;
        end if;
        mark := out_n;
        typ("tp" & CR);
        frame("text out through the tap again", 16#203#, 3);
        expect("prompt on the tap", "can 3> ");
        if n_de = de0 then
            report "the tap's driver was not used after the CAN Pmod left" severity error; errors := errors + 1;
        end if;
        setup('B', MODE_OFF);

        -- ---- nobody there --------------------------------------------------------------
        setup('A', MODE_OFF);
        wait for 500 us;
        typ("hello" & CR);
        expect("no acknowledge", "not sent: no acknowledge", 10 ms);
        expect("prompt after failure", "can 3> ");

        if errors = 0 then
            report "TB PASSED";
        else
            report "TB FAILED: " & integer'image(errors) & " errors" severity failure;
        end if;
        finish;
    end process;
end architecture sim;
