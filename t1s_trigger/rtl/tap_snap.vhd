-- A look at the tap at 1 ns: 2048 ns of both receivers' samples, taken when a
-- trigger comes, for the terminal's /x to print.
--
-- "arm" toggling makes it wait; the next toggle of "trig" starts the
-- recording, which runs for 256 clocks of eight 1 ns samples each and then
-- raises "done". Both come from the 100 MHz domain, so the first sample is
-- about 30 ns after the event that made the trigger.
--
-- A word is the U2 samples (rxn) in the high byte and the U1 samples (rx) in
-- the low byte, the earliest sample in the top bit of each, so that hex
-- digits read left to right in time, 4 ns a digit. Reading (rclk) is only
-- meaningful while done is high.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tap_snap is
    port (
        clk    : in  std_logic;                        -- 125 MHz, the samplers' clock
        s_rx   : in  std_logic_vector(7 downto 0);     -- receiver U1, (0) earliest
        s_rxn  : in  std_logic_vector(7 downto 0);     -- receiver U2
        arm    : in  std_logic;                        -- toggles (100 MHz domain)
        trig   : in  std_logic;                        -- toggles (100 MHz domain)
        done   : out std_logic := '0';
        rclk   : in  std_logic;
        raddr  : in  std_logic_vector(7 downto 0);
        rdata  : out std_logic_vector(15 downto 0) := (others => '0')
    );
end entity tap_snap;

architecture rtl of tap_snap is
    type t_mem is array (0 to 255) of std_logic_vector(15 downto 0);
    signal mem : t_mem := (others => (others => '0'));
    signal arm_s, trig_s : std_logic_vector(2 downto 0) := (others => '0');
    signal armed, run : std_logic := '0';
    signal wa : unsigned(7 downto 0) := (others => '0');
    signal w  : std_logic_vector(15 downto 0) := (others => '1');
begin
    process (clk)
    begin
        if rising_edge(clk) then
            arm_s  <= arm_s(1 downto 0) & arm;
            trig_s <= trig_s(1 downto 0) & trig;
            for i in 0 to 7 loop
                w(15 - i) <= s_rxn(i);
                w(7 - i)  <= s_rx(i);
            end loop;
            if run = '1' then
                mem(to_integer(wa)) <= w;
                wa <= wa + 1;
                if wa = 255 then
                    run  <= '0';
                    done <= '1';
                end if;
            elsif armed = '1' and trig_s(2) /= trig_s(1) then
                run   <= '1';
                armed <= '0';
                wa    <= (others => '0');
            end if;
            if arm_s(2) /= arm_s(1) then
                armed <= '1';
                run   <= '0';
                done  <= '0';
            end if;
        end if;
    end process;

    process (rclk)
    begin
        if rising_edge(rclk) then
            rdata <= mem(to_integer(unsigned(raddr)));
        end if;
    end process;
end architecture rtl;
