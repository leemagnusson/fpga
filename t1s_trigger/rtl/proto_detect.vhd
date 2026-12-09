-- Tells a 10BASE-T1S bus from a CAN bus by what the two tap receivers show,
-- and picks the receiver that carries the CAN signal.
--
--   rx_i  low: line negative (below about -0.1 V)
--   rxn_i low: line positive (above about +0.1 V)
--
-- 10BASE-T1S swings both ways and has an edge at least every 80 ns, so the
-- two receivers assert in turn and neither stays asserted for longer than
-- that. CAN only ever drives one way (dominant, about +2 V with CANH on A)
-- and rests at 0 V, so one receiver alone toggles, and every frame begins
-- with a dominant stretch of at least one nominal bit (1 us at 1 Mbit/s).
--
--   one receiver low for CAN_LOW clocks (500 ns)          -> CAN, on that receiver
--   T1S_RUN assertions in a row, each on the other
--   receiver and within T1S_GAP clocks of the last one    -> T1S
--
-- The mode is sticky: it changes only on evidence for the other protocol,
-- so an idle bus keeps the last answer. Power-up default is T1S. Swapping
-- CANH/CANL at the connector just moves the signal to the other receiver.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity proto_detect is
    generic (
        CAN_LOW : positive := 50;    -- clocks one receiver must stay low to call it CAN
        T1S_MAX : positive := 10;    -- a low this long cannot be T1S (its longest is 80 ns)
        T1S_GAP : positive := 12;    -- longest time between alternating assertions
        T1S_RUN : positive := 16     -- alternations in a row to call it T1S
    );
    port (
        clk      : in  std_logic;
        rx_i     : in  std_logic;
        rxn_i    : in  std_logic;
        mode_can : out std_logic := '0';   -- '0': 10BASE-T1S, '1': CAN
        can_rxd  : out std_logic := '1';   -- the CAN bus level, dominant = '0' (still asynchronous)
        can_pos  : out std_logic           -- '1': dominant is the line positive (seen on rxn)
    );
end entity proto_detect;

architecture rtl of proto_detect is
    signal a0, a1, a2 : std_logic := '1';   -- rx
    signal b0, b1, b2 : std_logic := '1';   -- rxn
    signal low_a, low_b : unsigned(6 downto 0) := (others => '0');
    signal gap     : unsigned(4 downto 0) := (others => '1');   -- clocks since the last assertion
    signal last_b  : std_logic := '0';      -- '1': the last assertion was rxn
    signal seen    : std_logic := '0';      -- last_b is meaningful
    signal score   : unsigned(4 downto 0) := (others => '0');
    signal is_can  : std_logic := '0';
    signal sel_a   : std_logic := '0';      -- '1': CAN is on rx, '0': on rxn
begin
    mode_can <= is_can;
    can_rxd  <= rx_i when sel_a = '1' else rxn_i;
    can_pos  <= not sel_a;

    process (clk)
        variable fall_a, fall_b : std_logic;
    begin
        if rising_edge(clk) then
            a0 <= rx_i;  a1 <= a0; a2 <= a1;
            b0 <= rxn_i; b1 <= b0; b2 <= b1;
            fall_a := a2 and not a1;
            fall_b := b2 and not b1;

            if a1 = '1' then low_a <= (others => '0'); elsif low_a /= CAN_LOW then low_a <= low_a + 1; end if;
            if b1 = '1' then low_b <= (others => '0'); elsif low_b /= CAN_LOW then low_b <= low_b + 1; end if;

            if gap /= 31 then gap <= gap + 1; end if;

            -- T1S evidence: the receivers take turns, quickly
            if fall_a = '1' or fall_b = '1' then
                gap    <= (others => '0');
                seen   <= '1';
                last_b <= fall_b;
                if seen = '1' and last_b /= fall_b and gap < T1S_GAP then
                    if score = T1S_RUN - 1 then
                        is_can <= '0';
                    else
                        score <= score + 1;
                    end if;
                else
                    score <= (others => '0');
                end if;
            end if;
            if low_a = T1S_MAX - 1 or low_b = T1S_MAX - 1 then
                score <= (others => '0');
            end if;

            -- CAN evidence: one receiver held low
            if low_a = CAN_LOW - 1 then
                is_can <= '1';
                sel_a  <= '1';
                score  <= (others => '0');
            elsif low_b = CAN_LOW - 1 then
                is_can <= '1';
                sel_a  <= '0';
                score  <= (others => '0');
            end if;
        end if;
    end process;
end architecture rtl;
