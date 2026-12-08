-- Picture test for the terminal: term and vga_term together at 640 x 480.
-- Keys are typed in, one frame is drawn into sim/term_frame.ppm, and the
-- number of lit text pixels is checked against the characters on screen.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.finish;
use ieee.math_real.all;

entity tb_vterm is
    generic (PPM_FILE : string := ""; PLOT : boolean := false; SPEC : boolean := false);
end entity tb_vterm;

architecture sim of tb_vterm is
    constant H_ACT : natural := 640;
    constant V_ACT : natural := 480;
    constant H_TOT : natural := 660;
    constant V_TOT : natural := 484;
    constant ROWS  : natural := 30;
    signal clk, pclk : std_logic := '0';
    signal key      : std_logic_vector(7 downto 0) := (others => '0');
    signal key_stb  : std_logic := '0';
    signal we       : std_logic;
    signal addr     : std_logic_vector(11 downto 0);
    signal data     : std_logic_vector(7 downto 0);
    signal top, crow : std_logic_vector(4 downto 0);
    signal ccol     : std_logic_vector(6 downto 0);
    signal term_on  : std_logic;
    signal px_x, px_y : unsigned(11 downto 0) := (others => '0');
    signal px_frame : std_logic := '0';
    signal rgb      : std_logic_vector(11 downto 0);
    signal typed    : boolean := false;
    -- a real number as the bits of a float
    function f32(x : real) return std_logic_vector is
        variable a : real := abs(x);
        variable e : integer := 127;
        variable m : integer;
        variable r : std_logic_vector(31 downto 0) := (others => '0');
    begin
        if a = 0.0 then return r; end if;
        while a >= 2.0 loop a := a / 2.0; e := e + 1; end loop;
        while a < 1.0 loop a := a * 2.0; e := e - 1; end loop;
        m := integer((a - 1.0) * 8388608.0);
        if m > 8388607 then m := 8388607; end if;
        if x < 0.0 then r(31) := '1'; end if;
        r(30 downto 23) := std_logic_vector(to_unsigned(e, 8));
        r(22 downto 0)  := std_logic_vector(to_unsigned(m, 23));
        return r;
    end function;
    signal trgb, prgb : std_logic_vector(11 downto 0);
    signal parea, plot_on, plot_clr, lab_we, tx_go, tx_done : std_logic;
    signal lab_addr, lab_data : std_logic_vector(7 downto 0);
    signal pstats   : std_logic_vector(383 downto 0);
    signal smp      : std_logic_vector(127 downto 0) := (others => '0');
    signal smp_stb  : std_logic := '0';
    signal pspec    : std_logic;
    signal pkdec    : unsigned(15 downto 0);
    signal ppeaks   : std_logic_vector(39 downto 0);
begin
    clk  <= not clk after 5 ns;
    pclk <= not pclk after 20 ns;

    u_term : entity work.term
        generic map (CLK_HZ => 1_000_000, ROWS => ROWS)
        port map (clk => clk, key => key, key_stb => key_stb,
                  scr_we => we, scr_addr => addr, scr_data => data,
                  top_row => top, cur_row => crow, cur_col => ccol, on_o => term_on,
                  out_ch => open, out_stb => open,
                  mode_can => '1', rx_byte => x"00", rx_byte_stb => '0', rx_sof => '0', rx_ok => '0',
                  rx_id => (others => '0'), rx_ide => '0',
                  tx_go => tx_go, tx_id => open, tx_dlc => open, tx_addr => (others => '0'), tx_data => open,
                  tx_done => tx_done, tx_ok => '1', ack_en => open, dvorak => open,
                  plot_on => plot_on, plot_clr => plot_clr, smp => open, smp_stb => open,
                  lab_we => lab_we, lab_addr => lab_addr, lab_data => lab_data, pstats => pstats,
                  spec => pspec, kdec => pkdec, peaks => ppeaks);

    -- the plot, fed with made-up samples (the terminal's own come from the bus)
    u_plot : entity work.vga_plot
        generic map (H_ACT => H_ACT, V_ACT => V_ACT, H_TOT => H_TOT, ROWS => ROWS)
        port map (clk => clk, clear => plot_clr, spec => pspec, kdec => pkdec, peaks => ppeaks,
                  smp => smp, smp_stb => smp_stb,
                  lab_we => lab_we, lab_addr => lab_addr, lab_data => lab_data, stats => pstats,
                  pclk => pclk, px_x => px_x, px_y => px_y, px_frame => px_frame, rgb => prgb, area => parea);
    rgb <= prgb when plot_on = '1' and parea = '1' else trgb;

    -- every frame the terminal sends is "acknowledged" at once
    process (clk)
    begin
        if rising_edge(clk) then
            tx_done <= tx_go;
        end if;
    end process;

    u_vterm : entity work.vga_term
        generic map (H_ACT => H_ACT, V_ACT => V_ACT, ROWS => ROWS)
        port map (clk => clk, scr_we => we, scr_addr => addr, scr_data => data,
                  top_row => top, cur_row => crow, cur_col => ccol,
                  pclk => pclk, px_x => px_x, px_y => px_y, px_frame => px_frame, rgb => trgb);

    process
        procedure typ(s : string) is
        begin
            for i in s'range loop
                wait until rising_edge(clk);
                key <= std_logic_vector(to_unsigned(character'pos(s(i)), 8)); key_stb <= '1';
                wait until rising_edge(clk);
                key_stb <= '0';
                wait for 2 us;
            end loop;
        end procedure;
    begin
        wait for 100 us;
        typ("x/h" & character'val(13));
        wait for 300 us;
        -- enough lines to make it scroll
        for i in 1 to 14 loop
            typ("/n " & integer'image(i * 9) & character'val(13));
        end loop;
        typ("/p 1e" & character'val(13));
        typ("/v -12.5 " & character'val(13));
        typ("The quick brown fox jumps over the lazy dog {}[]()<>|\/~^_`@#$%&*+-=;:'"",.?! 0123456789");
        wait for 300 us;
        if PLOT then
            typ(character'val(13) & "/g" & character'val(13));
            -- 700 samples: a ramp (1.0 to 1.7), a square wave (+-3), a triangle around -100, a constant 0.5
            for i in 0 to 699 loop
                wait until rising_edge(clk);
                smp( 31 downto  0) <= f32(1.0 + real(i) * 0.001);
                if (i / 50) mod 2 = 0 then smp(63 downto 32) <= f32(3.0); else smp(63 downto 32) <= f32(-3.0); end if;
                smp( 95 downto 64) <= f32(-100.0 + abs(real(i mod 200) - 100.0) * 0.25);
                smp(127 downto 96) <= f32(0.5);
                smp_stb <= '1';
                wait until rising_edge(clk);
                smp_stb <= '0';
                wait for 40 us;
            end loop;
            wait for 30 ms;                         -- (the labels are redone four times a "second")
        end if;
        if SPEC then
            -- 1200 samples at "100 a second": a tone in bin 64 (6.25 Hz) on an offset, two tones in bins
            -- 8 and 200 a hundred times apart, a slow tone (bin 3) with a ramp, a step
            typ(character'val(13) & "/f" & character'val(13));
            for i in 0 to 1199 loop
                wait until rising_edge(clk);
                smp( 31 downto  0) <= f32(5.0 + 0.3 * sin(MATH_2_PI * 64.0 * real(i) / 1024.0));
                smp( 63 downto 32) <= f32(2.0 * sin(MATH_2_PI * 8.0 * real(i) / 1024.0) + 0.02 * sin(MATH_2_PI * 200.0 * real(i) / 1024.0));
                smp( 95 downto 64) <= f32(40.0 * sin(MATH_2_PI * 3.0 * real(i) / 1024.0) + real(i) * 0.001);
                if i < 900 then smp(127 downto 96) <= f32(0.0); else smp(127 downto 96) <= f32(1.0); end if;
                smp_stb <= '1';
                wait until rising_edge(clk);
                smp_stb <= '0';
                wait for 120 us;
            end loop;
            wait for 30 ms;
            report "peak bins " & integer'image(to_integer(unsigned(ppeaks(9 downto 0)))) & " "
                   & integer'image(to_integer(unsigned(ppeaks(19 downto 10)))) & " "
                   & integer'image(to_integer(unsigned(ppeaks(29 downto 20)))) & " "
                   & integer'image(to_integer(unsigned(ppeaks(39 downto 30))));
            assert unsigned(ppeaks(9 downto 0)) = 64 report "tone in bin 64 not found" severity failure;
            assert unsigned(ppeaks(19 downto 10)) = 8 report "tone in bin 8 not found" severity failure;
            assert unsigned(ppeaks(29 downto 20)) = 3 report "tone in bin 3 not found" severity failure;
        end if;
        typed <= true;
        wait;
    end process;

    process
        file f : text;
        variable l : line;
        type t_pipe is array (0 to 5) of boolean;
        variable vis : t_pipe := (others => false);
        variable n_text, n_curs, n_pix : natural := 0;
        type t_n4 is array (0 to 3) of natural;
        variable n_tr : t_n4 := (others => 0);
        variable r, g, b : natural;
    begin
        wait until typed;
        if PPM_FILE /= "" then
            file_open(f, PPM_FILE, write_mode);
            write(l, string'("P3")); writeline(f, l);
            write(l, H_ACT); write(l, string'(" ")); write(l, V_ACT); writeline(f, l);
            write(l, string'("255")); writeline(f, l);
        end if;
        -- a frame pulse so that the screen side takes the cursor and scroll position
        for i in 0 to 3 loop
            wait until rising_edge(pclk); px_frame <= '1';
            wait until rising_edge(pclk); px_frame <= '0';
        end loop;
        for y in 0 to V_TOT - 1 loop
            for x in 0 to H_TOT - 1 loop
                px_x <= to_unsigned(x, 12); px_y <= to_unsigned(y, 12);
                wait until rising_edge(pclk);
                -- rgb for the pixel given five clocks ago
                if vis(4) then
                    r := to_integer(unsigned(rgb(11 downto 8))); g := to_integer(unsigned(rgb(7 downto 4)));
                    b := to_integer(unsigned(rgb(3 downto 0)));
                    n_pix := n_pix + 1;
                    if rgb = x"BFC" then n_text := n_text + 1; end if;
                    if rgb = x"FD0" then n_curs := n_curs + 1; end if;
                    if rgb = x"4F6" then n_tr(0) := n_tr(0) + 1; end if;
                    if rgb = x"FB2" then n_tr(1) := n_tr(1) + 1; end if;
                    if rgb = x"5CF" then n_tr(2) := n_tr(2) + 1; end if;
                    if rgb = x"F6A" then n_tr(3) := n_tr(3) + 1; end if;
                    if PPM_FILE /= "" then
                        write(l, r * 17); write(l, string'(" ")); write(l, g * 17); write(l, string'(" ")); write(l, b * 17);
                        writeline(f, l);
                    end if;
                end if;
                vis := (x < H_ACT and y < V_ACT) & vis(0 to 4);
            end loop;
        end loop;
        report "pixels " & integer'image(n_pix) & ", text " & integer'image(n_text) & ", cursor " & integer'image(n_curs);
        assert n_pix = H_ACT * V_ACT report "wrong number of pixels" severity failure;
        report "trace pixels " & integer'image(n_tr(0)) & " " & integer'image(n_tr(1)) & " " & integer'image(n_tr(2)) & " " & integer'image(n_tr(3));
        if SPEC then
            assert n_tr(0) >= 600 and n_tr(1) >= 600 and n_tr(2) >= 600 and n_tr(3) >= 600 report "spectrum traces" severity failure;
        elsif PLOT then
            -- 640 columns of each trace, and the square wave's edges on top of that
            assert n_tr(0) >= 600 and n_tr(0) < 1500 report "ramp trace" severity failure;
            assert n_tr(1) >= 600 + 10 * 60 report "square wave trace" severity failure;
            assert n_tr(2) >= 600 and n_tr(2) < 1500 report "triangle trace" severity failure;
            assert n_tr(3) >= 600 and n_tr(3) <= 640 report "constant trace" severity failure;
            assert n_text > 1500 report "text pixels out of range" severity failure;
        else
            assert n_text > 4000 and n_text < 40000 report "text pixels out of range" severity failure;
            assert n_curs > 60 and n_curs <= 128 report "no cursor block" severity failure;
        end if;
        report "TB PASSED";
        finish;
    end process;
end architecture sim;
