-- How long the short pulses on a CAN bus are, as the tap receiver shows them:
-- two histograms, one of recessive pulses and one of dominant pulses, in 4 ns
-- steps up to 64 ns, plus one count for 64 to 127 ns. Longer pulses are not
-- counted, so at 8 Mbit/s (125 ns bits) what is left is
--
--   recessive: the lone recessive bits of the data phase. The tap receiver
--              sees the bus let go late, by L, so such a bit is 125 - L long.
--              This is the bit the decoder (canfd_rx) finds hardest, and the
--              histogram says how much of it there is.
--   dominant:  nothing on a clean bus (a dominant bit is 125 + L). Counts
--              here are glitches: ringing, or noise at the receiver.
--
-- Input: eight 1 ns samples per clock of each receiver (oversample_in). The
-- one that carries the CAN signal is low while the bus is dominant.
--
-- The counts stop at their largest value (4095). "snap" toggling hands them
-- over into "hist" and starts them again; hist then holds still, so the
-- other clock domain can read it a few clocks later.
--
--   hist(12 * (17 * p + b) + 11 downto 12 * (17 * p + b))
--       p = 0 recessive, 1 dominant;  b = 0..15: 4b to 4b + 3 ns,  b = 16: 64 to 127 ns
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity can_meter is
    port (
        clk     : in  std_logic;                        -- 125 MHz, the samplers' clock
        s_rx    : in  std_logic_vector(7 downto 0);     -- receiver U1, (0) earliest
        s_rxn   : in  std_logic_vector(7 downto 0);     -- receiver U2
        -- from the 100 MHz domain
        can_pos : in  std_logic;                        -- '1': the CAN signal is on U2 (changes rarely)
        snap    : in  std_logic;                        -- toggles: hand the counts over, start again
        hist    : out std_logic_vector(2 * 17 * 12 - 1 downto 0) := (others => '0')
    );
end entity can_meter;

architecture rtl of can_meter is
    constant NB : natural := 17;
    type t_cnt is array (0 to 2 * NB - 1) of unsigned(11 downto 0);
    signal cnt : t_cnt := (others => (others => '0'));

    signal pos_s, snap_s : std_logic_vector(2 downto 0) := (others => '0');
    signal s     : std_logic_vector(7 downto 0) := (others => '1');
    signal lvl   : std_logic := '1';                    -- the last sample of the word before
    signal run   : unsigned(7 downto 0) := (others => '1');   -- how long the level has lasted, ns (stops at 255)

    -- stage 1 to stage 2: the pulse that ended at the first edge of the word, and shorter ones inside it
    signal e_hit : std_logic := '0';
    signal e_pol : std_logic := '0';                    -- '0': it was a recessive pulse
    signal e_run : unsigned(7 downto 0) := (others => '0');
    signal e_add : unsigned(3 downto 0) := (others => '0');
    signal in_lo, in_hi : std_logic_vector(1 downto 0) := "00";   -- inside the word: under 4 ns, 4 to 7 ns; per polarity
begin
    process (clk)
        variable v_lvl   : std_logic;
        variable v_len   : unsigned(3 downto 0);
        variable v_first : boolean;
        variable p       : natural range 0 to 1;
        variable len     : unsigned(8 downto 0);
        variable bin     : natural range 0 to NB;       -- NB: not counted
        variable n       : unsigned(1 downto 0);
        variable sum     : unsigned(12 downto 0);
    begin
        if rising_edge(clk) then
            pos_s  <= pos_s(1 downto 0) & can_pos;
            snap_s <= snap_s(1 downto 0) & snap;
            if pos_s(2) = '1' then s <= s_rxn; else s <= s_rx; end if;

            -- ---- stage 1: the pulses that end in this word ---------------------------
            e_hit <= '0';
            in_lo <= "00"; in_hi <= "00";
            v_lvl := lvl; v_len := (others => '0'); v_first := true;
            for i in 0 to 7 loop
                if s(i) = v_lvl then
                    v_len := v_len + 1;
                else
                    if v_lvl = '1' then p := 0; else p := 1; end if;
                    if v_first then
                        e_hit <= '1';
                        e_pol <= not v_lvl;
                        e_run <= run;
                        e_add <= v_len;
                        v_first := false;
                    elsif v_len < 4 then
                        in_lo(p) <= '1';
                    else
                        in_hi(p) <= '1';
                    end if;
                    v_lvl := s(i);
                    v_len := to_unsigned(1, 4);
                end if;
            end loop;
            lvl <= s(7);
            if not v_first then
                run <= resize(v_len, 8);
            elsif run < 240 then
                run <= run + 8;
            else
                run <= (others => '1');
            end if;

            -- ---- stage 2: count them ---------------------------------------------------
            len := resize(e_run, 9) + e_add;
            if e_hit = '0' or len >= 128 then
                bin := NB;
            elsif len >= 64 then
                bin := 16;
            else
                bin := to_integer(len(5 downto 2));
            end if;
            for q in 0 to 1 loop
                for b in 0 to NB - 1 loop
                    n := "00";
                    if bin = b and ((e_pol = '0') = (q = 0)) then n := n + 1; end if;
                    if b = 0 and in_lo(q) = '1' then n := n + 1; end if;
                    if b = 1 and in_hi(q) = '1' then n := n + 1; end if;
                    sum := resize(cnt(NB * q + b), 13) + n;
                    if sum(12) = '1' then
                        cnt(NB * q + b) <= (others => '1');
                    else
                        cnt(NB * q + b) <= sum(11 downto 0);
                    end if;
                end loop;
            end loop;

            if snap_s(2) /= snap_s(1) then
                for i in 0 to 2 * NB - 1 loop
                    hist(12 * i + 11 downto 12 * i) <= std_logic_vector(cnt(i));
                    cnt(i) <= (others => '0');
                end loop;
            end if;
        end if;
    end process;
end architecture rtl;
