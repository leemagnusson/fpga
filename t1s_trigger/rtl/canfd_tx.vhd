-- CAN FD transmitter for the terminal: sends one frame at a time through the
-- tap's driver.
--
-- What it sends: an ISO CAN FD frame with an 11-bit identifier and no
-- bit-rate switch, so the whole frame runs at the nominal rate (1 Mbit/s
-- with the defaults). CAN FD nodes take such frames whatever their data
-- rate is, and it keeps the tap's slow view of the bus out of the picture.
--
--   SOF ID11 RRS IDE FDF res BRS ESI DLC4 data stuff-count4 CRC17/21 del ACK del EOF7
--        (RRS, IDE, res, BRS, ESI dominant; FDF recessive)
--
-- Stuffing and CRC are those of canfd_rx, the other way round: a stuff bit
-- after five equal bits from SOF to the end of the data, fixed stuff bits in
-- the CRC field, the CRC over everything including the stuff bits and the
-- stuff count.
--
-- How it behaves on the bus:
--   * it starts when the decoder (canfd_rx) calls the bus idle
--   * every bit is read back at the sample point. Recessive sent and dominant
--     seen in the identifier: another node won the arbitration, try again
--     when the bus is idle. Any other difference, or no acknowledge: give
--     up on this attempt and try again, TRIES times in all
--   * it never sends an error flag; a frame it gives up on just stops
--
-- dom = '1' while a dominant bit is to be driven. The data bytes are read
-- from the caller's buffer through d_addr / d_in (d_in valid one clock
-- after d_addr, or combinational).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity canfd_tx is
    generic (
        BIT_CLKS : positive := 100;    -- clocks per bit: 1 Mbit/s
        SP_CLKS  : positive := 70;     -- where a bit is read back
        TRIES    : positive := 4
    );
    port (
        clk      : in  std_logic;
        en       : in  std_logic;                       -- '0': refuse to send
        rxd      : in  std_logic;                       -- bus level, dominant = '0' (asynchronous)
        bus_idle : in  std_logic;                       -- the decoder is waiting for a start of frame
        -- the frame
        go       : in  std_logic;                       -- pulse: send it
        id       : in  std_logic_vector(10 downto 0);
        dlc      : in  std_logic_vector(3 downto 0);
        d_addr   : out std_logic_vector(5 downto 0);
        d_in     : in  std_logic_vector(7 downto 0);
        -- result
        busy     : out std_logic := '0';                -- from go to done
        active   : out std_logic := '0';                -- level: a frame of ours is on the bus
        done     : out std_logic := '0';                -- pulse
        ok       : out std_logic := '0';                -- with done: it was acknowledged
        dom      : out std_logic := '0';
        -- why the last attempt that failed did: [15:12] 1 lost arbitration, 2 sent dominant and read
        -- recessive, 3 sent recessive and read dominant, 4 no acknowledge; [11:9] field, [8:0] bits left in it
        why      : out std_logic_vector(15 downto 0) := (others => '0')
    );
end entity canfd_tx;

architecture rtl of canfd_tx is
    constant POLY17 : std_logic_vector(16 downto 0) := '1' & x"685B";
    constant POLY21 : std_logic_vector(20 downto 0) := '1' & x"02899";
    constant INIT17 : std_logic_vector(16 downto 0) := (16 => '1', others => '0');
    constant INIT21 : std_logic_vector(20 downto 0) := (20 => '1', others => '0');

    function crc_step(c : std_logic_vector; b : std_logic; poly : std_logic_vector) return std_logic_vector is
        variable r : std_logic_vector(c'length - 1 downto 0);
    begin
        r := c(c'high - 1 downto c'low) & '0';
        if (c(c'high) xor b) = '1' then
            r := r xor poly;
        end if;
        return r;
    end function;

    function fd_len(d : std_logic_vector(3 downto 0)) return natural is
    begin
        case d is
            when x"9" => return 12;
            when x"A" => return 16;
            when x"B" => return 20;
            when x"C" => return 24;
            when x"D" => return 32;
            when x"E" => return 48;
            when x"F" => return 64;
            when others => return to_integer(unsigned(d));
        end case;
    end function;

    type t_ph is (P_OFF, P_WAIT, P_HDR, P_DATA, P_SCNT, P_CRC, P_TAIL);
    signal ph       : t_ph := P_OFF;
    signal tq       : natural range 0 to BIT_CLKS - 1 := 0;
    signal s0, s1   : std_logic := '1';
    signal cur      : std_logic := '1';                 -- the bit on the bus now
    signal arb      : std_logic := '0';                 -- it is in the arbitration field
    signal ackslot  : std_logic := '0';
    signal nochk    : std_logic := '0';                 -- ACK delimiter: receivers may still be acknowledging
    signal acked    : std_logic := '0';
    signal hdr      : std_logic_vector(21 downto 0) := (others => '0');
    signal cnt      : natural range 0 to 511 := 0;      -- bits left in the field
    signal nbytes   : natural range 0 to 64 := 0;
    signal bytei    : unsigned(5 downto 0) := (others => '0');
    signal run      : natural range 0 to 5 := 0;
    signal last     : std_logic := '1';
    signal stuffs   : unsigned(2 downto 0) := (others => '0');
    signal fsb      : std_logic := '0';                 -- a fixed stuff bit comes next
    signal grp      : natural range 0 to 3 := 0;
    signal c17      : std_logic_vector(16 downto 0) := (others => '0');
    signal c21      : std_logic_vector(20 downto 0) := (others => '0');
    signal sc       : std_logic_vector(3 downto 0) := (others => '0');
    signal tries_left : natural range 0 to TRIES := 0;
    signal pend     : std_logic := '0';
    signal bad      : std_logic := '0';                 -- this attempt failed, stop at the end of the bit
    signal lost     : std_logic := '0';                 -- ... to arbitration, which does not count
begin
    d_addr <= std_logic_vector(bytei);
    dom    <= not cur;

    process (clk)
        variable b      : std_logic;
        variable crc_in : boolean;
        variable g      : unsigned(2 downto 0);
        variable nph    : t_ph;
        variable is_stuff : boolean;
    begin
        if rising_edge(clk) then
            s0 <= rxd; s1 <= s0;
            done <= '0';

            if go = '1' and pend = '0' then
                pend       <= '1';
                busy       <= '1';
                tries_left <= TRIES;
            end if;

            case ph is
                when P_OFF =>
                    cur <= '1'; active <= '0';
                    if pend = '1' then
                        if en = '0' or tries_left = 0 then
                            pend <= '0'; busy <= '0'; done <= '1'; ok <= '0';
                        else
                            ph <= P_WAIT;
                        end if;
                    end if;

                when P_WAIT =>
                    if en = '0' then
                        ph <= P_OFF;
                    elsif bus_idle = '1' and s1 = '1' then
                        -- start of frame
                        cur    <= '0';
                        active <= '1';
                        arb    <= '1';
                        tq     <= 0;
                        hdr    <= id & "001000" & dlc & '0';     -- RRS IDE FDF res BRS ESI, DLC (and a spare)
                        cnt    <= 21;
                        nbytes <= fd_len(dlc);
                        bytei  <= (others => '0');
                        run    <= 1;
                        last   <= '0';
                        stuffs <= (others => '0');
                        fsb    <= '0';
                        c17    <= crc_step(INIT17, '0', POLY17);
                        c21    <= crc_step(INIT21, '0', POLY21);
                        ackslot <= '0'; nochk <= '0'; acked <= '0'; bad <= '0'; lost <= '0';
                        ph     <= P_HDR;
                    end if;

                when others =>
                    -- ---- read the bit back -------------------------------------------------
                    if tq = SP_CLKS then
                        if ackslot = '1' then
                            acked <= not s1;
                        elsif nochk = '1' then
                            null;
                        elsif cur = '1' and s1 = '0' then
                            bad <= '1'; lost <= arb;
                            if arb = '1' then why(15 downto 12) <= x"1"; else why(15 downto 12) <= x"3"; end if;
                            why(11 downto 0) <= std_logic_vector(to_unsigned(t_ph'pos(ph), 3)) & std_logic_vector(to_unsigned(cnt, 9));
                        elsif cur = '0' and s1 = '1' then
                            bad <= '1'; lost <= '0';
                            why <= x"2" & std_logic_vector(to_unsigned(t_ph'pos(ph), 3)) & std_logic_vector(to_unsigned(cnt, 9));
                        end if;
                    end if;

                    -- ---- the next bit -------------------------------------------------------
                    if tq = BIT_CLKS - 1 then
                        tq <= 0;
                        b        := '1';
                        crc_in   := false;
                        is_stuff := false;
                        nph      := ph;
                        ackslot  <= '0';
                        nochk    <= '0';
                        case ph is
                            when P_HDR | P_DATA =>
                                if run = 5 then
                                    b := not last; is_stuff := true; crc_in := true;
                                    stuffs <= stuffs + 1;
                                elsif ph = P_HDR then
                                    b := hdr(21);
                                    hdr <= hdr(20 downto 0) & '0';
                                    crc_in := true;
                                    if cnt = 10 then arb <= '0'; end if;        -- the identifier and RRS are out
                                    if cnt = 1 then
                                        if nbytes = 0 then nph := P_SCNT; else nph := P_DATA; cnt <= nbytes * 8; end if;
                                    else
                                        cnt <= cnt - 1;
                                    end if;
                                else
                                    b := d_in(7 - ((nbytes * 8 - cnt) mod 8));
                                    crc_in := true;
                                    if cnt mod 8 = 1 then bytei <= bytei + 1; end if;
                                    if cnt = 1 then nph := P_SCNT; else cnt <= cnt - 1; end if;
                                end if;
                            when P_SCNT =>
                                if fsb = '1' then
                                    b := not last; fsb <= '0'; grp <= 0;
                                else
                                    b := sc(3); sc <= sc(2 downto 0) & '0'; crc_in := true;
                                    if grp = 3 then fsb <= '1'; else grp <= grp + 1; end if;
                                    if cnt = 1 then
                                        nph := P_CRC;
                                        if nbytes > 16 then cnt <= 21; else cnt <= 17; end if;
                                    else
                                        cnt <= cnt - 1;
                                    end if;
                                end if;
                            when P_CRC =>
                                if fsb = '1' then
                                    b := not last; fsb <= '0'; grp <= 0;
                                else
                                    if nbytes > 16 then b := c21(cnt - 1); else b := c17(cnt - 1); end if;
                                    if grp = 3 then fsb <= '1'; else grp <= grp + 1; end if;
                                    if cnt = 1 then nph := P_TAIL; cnt <= 10; else cnt <= cnt - 1; end if;
                                end if;
                            when others =>              -- P_TAIL: CRC delimiter, ACK, ACK delimiter, EOF
                                b := '1';
                                if cnt = 9 then ackslot <= '1'; end if;
                                if cnt = 8 then nochk <= '1'; end if;
                                if cnt = 8 and acked = '0' then bad <= '1'; lost <= '0'; why <= x"4000"; end if;
                                if cnt = 0 then
                                    nph := P_OFF;
                                    pend <= '0'; busy <= '0'; done <= '1'; ok <= '1'; active <= '0';
                                else
                                    cnt <= cnt - 1;
                                end if;
                        end case;

                        -- the data field is over: the stuff count, behind a fixed stuff bit that also
                        -- stands in for a stuff bit still owed
                        if nph = P_SCNT and ph /= P_SCNT then
                            fsb <= '1';
                            cnt <= 4;
                        end if;
                        if (ph = P_HDR or ph = P_DATA) then
                            if is_stuff then
                                run <= 1;
                            elsif b = last then
                                run <= run + 1;
                            else
                                run <= 1;
                            end if;
                        end if;
                        last <= b;
                        if crc_in then
                            c17 <= crc_step(c17, b, POLY17);
                            c21 <= crc_step(c21, b, POLY21);
                        end if;
                        cur <= b;
                        ph  <= nph;
                        if bad = '1' then
                            cur <= '1'; active <= '0';
                            if lost = '0' then tries_left <= tries_left - 1; end if;
                            ph <= P_OFF;
                            done <= '0'; pend <= '1'; busy <= '1';
                        end if;
                    else
                        tq <= tq + 1;
                    end if;

                    -- the stuff count goes out right after the last data bit: have it ready
                    if ph = P_DATA or ph = P_HDR then
                        g  := stuffs xor ('0' & stuffs(2 downto 1));
                        sc <= std_logic_vector(g) & (g(2) xor g(1) xor g(0));
                    end if;

                    if en = '0' then
                        cur <= '1'; active <= '0'; ph <= P_OFF;
                    end if;
            end case;
        end if;
    end process;
end architecture rtl;
