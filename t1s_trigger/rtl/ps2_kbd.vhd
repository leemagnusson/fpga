-- PS/2 keyboard to ASCII. On the Basys 3 the USB socket's keyboard arrives
-- as PS/2 (the board's PIC translates), scan code set 2.
--
-- A frame is start, 8 data bits LSB first, odd parity, stop, each valid on
-- the falling edge of the keyboard's clock (10 to 17 kHz). Makes give a
-- character; F0 (break) and E0 (extended) prefixes are followed. US layout,
-- QWERTY or Dvorak (input dvorak), with shift, caps lock and control (Ctrl-C
-- gives 3 and so on).
--   Enter 0D, Backspace 08, Tab 09, Esc 1B
--   Up 80, Down 81, Left 82, Right 83, Home 84, End 85, Delete 86 (the terminal's own codes)
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ps2_kbd is
    port (
        clk      : in  std_logic;
        ps2_clk  : in  std_logic;
        ps2_data : in  std_logic;
        dvorak   : in  std_logic := '0';
        key      : out std_logic_vector(7 downto 0) := (others => '0');
        key_stb  : out std_logic := '0';
        raw      : out std_logic_vector(63 downto 0)     -- the last eight scan codes, newest in the low byte
    );
end entity ps2_kbd;

architecture rtl of ps2_kbd is
    type t_map is array (0 to 127) of character;
    constant NUL : character := character'val(0);
    -- the same key under the two layouts
    constant QW : string := "-=qwertyuiop[]asdfghjkl;'zxcvbnm,./" & "_+QWERTYUIOP{}ASDFGHJKL:""ZXCVBNM<>?";
    constant DV : string := "[]',.pyfgcrl/=aoeuidhtns-;qjkxbmwvz" & "{}""<>PYFGCRL?+AOEUIDHTNS_:QJKXBMWVZ";
    function make_map(shifted : boolean; dvor : boolean) return t_map is
        variable m : t_map := (others => NUL);
        -- a key of the main block
        procedure k(code : natural; lo, hi : character) is
            variable c : character;
        begin
            if shifted then c := hi; else c := lo; end if;
            if dvor then
                for i in QW'range loop
                    if QW(i) = c then c := DV(i); exit; end if;
                end loop;
            end if;
            m(code) := c;
        end procedure;
        -- a key that is the same in both
        procedure kp(code : natural; c : character) is
        begin
            m(code) := c;
        end procedure;
    begin
        assert QW'length = DV'length report "ps2_kbd: layout tables differ in length" severity failure;
        k(16#1C#, 'a', 'A'); k(16#32#, 'b', 'B'); k(16#21#, 'c', 'C'); k(16#23#, 'd', 'D');
        k(16#24#, 'e', 'E'); k(16#2B#, 'f', 'F'); k(16#34#, 'g', 'G'); k(16#33#, 'h', 'H');
        k(16#43#, 'i', 'I'); k(16#3B#, 'j', 'J'); k(16#42#, 'k', 'K'); k(16#4B#, 'l', 'L');
        k(16#3A#, 'm', 'M'); k(16#31#, 'n', 'N'); k(16#44#, 'o', 'O'); k(16#4D#, 'p', 'P');
        k(16#15#, 'q', 'Q'); k(16#2D#, 'r', 'R'); k(16#1B#, 's', 'S'); k(16#2C#, 't', 'T');
        k(16#3C#, 'u', 'U'); k(16#2A#, 'v', 'V'); k(16#1D#, 'w', 'W'); k(16#22#, 'x', 'X');
        k(16#35#, 'y', 'Y'); k(16#1A#, 'z', 'Z');
        k(16#45#, '0', ')'); k(16#16#, '1', '!'); k(16#1E#, '2', '@'); k(16#26#, '3', '#');
        k(16#25#, '4', '$'); k(16#2E#, '5', '%'); k(16#36#, '6', '^'); k(16#3D#, '7', '&');
        k(16#3E#, '8', '*'); k(16#46#, '9', '(');
        k(16#0E#, '`', '~'); k(16#4E#, '-', '_'); k(16#55#, '=', '+'); k(16#5D#, '\', '|');
        k(16#54#, '[', '{'); k(16#5B#, ']', '}'); k(16#4C#, ';', ':'); k(16#52#, ''', '"');
        k(16#41#, ',', '<'); k(16#49#, '.', '>'); k(16#4A#, '/', '?'); k(16#29#, ' ', ' ');
        k(16#5A#, character'val(13), character'val(13));
        k(16#66#, character'val(8),  character'val(8));
        k(16#0D#, character'val(9),  character'val(9));
        k(16#76#, character'val(27), character'val(27));
        -- keypad
        kp(16#70#, '0'); kp(16#69#, '1'); kp(16#72#, '2'); kp(16#7A#, '3');
        kp(16#6B#, '4'); kp(16#73#, '5'); kp(16#74#, '6'); kp(16#6C#, '7');
        kp(16#75#, '8'); kp(16#7D#, '9'); kp(16#71#, '.'); kp(16#79#, '+');
        kp(16#7B#, '-'); kp(16#7C#, '*');
        return m;
    end function;
    constant MAP_LO : t_map := make_map(false, false);
    constant MAP_HI : t_map := make_map(true, false);
    constant DVK_LO : t_map := make_map(false, true);
    constant DVK_HI : t_map := make_map(true, true);

    signal c0, c1, c2, d0, d1 : std_logic := '1';
    signal filt     : unsigned(3 downto 0) := (others => '1');
    signal cq, cq_d : std_logic := '1';
    signal sh       : std_logic_vector(10 downto 0) := (others => '1');
    signal nbits    : natural range 0 to 11 := 0;
    signal idle_cnt : unsigned(16 downto 0) := (others => '0');
    signal brk, ext : std_logic := '0';
    signal shift_l, shift_r, ctrl, caps : std_logic := '0';
    signal raw_r    : std_logic_vector(63 downto 0) := (others => '0');
begin
    raw <= raw_r;

    process (clk)
        variable code : std_logic_vector(7 downto 0);
        variable par  : std_logic;
        variable c    : character;
        variable v    : unsigned(7 downto 0);
        variable up   : boolean;
        variable xk   : unsigned(7 downto 0);
    begin
        if rising_edge(clk) then
            key_stb <= '0';
            c0 <= ps2_clk; c1 <= c0; c2 <= c1;
            d0 <= ps2_data; d1 <= d0;
            -- the clock line is slow and can ring: it has to hold for 16 clocks
            if c1 /= c2 then
                filt <= (others => '0');
            elsif filt /= 15 then
                filt <= filt + 1;
            else
                cq <= c2;
            end if;
            cq_d <= cq;

            -- a frame that stops halfway (a glitch, a keyboard plugged in) is dropped after 1.3 ms
            if cq_d = '1' and cq = '0' then
                idle_cnt <= (others => '0');
            elsif idle_cnt(16) = '0' then
                idle_cnt <= idle_cnt + 1;
            else
                nbits <= 0;
            end if;

            if cq_d = '1' and cq = '0' then
                sh <= d1 & sh(10 downto 1);
                if nbits = 10 then
                    nbits <= 0;
                    xk   := (others => '0');
                    code := sh(9 downto 2);           -- (sh is one bit behind: start, d0..d7, parity now in 10..1)
                    par  := sh(10);
                    for i in 0 to 7 loop
                        par := par xor code(i);
                    end loop;
                    raw_r <= raw_r(55 downto 0) & code;
                    if sh(1) = '0' and d1 = '1' and par = '1' then
                        up := brk = '1';
                        brk <= '0'; ext <= '0';
                        if code = x"F0" then
                            brk <= '1'; ext <= ext;
                        elsif code = x"E0" then
                            ext <= '1'; brk <= brk;
                        elsif code = x"12" and ext = '0' then
                            shift_l <= not brk;
                        elsif code = x"59" then
                            shift_r <= not brk;
                        elsif code = x"14" then
                            ctrl <= not brk;
                        elsif code = x"58" then
                            if not up then caps <= not caps; end if;
                        elsif not up and code(7) = '0' then
                            if ext = '1' then
                                -- extended keys: keypad Enter and '/', the cursor keys; the rest is dropped
                                -- (their codes are set as numbers below: they are not characters)
                                c := NUL;
                                case code is
                                    when x"5A" => c := character'val(13);
                                    when x"4A" => c := '/';
                                    when x"75" => xk := x"80";
                                    when x"72" => xk := x"81";
                                    when x"6B" => xk := x"82";
                                    when x"74" => xk := x"83";
                                    when x"6C" => xk := x"84";
                                    when x"69" => xk := x"85";
                                    when x"71" => xk := x"86";
                                    when others => null;
                                end case;
                            elsif (shift_l or shift_r) = '1' then
                                if dvorak = '1' then
                                    c := DVK_HI(to_integer(unsigned(code(6 downto 0))));
                                else
                                    c := MAP_HI(to_integer(unsigned(code(6 downto 0))));
                                end if;
                            elsif dvorak = '1' then
                                c := DVK_LO(to_integer(unsigned(code(6 downto 0))));
                            else
                                c := MAP_LO(to_integer(unsigned(code(6 downto 0))));
                            end if;
                            v := to_unsigned(character'pos(c), 8);
                            if xk /= 0 then v := xk; end if;
                            if v >= 16#80# then
                                null;                       -- a cursor key: as it is
                            elsif caps = '1' and ((v >= 16#41# and v <= 16#5A#) or (v >= 16#61# and v <= 16#7A#)) then
                                v := v xor x"20";
                            end if;
                            if ctrl = '1' and v >= 16#40# and v < 16#80# then
                                v := v and x"1F";
                            end if;
                            if v /= 0 then
                                key <= std_logic_vector(v);
                                key_stb <= '1';
                            end if;
                        end if;
                    end if;
                else
                    nbits <= nbits + 1;
                end if;
            end if;
        end if;
    end process;
end architecture rtl;
