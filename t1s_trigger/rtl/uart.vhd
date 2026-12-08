-- Plain 8N1 serial port for the terminal: a receiver, and a transmitter
-- behind a FIFO (characters that do not fit are dropped). The terminal can
-- print a 4000-character answer in a few milliseconds; the port needs a third
-- of a second for that, so the FIFO is made to hold it.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity uart is
    generic (
        CLK_HZ : positive := 100_000_000;
        BAUD   : positive := 115_200;
        FIFO_AW : positive := 10
    );
    port (
        clk    : in  std_logic;
        rxd    : in  std_logic;
        txd    : out std_logic := '1';
        rx     : out std_logic_vector(7 downto 0) := (others => '0');
        rx_stb : out std_logic := '0';
        tx     : in  std_logic_vector(7 downto 0);
        tx_stb : in  std_logic
    );
end entity uart;

architecture rtl of uart is
    constant DIV : positive := CLK_HZ / BAUD;
    signal r0, r1 : std_logic := '1';
    signal rcnt   : natural range 0 to DIV - 1 := 0;
    signal rbit   : natural range 0 to 9 := 0;
    signal ron    : std_logic := '0';
    signal rsh    : std_logic_vector(7 downto 0) := (others => '0');

    type t_ram is array (0 to 2**FIFO_AW - 1) of std_logic_vector(7 downto 0);
    signal ram    : t_ram := (others => (others => '0'));
    signal wp, rp : unsigned(FIFO_AW - 1 downto 0) := (others => '0');
    signal q      : std_logic_vector(7 downto 0) := (others => '0');
    signal tcnt   : natural range 0 to DIV - 1 := 0;
    signal tbit   : natural range 0 to 10 := 0;
    signal tsh    : std_logic_vector(9 downto 0) := (others => '1');
    type t_ts is (T_IDLE, T_READ, T_LOAD, T_SEND);
    signal ts     : t_ts := T_IDLE;
begin
    process (clk)
    begin
        if rising_edge(clk) then
            -- ---- receive: sample each bit in its middle --------------------------------
            r0 <= rxd; r1 <= r0;
            rx_stb <= '0';
            if ron = '0' then
                if r1 = '0' then
                    ron <= '1'; rcnt <= DIV / 2; rbit <= 0;
                end if;
            elsif rcnt = 0 then
                rcnt <= DIV - 1;
                if rbit = 0 then
                    if r1 = '1' then ron <= '0'; end if;       -- not a start bit after all
                    rbit <= 1;
                elsif rbit = 9 then
                    ron <= '0';
                    if r1 = '1' then
                        rx <= rsh; rx_stb <= '1';
                    end if;
                else
                    rsh  <= r1 & rsh(7 downto 1);
                    rbit <= rbit + 1;
                end if;
            else
                rcnt <= rcnt - 1;
            end if;

            -- ---- transmit ------------------------------------------------------------------
            if tx_stb = '1' and wp + 1 /= rp then
                ram(to_integer(wp)) <= tx;
                wp <= wp + 1;
            end if;
            q <= ram(to_integer(rp));
            case ts is
                when T_IDLE =>
                    txd <= '1';
                    if rp /= wp then ts <= T_READ; end if;
                when T_READ =>
                    ts <= T_LOAD;
                when T_LOAD =>
                    tsh  <= '1' & q & '0';
                    rp   <= rp + 1;
                    tbit <= 0; tcnt <= DIV - 1;
                    ts   <= T_SEND;
                when T_SEND =>
                    txd <= tsh(0);
                    if tcnt = 0 then
                        tcnt <= DIV - 1;
                        tsh  <= '1' & tsh(9 downto 1);
                        if tbit = 9 then ts <= T_IDLE; else tbit <= tbit + 1; end if;
                    else
                        tcnt <= tcnt - 1;
                    end if;
            end case;
        end if;
    end process;
end architecture rtl;
