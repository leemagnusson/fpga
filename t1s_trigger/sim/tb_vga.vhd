-- Self-checking testbench for the VGA status screen. Steps the scroll speed
-- down once, feeds vga_status made-up counters and events until the graphs
-- are full (a column per line instead of per frame, FAST_TICK_LINES), holds
-- the picture still, then follows one frame pixel by pixel:
--   * hsync and vsync must be where the mode table says, on every clock
--   * a handful of pixels of the text must have the right colour, among
--     them the mark spacing of the second speed
--   * each graph must have drawn something
-- The frame is written to PPM_FILE (binary PPM; sim/ppm2png.py turns it into a
-- PNG). Prints "TB PASSED" and stops.
--
-- Generics: MODE is the video mode (vga_pkg), CAN picks the CAN screen.
-- REAL_FRAMES = n runs the real column timing instead: n frames at one column
-- per frame with the bus always busy, after which the bus load graph must
-- hold n full columns and nothing else.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.vga_pkg.all;
use work.trig_screen_pkg.all;

entity tb_vga is
    generic (
        MODE     : natural := 0;
        CAN      : boolean := false;
        REAL_FRAMES : natural := 0;
        PPM_FILE : string  := "sim/vga_frame.ppm"
    );
end entity tb_vga;

architecture sim of tb_vga is
    constant M     : t_vmode := VMODES(MODE);
    constant S     : natural := M.scale;
    constant H_TOT : natural := M.h_act + M.h_fp + M.h_sync + M.h_bp;
    constant V_TOT : natural := M.v_act + M.v_fp + M.v_sync + M.v_bp;
    -- clk cycles per graph column: one line of the picture
    constant TICK  : natural := integer(real(H_TOT) * real(M.div) * M.odiv / M.mult);

    signal clk      : std_logic := '0';
    signal run_clk  : boolean := true;
    signal pclk     : std_logic := '0';
    signal slower, hold : std_logic := '0';
    signal sw       : std_logic_vector(15 downto 0) := x"5" & "1011" & "11111011";   -- node 5, SW2 and SW10 off
    signal rates    : t_rates(0 to N_RATES - 1) := (others => x"00000");
    signal sqi      : unsigned(4 downto 0) := (others => '0');
    signal sqi_valid, ev_good, ev_start, ev_err, activity : std_logic := '0';
    signal mode_can : std_logic;
    signal r, g, b  : std_logic_vector(3 downto 0);
    signal hs, vs   : std_logic;
    signal done     : boolean := false;
    signal filled   : boolean := false;

    function fast_lines return natural is
    begin
        if REAL_FRAMES = 0 then return 1; else return 0; end if;
    end function;
    function on_vsync(level : std_logic) return boolean is
    begin
        if M.sync_pos then return level = '1'; else return level = '0'; end if;
    end function;
begin
    clk <= not clk after 5 ns when run_clk and not done;
    mode_can <= '1' when CAN else '0';

    pclk <= not pclk after (5.0 * real(M.div) * M.odiv / M.mult) * 1 ns when not done;   -- as vga_clk makes it

    dut : entity work.vga_status
        generic map (MODE => MODE, FAST_TICK_LINES => fast_lines)
        port map (
            clk => clk, sw => sw, plca_synced => '1', mode_can => mode_can,
            rates => rates, sqi_last => to_unsigned(31, 5), sqi_min => to_unsigned(7, 5),
            sqi => sqi, sqi_valid => sqi_valid, ev_good => ev_good, ev_start => ev_start, ev_err => ev_err, activity => activity,
            faster => '0', slower => slower, hold => hold,
            pclk => pclk, vga_r => r, vga_g => g, vga_b => b, vga_hs => hs, vga_vs => vs);

    rates(0) <= x"12345";      -- BCN / SOF
    rates(1) <= x"00007";
    rates(2) <= x"99999";
    rates(4) <= x"01500";
    rates(13) <= x"00042";

    -- ---- made-up traffic: one column every TICK clocks -------------------------
    process
        variable n     : natural := 0;       -- column
        variable k     : natural;
        variable want  : natural;            -- good frames in this column
        variable errs  : natural;
        variable duty  : natural;
    begin
        if REAL_FRAMES > 0 then
            -- the bus busy all the time, for REAL_FRAMES frames
            activity <= '1';
            wait until rising_edge(pclk) and on_vsync(vs);       -- the first column is a part of a frame: drop it
            wait until rising_edge(pclk) and not on_vsync(vs);
            for i in 1 to REAL_FRAMES loop
                wait until rising_edge(pclk) and on_vsync(vs);
                wait until rising_edge(pclk) and not on_vsync(vs);
            end loop;
            hold <= '1';
            wait until rising_edge(clk);
            wait until rising_edge(clk);
            run_clk <= false;
            filled  <= true;
            wait;
        end if;
        wait until rising_edge(clk);
        slower <= '1';                      -- from a column every frame to one every two
        wait until rising_edge(clk);
        slower <= '0';
        for i in 1 to 3 * TICK loop wait until rising_edge(clk); end loop;   -- the graphs are cleared
        while n < M.h_act + 60 loop
            -- a ramp with a step in it, bursts of errors, a triangle of load, SQI+ sweeping down and up
            want := (n mod 400) / 4 + 5;
            if (n / 300) mod 2 = 1 then want := want / 4; end if;
            if n mod 97 < 6 then errs := 1 + n mod 7; else errs := 0; end if;
            if (n / 100) mod 2 = 0 then duty := n mod 100; else duty := 99 - n mod 100; end if;
            for c in 0 to TICK - 1 loop
                ev_good   <= '0'; ev_start <= '0'; ev_err <= '0'; sqi_valid <= '0';
                if c mod 2 = 1 and c / 2 < want then ev_good <= '1'; end if;
                if c mod 2 = 0 and c / 2 < want + errs then ev_start <= '1'; end if;
                if c mod 16 = 3 and c / 16 < errs then ev_err <= '1'; end if;
                if c * 100 < duty * TICK then activity <= '1'; else activity <= '0'; end if;
                if c = 50 then
                    k := (n / 8) mod 62;
                    if k > 31 then k := 62 - k; end if;
                    sqi <= to_unsigned(k, 5);
                    sqi_valid <= '1';
                end if;
                wait until rising_edge(clk);
            end loop;
            n := n + 1;
        end loop;
        ev_good <= '0'; ev_start <= '0'; ev_err <= '0'; sqi_valid <= '0';
        hold <= '1';
        for i in 1 to 2 * TICK loop wait until rising_edge(clk); end loop;
        run_clk <= false;                   -- freeze the picture
        filled  <= true;
        wait;
    end process;

    -- ---- follow one frame ------------------------------------------------------
    process
        type t_cfile is file of character;
        file f       : t_cfile;
        variable x, y : natural;
        variable px  : std_logic_vector(11 downto 0);
        variable act_hs, act_vs, want_hs, want_vs : boolean;
        variable errors : natural := 0;
        variable n_graph : integer_vector(0 to 3) := (others => 0);
        variable n_text  : natural := 0;
        constant TC  : natural := M.h_act / (6 * S);
        constant PW  : natural := TC / 4;
        constant GH  : natural := (M.v_act - 6 * 8 * S) / 4 - 8 * S - 2 * S;    -- plot height, as in vga_status

        procedure hdr(str : string) is
        begin
            for i in str'range loop write(f, str(i)); end loop;
        end procedure;

        -- the pixel at font pixel (fx, fy) of text cell (row, col)
        procedure expect(row, col, fx, fy : natural; want : std_logic_vector(11 downto 0); what : string) is
        begin
            if x = (col * 6 + fx) * S and y = (row * 8 + fy) * S and px /= want then
                report what & ": pixel is " & to_hstring(px) & ", expected " & to_hstring(want) severity error;
                errors := errors + 1;
            end if;
        end procedure;

        function sync_on(level : std_logic) return boolean is
        begin
            if M.sync_pos then return level = '1'; else return level = '0'; end if;
        end function;
    begin
        wait until filled;
        -- two frames for the scale to settle, then line up on the end of a vsync pulse
        for i in 1 to 2 loop
            wait until rising_edge(pclk) and sync_on(vs);
            wait until rising_edge(pclk) and not sync_on(vs);
        end loop;
        x := 0;
        y := M.v_act + M.v_fp + M.v_sync;
        file_open(f, PPM_FILE, write_mode);
        hdr("P6" & LF & integer'image(M.h_act) & " " & integer'image(M.v_act) & LF & "255" & LF);

        for n in 1 to H_TOT * V_TOT loop
            px := r & g & b;
            want_hs := x >= M.h_act + M.h_fp and x < M.h_act + M.h_fp + M.h_sync;
            want_vs := y >= M.v_act + M.v_fp and y < M.v_act + M.v_fp + M.v_sync;
            if sync_on(hs) /= want_hs or sync_on(vs) /= want_vs then
                if errors < 5 then
                    report "sync wrong at x=" & integer'image(x) & " y=" & integer'image(y) severity error;
                end if;
                errors := errors + 1;
            end if;
            if x < M.h_act and y < M.v_act then
                write(f, character'val(to_integer(unsigned(r)) * 17));
                write(f, character'val(to_integer(unsigned(g)) * 17));
                write(f, character'val(to_integer(unsigned(b)) * 17));
                case px is
                    when x"0C0" => n_graph(0) := n_graph(0) + 1;
                    when x"E22" => n_graph(1) := n_graph(1) + 1;
                    when x"09D" => n_graph(2) := n_graph(2) + 1;
                    when x"DA0" => n_graph(3) := n_graph(3) + 1;
                    when x"FFF" => n_text := n_text + 1;
                    when others => null;
                end case;
                -- header: '1' of "10BASE-T1S" / 'C' of "CAN" (top rows 00100 / 01110), yellow
                expect(0, 0, 2, 0, x"FE0", "header, first character");
                expect(0, 0, 0, 0, x"000", "header, left of the first character");
                -- table: entry 0 on (white), entry 2 off (grey; 'S' top row is .####), entry 11 cyan
                expect(2, 0, 2, 0, x"FFF", "entry 0 name");
                expect(2, 2 * PW, 2, 0, x"777", "entry 2 name, switch off");
                expect(4, 3 * PW, 2, 0, x"0CF", "TRG name");
                -- entry 0 = 12345: '1' in the first digit cell; entry 1 = 7: blank, then '7'
                expect(2, 4, 2, 0, x"FFF", "entry 0 count, first digit");
                expect(2, PW + 4, 2, 0, x"000", "entry 1 count, leading zero blank");
                expect(2, PW + 8, 0, 0, x"FFF", "entry 1 count, last digit");
                -- entry 2 = 99999 with its switch off
                expect(2, 2 * PW + 4, 2, 0, x"777", "entry 2 count, grey");
                -- mark spacing of the second speed, "2 S PER MARK": the '2' (top row .###.) where the
                -- first speed has a '1' (..#..)
                if REAL_FRAMES = 0 then
                    expect(6, TC - 12, 1, 0, x"777", "mark spacing after one step slower");
                else
                    expect(6, TC - 12, 1, 0, x"000", "mark spacing at the first speed");
                    expect(6, TC - 12, 2, 0, x"777", "mark spacing at the first speed");
                end if;
                if not CAN then
                    expect(0, 12, 0, 0, x"0E0", "PLCA in green");
                    -- NODE 5: '5' top row 11111; SQI+ 31: '3' top row 11111, WORST 7: blank then '7'
                    expect(0, 23, 0, 0, x"FFF", "node number");
                    expect(0, 31, 0, 0, x"FFF", "SQI+ tens");
                    expect(0, 41, 2, 3, x"000", "worst SQI+ tens blank");
                    expect(0, 42, 0, 0, x"FFF", "worst SQI+ ones");
                end if;
            end if;
            if x = H_TOT - 1 then
                x := 0;
                if y = V_TOT - 1 then y := 0; else y := y + 1; end if;
            else
                x := x + 1;
            end if;
            wait until rising_edge(pclk);
        end loop;
        file_close(f);

        report "graph pixels: " & integer'image(n_graph(0)) & " " & integer'image(n_graph(1)) & " "
               & integer'image(n_graph(2)) & " " & integer'image(n_graph(3)) & ", white text pixels " & integer'image(n_text);
        if REAL_FRAMES > 0 then
            -- every column of the bus load graph is full height or empty: count the columns
            report "bus load columns: " & integer'image(n_graph(2)) & " pixels, plot height " & integer'image(GH);
            if n_graph(2) < (REAL_FRAMES - 1) * GH or n_graph(2) > (REAL_FRAMES + 1) * GH
               or n_graph(0) /= 0 or n_graph(1) /= 0 or n_graph(3) /= 0 then
                report "expected " & integer'image(REAL_FRAMES) & " full columns of bus load and nothing else" severity error;
                errors := errors + 1;
            end if;
        end if;
        for i in 0 to 3 loop
            if n_graph(i) < 200 and REAL_FRAMES = 0 then
                report "graph " & integer'image(i) & " is empty" severity error;
                errors := errors + 1;
            end if;
        end loop;
        if n_text < 500 then
            report "too little text" severity error;
            errors := errors + 1;
        end if;
        if errors = 0 then
            report "TB PASSED";
        else
            report "TB FAILED with " & integer'image(errors) & " errors" severity failure;
        end if;
        done <= true;
        wait;
    end process;
end architecture sim;
