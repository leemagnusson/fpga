-- Cursor keys from a serial terminal: the escape sequences ESC [ A and so on
-- become the terminal's key codes (80 Up, 81 Down, 82 Left, 83 Right, 84 Home,
-- 85 End, 86 Delete). An ESC with nothing behind it for GAP clocks is the
-- Esc key; everything else passes through.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ansi_keys is
    generic (GAP : positive := 2_000_000);        -- 20 ms at 100 MHz
    port (
        clk     : in  std_logic;
        rx      : in  std_logic_vector(7 downto 0);
        rx_stb  : in  std_logic;
        key     : out std_logic_vector(7 downto 0) := (others => '0');
        key_stb : out std_logic := '0'
    );
end entity ansi_keys;

architecture rtl of ansi_keys is
    type t_st is (S_PLAIN, S_ESC, S_CSI, S_TILDE);
    signal st    : t_st := S_PLAIN;
    signal t     : natural range 0 to GAP := 0;
    signal tkey : std_logic_vector(7 downto 0) := (others => '0');   -- the key ESC [ n ~ stands for
begin
    process (clk)
    begin
        if rising_edge(clk) then
            key_stb <= '0';
            case st is
                when S_PLAIN =>
                    if rx_stb = '1' then
                        if rx = x"1B" then
                            st <= S_ESC; t <= GAP;
                        else
                            key <= rx; key_stb <= '1';
                        end if;
                    end if;
                when S_ESC =>
                    if rx_stb = '1' then
                        if rx = x"5B" or rx = x"4F" then        -- [ or O
                            st <= S_CSI; t <= GAP;
                        else
                            key <= x"1B"; key_stb <= '1';       -- Esc, and the character behind it is dropped
                            st <= S_PLAIN;
                        end if;
                    elsif t = 0 then
                        key <= x"1B"; key_stb <= '1';
                        st <= S_PLAIN;
                    else
                        t <= t - 1;
                    end if;
                when S_CSI =>
                    if rx_stb = '1' then
                        st <= S_PLAIN;
                        case rx is
                            when x"41" => key <= x"80"; key_stb <= '1';     -- A up
                            when x"42" => key <= x"81"; key_stb <= '1';     -- B down
                            when x"44" => key <= x"82"; key_stb <= '1';     -- D left
                            when x"43" => key <= x"83"; key_stb <= '1';     -- C right
                            when x"48" => key <= x"84"; key_stb <= '1';     -- H home
                            when x"46" => key <= x"85"; key_stb <= '1';     -- F end
                            when x"31" | x"37" => tkey <= x"84"; st <= S_TILDE; t <= GAP;
                            when x"34" | x"38" => tkey <= x"85"; st <= S_TILDE; t <= GAP;
                            when x"33" => tkey <= x"86"; st <= S_TILDE; t <= GAP;
                            when others => null;
                        end case;
                    elsif t = 0 then
                        st <= S_PLAIN;
                    else
                        t <= t - 1;
                    end if;
                when S_TILDE =>
                    if rx_stb = '1' then
                        st <= S_PLAIN;
                        if rx = x"7E" then key <= tkey; key_stb <= '1'; end if;
                    elsif t = 0 then
                        st <= S_PLAIN;
                    else
                        t <= t - 1;
                    end if;
            end case;
        end if;
    end process;
end architecture rtl;
