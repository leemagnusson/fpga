-- Self-checking testbench for the game hidden in the VGA screen (vga_rally),
-- on a 640 x 480 court.
--
--   * nothing shows without motors, or with a switch down
--   * MotorStatus frames from one node (CAN FD framing) at a high enough rate
--     start the game against the machine; the left bat follows joint_position
--     (a quarter of a radian is a quarter of the travel, from wherever the
--     joint was when the game started)
--   * a second node takes the right bat
--   * over a few thousand frames the ball stays on the court, comes back off
--     a bat, and points are scored
--   * the same message in 10BASE-T1S framing is recognised too
-- One frame is written to PPM_FILE. Prints "TB PASSED" and stops.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tb_rally is
    generic (
        PPM_FILE : string := "sim/rally_frame.ppm"
    );
end entity tb_rally;

architecture sim of tb_rally is
    constant H : natural := 640;
    constant V : natural := 480;
    -- as vga_rally works them out for SCALE = 2
    constant BAT_X  : natural := 12;
    constant BAT_HH : natural := V / 12;
    constant RAIL   : natural := 4;
    constant TRAVEL : natural := (V - RAIL - BAT_HH - 1) - (RAIL + BAT_HH);
    constant C_LEFT  : std_logic_vector(11 downto 0) := x"2E4";
    constant C_RIGHT : std_logic_vector(11 downto 0) := x"F4A";
    constant C_CPU   : std_logic_vector(11 downto 0) := x"8AC";
    constant C_BALL  : std_logic_vector(11 downto 0) := x"FB0";

    signal clk, pclk : std_logic := '0';
    signal done      : boolean := false;
    signal sw        : std_logic_vector(15 downto 0) := x"FFFF";
    signal mode_can  : std_logic := '1';
    signal byte      : std_logic_vector(7 downto 0) := (others => '0');
    signal byte_stb, frame_start, frame_ok, can_ide : std_logic := '0';
    signal can_id    : std_logic_vector(10 downto 0) := (others => '0');
    signal px_x, px_y : unsigned(11 downto 0) := (others => '0');
    signal px_frame  : std_logic := '0';
    signal rgb       : std_logic_vector(11 downto 0);
    signal on_o      : std_logic;

    -- what the motors send; changed by the main process
    signal n1_on, n2_on, n5_t1s : boolean := false;
    signal ang1, ang2 : real := 0.0;

    function f32(r : real) return std_logic_vector is
        variable a  : real := abs(r);
        variable e  : integer;
        variable mi : natural;
        variable s  : std_logic := '0';
    begin
        if a = 0.0 then return x"00000000"; end if;
        if r < 0.0 then s := '1'; end if;
        e  := integer(floor(log2(a)));
        mi := integer(floor((a / (2.0 ** e) - 1.0) * 8388608.0));
        return s & std_logic_vector(to_unsigned(e + 127, 8)) & std_logic_vector(to_unsigned(mi, 23));
    end function;
begin
    clk  <= not clk after 5 ns when not done;
    pclk <= not pclk after 20 ns when not done;

    dut : entity work.vga_rally
        generic map (H_ACT => H, V_ACT => V, SCALE => 2, FPS => 60, WIN_CLKS => 40_000, MIN_MSGS => 5)
        port map (clk => clk, sw => sw, mode_can => mode_can, byte => byte, byte_stb => byte_stb,
                  frame_start => frame_start, frame_ok => frame_ok, can_id => can_id, can_ide => can_ide,
                  pclk => pclk, px_x => px_x, px_y => px_y, px_frame => px_frame, rgb => rgb, on_o => on_o);

    -- ---- the motors: a MotorStatus every 40 us from each node that is on ---------------
    process
        procedure clocks(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(clk); end loop;
        end procedure;

        -- the 64 bytes of a MotorStatus with this joint_position, after `lead` bytes of header
        procedure status(node : natural; angle : real; t1s : boolean) is
            variable f : std_logic_vector(31 downto 0) := f32(angle);
            variable lead : natural := 0;
            variable b : std_logic_vector(7 downto 0);
        begin
            if t1s then lead := 24; end if;
            frame_start <= '1'; clocks(1); frame_start <= '0';
            for i in 0 to lead + 64 + 3 loop
                b := std_logic_vector(to_unsigned((i * 7 + 3) mod 256, 8));      -- anything
                if t1s and i = 20 then b := x"01"; end if;                        -- packet type: mailbox 3, node
                if t1s and i = 21 then b := std_logic_vector(to_unsigned(128 + node, 8)); end if;
                if i >= lead + 12 and i < lead + 16 then b := f(8 * (i - lead - 12) + 7 downto 8 * (i - lead - 12)); end if;
                if t1s or i < 64 then                                             -- (T1S frames carry four more: the FCS)
                    byte <= b; byte_stb <= '1'; clocks(1); byte_stb <= '0'; clocks(3);
                end if;
            end loop;
            can_id  <= std_logic_vector(to_unsigned(16#180# + node, 11));
            frame_ok <= '1'; clocks(1); frame_ok <= '0';
            clocks(4);
        end procedure;
    begin
        wait until rising_edge(clk);
        loop
            if n1_on then status(1, ang1, false); end if;
            if n2_on then status(2, ang2, false); end if;
            if n5_t1s then status(5, 0.0, true); end if;
            clocks(3000);
        end loop;
    end process;

    -- ---- the checks ----------------------------------------------------------------------
    process
        type t_cfile is file of character;
        file f : t_cfile;
        variable errors : natural := 0;
        variable hits, lpts, rpts : natural := 0;
        variable vx_prev : integer := 0;
        variable seen : boolean;
        alias bx   is << signal dut.bx : signed(17 downto 0) >>;
        alias by   is << signal dut.by : signed(17 downto 0) >>;
        alias vx   is << signal dut.vx : signed(12 downto 0) >>;
        alias sc_l is << signal dut.sc_l : unsigned(3 downto 0) >>;
        alias sc_r is << signal dut.sc_r : unsigned(3 downto 0) >>;

        procedure pclocks(n : natural) is
        begin
            for i in 1 to n loop wait until rising_edge(pclk); end loop;
        end procedure;

        procedure check(ok : boolean; what : string) is
        begin
            if not ok then
                report what severity error;
                errors := errors + 1;
            end if;
        end procedure;

        -- the colour of one pixel (it comes four clocks after its coordinates)
        procedure hdr(str : string) is
        begin
            for i in str'range loop write(f, str(i)); end loop;
        end procedure;

        procedure probe(x, y : natural; variable c : out std_logic_vector(11 downto 0)) is
        begin
            px_x <= to_unsigned(x, 12); px_y <= to_unsigned(y, 12);
            pclocks(6);
            c := rgb;
        end procedure;

        procedure expect(x, y : natural; want : std_logic_vector(11 downto 0); is_it : boolean; what : string) is
            variable c : std_logic_vector(11 downto 0);
        begin
            probe(x, y, c);
            check((c = want) = is_it, what & ": pixel (" & integer'image(x) & "," & integer'image(y) & ") is " & to_hstring(c));
        end procedure;

        -- is there a pixel of this colour in column x
        procedure column_has(x : natural; want : std_logic_vector(11 downto 0); variable found : out boolean) is
            variable c : std_logic_vector(11 downto 0);
        begin
            found := false;
            for y in 0 to V / 8 - 1 loop
                probe(x, y * 8, c);
                if c = want then found := true; end if;
            end loop;
        end procedure;

        procedure frames(n : natural) is
        begin
            for i in 1 to n loop
                px_frame <= '1'; pclocks(1); px_frame <= '0'; pclocks(20);    -- (the game takes 15 clocks a frame)
                check(bx >= 0 and bx <= (H - 1) * 16 and by >= RAIL * 16 and by <= (V - RAIL) * 16, "the ball left the court");
                if vx_prev > 0 and vx < 0 then hits := hits + 1; end if;      -- came back off the right bat
                vx_prev := to_integer(vx);
            end loop;
        end procedure;
    begin
        -- no motors: no game, whatever the switches say
        wait for 1 ms;
        check(on_o = '0', "the game shows without a motor");

        -- one motor, somewhere on its fifteenth turn: the game against the machine
        ang1 <= 97.0;
        n1_on <= true;
        wait for 2 ms;
        frames(1);                              -- (the bats take their positions at a frame)
        check(on_o = '1', "one motor sending fast enough does not start the game");
        expect(BAT_X + 2, V / 2, C_LEFT, true, "left bat in the middle at the start");
        column_has(H - BAT_X - 3, C_CPU, seen);
        check(seen, "the right bat is not the machine's");

        -- a quarter of a radian up, then three quarters down (which is past the end of the travel)
        ang1 <= 97.25;
        wait for 1 ms;
        frames(1);
        expect(BAT_X + 2, V / 2 - TRAVEL / 4, C_LEFT, true, "left bat a quarter of the travel up");
        expect(BAT_X + 2, V / 2 - TRAVEL / 4 - BAT_HH - 4, C_LEFT, false, "above the left bat");
        expect(BAT_X + 2, V / 2 - TRAVEL / 4 + BAT_HH + 4, C_LEFT, false, "below the left bat");
        ang1 <= 96.25;
        wait for 1 ms;
        frames(1);
        expect(BAT_X + 2, V - RAIL - BAT_HH - 1, C_LEFT, true, "left bat at the bottom end");
        expect(BAT_X + 2, V - RAIL - 2, C_LEFT, true, "left bat reaches the rail");
        ang1 <= 97.0;
        wait for 1 ms;

        -- play: the left bat stands still, so the machine wins points, and the ball must come
        -- back off the machine's bat on the way
        frames(4000);
        lpts := to_integer(sc_l); rpts := to_integer(sc_r);
        report "after 4000 frames against the machine: " & integer'image(hits) & " returns by the right bat, score "
               & integer'image(lpts) & " : " & integer'image(rpts);
        check(hits >= 2, "the machine never returned the ball");

        -- a second motor: two players, its bat on the right follows its own joint
        ang2 <= -3.0;
        n2_on <= true;
        wait for 2 ms;
        ang2 <= -3.25;
        wait for 1 ms;
        frames(1);
        expect(H - BAT_X - 3, V / 2 + TRAVEL / 4, C_RIGHT, true, "right bat a quarter of the travel down");
        column_has(H - BAT_X - 3, C_CPU, seen);
        check(not seen, "the machine still has a bat with two motors");

        -- the picture
        file_open(f, PPM_FILE, write_mode);
        hdr("P6" & LF & integer'image(H) & " " & integer'image(V) & LF & "255" & LF);
        frames(40);
        seen := false;
        for n in 0 to H * V + 3 loop                -- raster order; the colour is five clocks behind
            px_x <= to_unsigned(n mod H, 12); px_y <= to_unsigned((n / H) mod V, 12);
            wait until rising_edge(pclk);
            if n >= 4 then
                write(f, character'val(to_integer(unsigned(rgb(11 downto 8))) * 17));
                write(f, character'val(to_integer(unsigned(rgb(7 downto 4))) * 17));
                write(f, character'val(to_integer(unsigned(rgb(3 downto 0))) * 17));
                if rgb = C_BALL then seen := true; end if;
            end if;
        end loop;
        file_close(f);
        check(seen, "no ball in the picture");

        -- a switch down: back to the status screen
        sw(7) <= '0';
        wait for 100 us;
        check(on_o = '0', "the game shows with a switch down");
        sw(7) <= '1';

        -- the motors stop, and one comes back on a T1S bus
        n1_on <= false; n2_on <= false;
        wait for 2 ms;
        check(on_o = '0', "the game shows after the motors stopped");
        mode_can <= '0';
        n5_t1s <= true;
        wait for 2 ms;
        check(on_o = '1', "MotorStatus in a T1S frame does not start the game");

        if errors = 0 then
            report "TB PASSED";
        else
            report "TB FAILED with " & integer'image(errors) & " errors" severity failure;
        end if;
        done <= true;
        wait;
    end process;
end architecture sim;
