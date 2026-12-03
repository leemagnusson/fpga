-- Self-checking testbench for the decimal seven-segment display: reads the
-- multiplexed digits back and compares them with the expected text
-- (' ' = blank digit). Prints "TB PASSED" and stops.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_seg7 is
end entity tb_seg7;

architecture sim of tb_seg7 is
    signal clk   : std_logic := '0';
    signal value : std_logic_vector(15 downto 0) := (others => '0');
    signal pair  : std_logic := '0';
    signal seg   : std_logic_vector(6 downto 0);
    signal dp    : std_logic;
    signal an    : std_logic_vector(3 downto 0);
    signal done  : boolean := false;

    function glyph(s : std_logic_vector(6 downto 0)) return character is
    begin
        case s is
            when "1000000" => return '0';
            when "1111001" => return '1';
            when "0100100" => return '2';
            when "0110000" => return '3';
            when "0011001" => return '4';
            when "0010010" => return '5';
            when "0000010" => return '6';
            when "1111000" => return '7';
            when "0000000" => return '8';
            when "0010000" => return '9';
            when "1111111" => return ' ';
            when others    => return '?';
        end case;
    end function;
begin
    clk <= not clk after 5 ns when not done;

    dut : entity work.seg7
        generic map (REFRESH_BITS => 4)
        port map (clk => clk, value => value, pair => pair, dp => "0100", seg => seg, dp_o => dp, an => an);

    process
        variable n : natural := 0;

        procedure check(v : natural; p : std_logic; want : string(1 to 4)) is
            variable got : string(1 to 4) := "----";
        begin
            value <= std_logic_vector(to_unsigned(v, 16));
            pair  <= p;
            for i in 1 to 40 loop wait until rising_edge(clk); end loop;      -- two conversions
            for i in 1 to 16 loop                                             -- one full scan
                wait until rising_edge(clk);
                case an is
                    when "0111" => got(1) := glyph(seg);
                    when "1011" => got(2) := glyph(seg); assert dp = '0' report "decimal point 2 should be lit" severity failure;
                    when "1101" => got(3) := glyph(seg);
                    when "1110" => got(4) := glyph(seg);
                    when others => report "more than one digit selected" severity failure;
                end case;
                if an /= "1011" then
                    assert dp = '1' report "decimal point lit on the wrong digit" severity failure;
                end if;
            end loop;
            assert got = want
                report "value " & integer'image(v) & " pair " & std_logic'image(p) & ": shows """ & got & """, expected """ & want & """"
                severity failure;
            n := n + 1;
        end procedure;

        variable s : string(1 to 4);
        variable q : natural;
    begin
        check(0,     '0', "   0");
        check(7,     '0', "   7");
        check(10,    '0', "  10");
        check(99,    '0', "  99");
        check(100,   '0', " 100");
        check(1005,  '0', "1005");
        check(4096,  '0', "4096");
        check(9999,  '0', "9999");
        check(10000, '0', "9999");
        check(65535, '0', "9999");
        -- every value on a coarse grid
        for v in 0 to 9999 loop
            if v mod 37 = 0 then
                q := v;
                for i in 4 downto 1 loop
                    if q = 0 and i < 4 then s(i) := ' '; else s(i) := character'val(48 + q mod 10); end if;
                    q := q / 10;
                end loop;
                check(v, '0', s);
            end if;
        end loop;
        -- pairs: left byte, right byte
        check(16#0000#, '1', "0000");
        check(16#071F#, '1', "0731");
        check(16#1F00#, '1', "3100");
        check(16#6363#, '1', "9999");
        check(16#FF64#, '1', "9999");
        check(16#0A2A#, '1', "1042");
        report "TB PASSED: " & integer'image(n) & " values" severity note;
        done <= true;
        wait;
    end process;
end architecture sim;
