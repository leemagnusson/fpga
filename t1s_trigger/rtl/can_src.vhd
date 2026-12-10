-- Which interface is the bus on: the tap (Pmod JA) or the CAN Pmod (JC)?
--
-- The board looks at one bus at a time. The CAN Pmod has a real CAN
-- transceiver, so when it is running it is the bus in use, whatever the tap
-- shows. "Running" means frames with a good CRC arrive on it: a pin with
-- nothing plugged in, or a bus at another bit rate, never selects it.
--
-- Two decoders make this possible (see top.vhd): the one everything else
-- reads, on the interface in use, and a second one that only watches the
-- other interface for good frames.
--
--   tap in use,  good frame on the CAN Pmod           -> CAN Pmod, at once
--   CAN Pmod in use, no good frame on it for
--   HOLD_CLKS, then a good frame on the tap (CAN or
--   10BASE-T1S)                                       -> tap
--
-- So the choice is sticky: a CAN Pmod bus that goes quiet stays in use (the
-- terminal can still send on it) until the tap shows a live bus. Power-up
-- default is the tap.
library ieee;
use ieee.std_logic_1164.all;

entity can_src is
    generic (
        HOLD_CLKS : positive := 300_000_000    -- the CAN Pmod counts as running this long after its last good frame: 3 s
    );
    port (
        clk        : in  std_logic;
        main_good  : in  std_logic;            -- pulse: the decoder in use read a frame with a good CRC
        watch_good : in  std_logic;            -- pulse: so did the second decoder, on the interface not in use
        t1s_good   : in  std_logic;            -- pulse: a beacon or a good frame from the T1S decoder (always on the tap)
        use_pmod   : out std_logic := '0';     -- level: the CAN Pmod is the bus in use
        restart    : out std_logic := '0'      -- one clock when that changes: both decoders start over on their new inputs
    );
end entity can_src;

architecture rtl of can_src is
    signal sel   : std_logic := '0';
    signal quiet : natural range 0 to HOLD_CLKS := 0;   -- clocks since the CAN Pmod's last good frame
begin
    use_pmod <= sel;

    process (clk)
    begin
        if rising_edge(clk) then
            restart <= '0';
            if sel = '0' then
                quiet <= 0;
                if watch_good = '1' then
                    sel     <= '1';
                    restart <= '1';
                end if;
            elsif main_good = '1' then
                quiet <= 0;
            elsif quiet /= HOLD_CLKS then
                quiet <= quiet + 1;
            elsif watch_good = '1' or t1s_good = '1' then
                sel     <= '0';
                restart <= '1';
            end if;
        end if;
    end process;
end architecture rtl;
