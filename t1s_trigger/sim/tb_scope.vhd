-- Self-checking testbench for the bus view's capture side (vga_scope): the
-- recording, the queue of triggers, and the picture of all triggers with its
-- fading. A short frame (four lines of the view, then blanking) stands in for
-- the video timing, and a few pixels of each frame are looked at:
--   * fade 0: the last trigger, in the trace colour
--   * fade 7: every trigger is read back (65 of 65). A pulse that is there
--     every time but the last shows in the top colour of the ramp, one that
--     comes with every sixteenth trigger four steps below it, and the last
--     trigger lies over both in white
--   * fade 2: a single hit is gone a few frames later
--   * triggers 20 us apart: all read back, though their windows overlap
--   * triggers 3 us apart: more than can be read back. Some are dropped, the
--     trigger line turns red for a while, and nothing else goes wrong
--   * every window read back has its trigger in the middle, and the copy on
--     screen is never written while it is drawn
-- Prints "TB PASSED" and stops.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_scope is
end entity tb_scope;

architecture sim of tb_scope is
    constant H_ACT : natural := 1920;
    constant HALF  : natural := H_ACT / 2;
    constant H_TOT : natural := 2200;
    constant LINES : natural := 40;                 -- a frame: 0.59 ms
    -- lines of the view that are drawn (as vga_scope lays them out at scale 4): above the trace,
    -- the idle level, the negative level, the ticks
    type t_nat_arr is array (natural range <>) of natural;
    constant LYS : t_nat_arr(0 to 3) := (1, 23, 42, 48);
    constant L_GAP : natural := 0;
    constant L_IDLE : natural := 1;
    constant L_NEG : natural := 2;
    constant L_TICK : natural := 3;
    -- pixels looked at
    constant XS : t_nat_arr(0 to 3) := (500, 900, HALF, 1200);

    subtype t_rgb is std_logic_vector(11 downto 0);
    type t_ramp is array (0 to 15) of t_rgb;        -- as in vga_scope
    constant RAMP : t_ramp := (x"000", x"34A", x"25B", x"26C", x"17C", x"08B", x"09A", x"0A8",
                               x"0B6", x"1C4", x"3D3", x"5E2", x"8E1", x"AE0", x"CE0", x"FD0");
    constant RGB_WAVE : t_rgb := x"8F8";
    constant RGB_TRIG : t_rgb := x"FE0";
    constant RGB_MISS : t_rgb := x"F22";
    constant RGB_LAST : t_rgb := x"FFF";

    signal clk, pclk : std_logic := '0';
    signal run   : boolean := true;
    signal rx    : std_logic := '1';
    signal trig, tick : std_logic := '0';
    signal fade  : std_logic_vector(2 downto 0) := "000";
    signal hcnt  : natural range 0 to H_TOT - 1 := 0;
    signal vcnt  : natural range 0 to LINES - 1 := LINES - 1;
    signal vline : natural range 0 to LINES - 1 := 0;
    signal frame_no : natural := 0;
    signal frame_start, eol, line_on : std_logic := '0';
    signal hc    : unsigned(11 downto 0);
    signal ly    : unsigned(7 downto 0) := (others => '0');
    signal rgb   : t_rgb;
    signal on_o, lab : std_logic;
    type t_pix is array (0 to 3, 0 to 3) of t_rgb;  -- line, pixel
    signal pix   : t_pix := (others => (others => x"000"));
    signal n_done, n_bad_mid, n_bad_wr : natural := 0;
begin
    clk  <= not clk after 5 ns when run else '0';
    pclk <= not pclk after 3367 ps when run else '0';

    dut : entity work.vga_scope
        generic map (H_ACT => H_ACT, SCALE => 4, COL_CLKS => 3, RING_AW => 12)
        port map (clk => clk, rx_i => rx, rxn_i => '1', mode_can => '1', state => "00001", in_data => '0',
                  val => (others => '0'), nd => x"2", val_stb => '0', tick => tick, tick_red => '0', trig => trig,
                  fade => fade, clear => '0',
                  pclk => pclk, frame_start => frame_start, eol => eol, hc => hc,
                  line_on => line_on, ly => ly, rgb => rgb, on_o => on_o, lab => lab);

    -- ---- the short frame ---------------------------------------------------------------
    hc  <= to_unsigned(hcnt, 12);
    eol <= '1' when hcnt = H_TOT - 1 else '0';
    process (pclk)
    begin
        if rising_edge(pclk) then
            frame_start <= '0';
            if hcnt = H_TOT - 1 then
                hcnt <= 0;
                if vcnt = LINES - 1 then vcnt <= 0; frame_no <= frame_no + 1; else vcnt <= vcnt + 1; end if;
            else
                hcnt <= hcnt + 1;
            end if;
            if hcnt = H_ACT + 11 then               -- what the next line is, as vga_status says it
                if vcnt = LINES - 1 then vline <= 0; else vline <= vcnt + 1; end if;
            end if;
            if vcnt = LYS'length and hcnt = 0 then frame_start <= '1'; end if;
            -- rgb is the pixel of four clocks ago
            for l in 0 to 3 loop
                for i in 0 to 3 loop
                    if vcnt = l and hcnt = XS(i) + 4 then pix(l, i) <= rgb; end if;
                end loop;
            end loop;
        end if;
    end process;
    line_on <= '1' when vline < LYS'length else '0';
    ly <= to_unsigned(LYS(vline), 8) when vline < LYS'length else (others => '0');

    -- ---- what must hold all the time ------------------------------------------------------
    process
        variable wa : unsigned(11 downto 0);
        variable wd : std_logic_vector(48 downto 0);
    begin
        wait until rising_edge(clk);
        if << signal dut.done_acc : std_logic >> = '1' then n_done <= n_done + 1; end if;
        if << signal dut.snap_we : std_logic >> = '1' then
            wa := << signal dut.snap_wa : unsigned(11 downto 0) >>;
            wd := << signal dut.snap_wd : std_logic_vector(48 downto 0) >>;
            -- every trigger of this test comes with a tick: it must be in the middle of its window
            if wa(10 downto 0) = HALF and wd(47) /= '1' then n_bad_mid <= n_bad_mid + 1; end if;
            if line_on = '1' and wa(11) = << signal dut.d_buf : std_logic >> then n_bad_wr <= n_bad_wr + 1; end if;
        end if;
    end process;

    -- ---- the bus, and the checks -------------------------------------------------------------
    process
        variable errors : natural := 0;
        variable d0 : natural;

        procedure clocks(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;
        -- a trigger, with the line negative for 100 columns before it (pulse) and for another 100
        -- columns 200 columns after it (rare)
        procedure shot(pulse : boolean := true; rare : boolean := false; gap : natural := 10_000) is
        begin
            if pulse then rx <= '0'; end if;
            clocks(300);
            trig <= '1'; tick <= '1'; rx <= '1';
            clocks(1);
            trig <= '0'; tick <= '0';
            if rare then
                clocks(600); rx <= '0'; clocks(300); rx <= '1';
                clocks(gap - 1201);
            else
                clocks(gap - 301);
            end if;
        end procedure;
        procedure frames(n : natural) is
            variable f0 : natural := frame_no;
        begin
            wait until frame_no = f0 + n;
            -- (and past the lines of that frame)
            wait until rising_edge(pclk) and vcnt = LYS'length + 2;
        end procedure;
        function name(c : t_rgb) return string is
        begin
            if c = RGB_LAST then return "white"; end if;
            if c = RGB_WAVE then return "trace"; end if;
            if c = RGB_TRIG then return "trigger"; end if;
            if c = RGB_MISS then return "red"; end if;
            for i in 0 to 15 loop
                if c = RAMP(i) then return "step " & integer'image(i); end if;
            end loop;
            return to_hstring(c);
        end function;
        procedure want(what : string; l, i : natural; c : t_rgb) is
        begin
            if pix(l, i) /= c then
                report what & ": pixel is " & name(pix(l, i)) & ", expected " & name(c) severity error;
                errors := errors + 1;
            end if;
        end procedure;
        procedure want_step(what : string; l, i : natural; lo, hi : natural) is
            variable ok : boolean := false;
        begin
            for s in lo to hi loop
                if pix(l, i) = RAMP(s) then ok := true; end if;
            end loop;
            if not ok then
                report what & ": pixel is " & name(pix(l, i)) & ", expected step " & integer'image(lo) & " to " & integer'image(hi)
                    severity error;
                errors := errors + 1;
            end if;
        end procedure;
        procedure want_done(what : string; n : natural) is
        begin
            if n_done - d0 /= n then
                report what & ": " & integer'image(n_done - d0) & " windows read back, expected " & integer'image(n) severity error;
                errors := errors + 1;
            end if;
        end procedure;
    begin
        clocks(4000);                               -- half a screen has to be recorded first

        -- ---- fade 0: the last trigger --------------------------------------------------------
        d0 := n_done;
        for i in 1 to 3 loop shot; end loop;
        frames(2);
        want_done("fade 0", 3);
        want("fade 0, pulse", L_NEG, 1, RGB_WAVE);
        want("fade 0, idle before the pulse", L_IDLE, 0, RGB_WAVE);
        want("fade 0, no idle in the pulse", L_IDLE, 1, x"000");
        want("fade 0, nothing negative before the pulse", L_NEG, 0, x"000");
        want("fade 0, trigger line", L_GAP, 2, RGB_TRIG);
        want("fade 0, tick", L_TICK, 2, x"49F");

        -- ---- fade 7: all of them ---------------------------------------------------------------
        fade <= "111";
        frames(2);
        d0 := n_done;
        for i in 0 to 63 loop shot(rare => i mod 16 = 5); end loop;
        shot(pulse => false);                       -- the last one: an idle line
        frames(2);
        want_done("fade 7", 65);
        want_step("pulse of all but the last", L_NEG, 1, 15, 15);
        want_step("pulse of one in sixteen", L_NEG, 3, 10, 12);
        want("never negative there", L_NEG, 0, x"000");
        want("the last trigger over the counts", L_IDLE, 1, RGB_LAST);
        want("the last trigger, elsewhere", L_IDLE, 0, RGB_LAST);
        want("the last trigger's tick", L_TICK, 2, RGB_LAST);
        want("trigger line, nothing dropped", L_GAP, 2, RGB_TRIG);
        -- and it stays
        frames(20);
        want_step("fade 7 after 20 frames", L_NEG, 1, 15, 15);

        -- ---- fade 2: a hit is gone after four frames ---------------------------------------------
        fade <= "010";
        frames(2);
        want("another setting starts afresh", L_NEG, 1, x"000");
        shot; shot(pulse => false);
        frames(2);                                  -- (the picture is a frame behind the counts)
        want_step("fade 2, two frames after the hit", L_NEG, 1, 11, 15);
        frames(6);
        want("fade 2, eight frames after", L_NEG, 1, x"000");
        want("fade 2, the last trigger is still there", L_IDLE, 1, RGB_LAST);

        -- ---- triggers closer together than a window is wide --------------------------------------
        fade <= "111";
        frames(2);
        d0 := n_done;
        for i in 1 to 20 loop shot(pulse => false, gap => 2000); end loop;     -- 20 us apart
        frames(2);
        want_done("20 us apart", 20);
        want("20 us apart: nothing dropped", L_GAP, 2, RGB_TRIG);

        -- ---- and more than can be read back --------------------------------------------------------
        d0 := n_done;
        for i in 1 to 40 loop shot(pulse => false, gap => 302); end loop;      -- 3 us apart
        frames(2);
        report "3 us apart: " & integer'image(n_done - d0) & " of 40 read back";
        if n_done - d0 < 3 or n_done - d0 > 39 then
            report "3 us apart: expected some of the 40 read back and some dropped" severity error;
            errors := errors + 1;
        end if;
        want("dropped triggers: the trigger line is red", L_GAP, 2, RGB_MISS);
        frames(34);
        want("and yellow again later", L_GAP, 2, RGB_TRIG);
        -- it goes on as before
        d0 := n_done;
        for i in 1 to 3 loop shot; end loop;
        frames(2);
        want_done("after the burst", 3);

        if n_bad_mid /= 0 then
            report integer'image(n_bad_mid) & " windows without their trigger in the middle" severity error;
            errors := errors + 1;
        end if;
        if n_bad_wr /= 0 then
            report integer'image(n_bad_wr) & " writes into the copy on screen while it was drawn" severity error;
            errors := errors + 1;
        end if;
        if errors = 0 then
            report "TB PASSED";
        else
            report "TB FAILED with " & integer'image(errors) & " errors" severity failure;
        end if;
        run <= false;
        wait;
    end process;
end architecture sim;
