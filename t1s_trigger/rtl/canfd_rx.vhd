-- Passive CAN / CAN FD frame decoder for the trigger monitor.
--
-- Listens to a receive-only bus signal (rxd, dominant = '0') and reports
-- what it sees as one-clock event pulses. It never drives the bus and never
-- acknowledges. Handles classic CAN and ISO CAN FD (ISO 11898-1:2015), base
-- and extended identifiers, with and without bit-rate switching.
--
-- Bit timing. Time is counted in half clocks (5 ns at 100 MHz) so that a
-- 125 ns data-phase bit (8 Mbit/s) is a whole number, 25. The counter "ph"
-- is the position inside the current bit; it advances 2 per clock.
--
--   * the first recessive-to-dominant edge on an idle bus is the start of
--     frame and restarts the bit (hard synchronisation)
--   * inside a frame every recessive-to-dominant edge restarts the bit too,
--     provided the last sampled bit was recessive (the rule a CAN controller
--     uses to pick its synchronisation edges). A real controller limits the
--     correction to its jump width; a monitor has no reason to
--   * nominal rate: the bit is sampled when ph reaches the sample point. It
--     is the monitor's own and need not match the bus configuration. It is
--     early (65 %): the BRS bit is cut short at the transmitter's sample
--     point, so it has to be read before that
--   * data phase: no sample point. The tap receivers switch near 0.1 V, far
--     below a CAN transceiver's 0.7 V, so they see the bus let go of a
--     dominant bit late: 65 ns with one node, 100 ns with another (measured),
--     which leaves 20 to 30 ns of a lone 125 ns recessive bit. Dominant edges
--     are driven and on time. So the bit is recessive if the bus was seen
--     recessive at any time in it, and dominant otherwise (where "in it" ends
--     is a setting, cfg_win below)
--   * a recessive BRS bit is shorter than a nominal bit: the transmitter
--     switches rate at its own sample point. Its length is not known up
--     front, so it is measured: the ESI bit after it is normally dominant and
--     its edge both ends the BRS bit and is timed (brs_len). The last
--     measurement covers the rare frame with a recessive ESI
--   * the CRC delimiter switches back; its length follows from the same
--     measurement (data bit + nominal bit - BRS bit)
--
-- Frame layout (bits as sent, before stuffing):
--
--   classic   SOF ID11 RTR IDE [ID18 RTR r1] r0   DLC4 data CRC15 del ACK del EOF7
--   CAN FD    SOF ID11 RRS IDE [ID18 RRS]   FDF res BRS ESI DLC4 data
--             stuff-count4 CRC17/21 del ACK del EOF7
--
-- Stuffing: after five equal bits the transmitter inserts one opposite bit,
-- from SOF to the end of the CRC (classic) or of the data field (FD). In an
-- FD frame the CRC field has fixed stuff bits instead: one before the stuff
-- count and one after every four bits from there, each the inverse of the bit
-- before it. Six equal bits in the stuffed part are a stuff error, which is
-- also what an error flag looks like.
--
-- CRC: CRC15 over the destuffed bits (classic); CRC17 (up to 16 data octets)
-- or CRC21 over the bits including dynamic stuff bits, the stuff count and its
-- parity, but not the fixed stuff bits, starting from 1000..0 (FD). All three
-- run from SOF because the frame type is not known until later. The received
-- CRC is shifted in as well, so a good frame leaves the register at zero.
--
-- After any error, an overload flag, or reset, the decoder waits for 11
-- recessive bit times (error delimiter + intermission) before it accepts a
-- start of frame.
--
-- Five things can be changed while it runs (the terminal's /r):
--
--   cfg_nsp    the nominal sample point, in half clocks. Later is safer
--              against slow edges, but it must stay ahead of the point where
--              the sender of a frame switches rate (its own sample point)
--   cfg_filt   how many samples in a row must agree before the level counts
--              as changed, for finding edges: 1 (none), 2 or 3
--   cfg_catch  data phase: a recessive pulse too short for the clock to
--              sample (under 10 ns) counts as "seen recessive" too, and its
--              end as an edge to synchronise on. An asynchronously set
--              flip-flop holds it until the next clock.
--              For a bus that lets go more than about 105 ns late, where
--              less than 20 ns of a lone recessive bit are left; use it with
--              cfg_win 2 (simulated up to 122 ns). Off to begin with: on a
--              bus that rings it takes the ringing for bits
--   cfg_hold   data phase: for this many clocks after a falling edge the bus
--              cannot look recessive. A fast transmitter's edge reflects, and
--              on one bus the line dipped back under the tap's 0.1 V for a
--              few ns, 15 to 30 ns after every falling edge (measured,
--              can_meter). "Recessive at any time in the bit" then turns the
--              dominant bit into a recessive one. A real recessive level
--              cannot come that soon: the dominant bit lasts 125 ns
--   cfg_win    data phase: for how many clocks after the end of a bit a
--              recessive level still counts for that bit, 0 to 2. The clock
--              in which the bit time runs out shows the bus up to 5 ns after
--              the bit, and the next one up to 15 ns after it. With 2 both
--              count, which catches the last few ns of a lone recessive bit
--              on a bus that lets go very late. But a fast transmitter lets
--              go at once: one was measured (tap_snap) with 6 ns of recessive
--              4 ns after the end of every dominant bit, then 17 ns of
--              dominant again (ringing) before the bus stayed recessive. With
--              1 or 2 those 6 ns turn the dominant bit into a recessive one.
--              0 counts neither clock, and is what the settings start with:
--              it reads that bus and still one that lets go 105 ns late
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity canfd_rx is
    generic (
        NBT : positive := 200;   -- nominal bit time in half clocks: 1 Mbit/s
        NSP : positive := 130;   -- nominal sample point: 65 % (see above)
        DBT : positive := 25;    -- data-phase bit time: 8 Mbit/s
        BRS_INIT : positive := 158  -- BRS bit length until one is measured: that of a node sampling at 75 %
                                -- and 70 %. It only matters for a frame with a recessive ESI bit (an error
                                -- passive sender) before any other: there is no edge to time then. An
                                -- edge up to half a data bit either side of the guess is still followed
    );
    port (
        clk          : in  std_logic;
        en           : in  std_logic;              -- '0': hold in the "wait for idle" state, no events
        rxd          : in  std_logic;              -- bus level, dominant = '0' (asynchronous)
        -- events, one clock each
        ev_sof       : out std_logic := '0';       -- start of frame confirmed (at the SOF sample point)
        ev_arb       : out std_logic := '0';       -- identifier complete (id, ide valid)
        ev_fdf       : out std_logic := '0';       -- it is a CAN FD frame
        ev_brs       : out std_logic := '0';       -- bit-rate switch: the fast phase starts here
        ev_esi       : out std_logic := '0';       -- ESI recessive: the transmitter is error passive
        ev_ack       : out std_logic := '0';       -- ACK slot dominant
        ev_nak       : out std_logic := '0';       -- ACK slot recessive: nobody acknowledged
        ev_ok        : out std_logic := '0';       -- frame complete: CRC good, acknowledged, EOF intact
        ev_ovl       : out std_logic := '0';       -- overload flag (dominant in the last EOF bit or the intermission)
        ev_crc_err   : out std_logic := '0';       -- CRC or stuff-count mismatch
        ev_stuff_err : out std_logic := '0';       -- six equal bits: stuff error or an error flag
        ev_form_err  : out std_logic := '0';       -- a fixed-form bit is wrong (delimiters, EOF, fixed stuff bits)
        -- status
        busy         : out std_logic := '0';       -- level: inside a frame
        data_phase   : out std_logic := '0';       -- level: data-phase bit rate in use
        id           : out std_logic_vector(28 downto 0) := (others => '0');  -- base ID in 28..18
        ide          : out std_logic := '0';
        fdf          : out std_logic := '0';
        brs          : out std_logic := '0';
        dlc          : out std_logic_vector(3 downto 0) := (others => '0');
        -- for the bus view (vga_scope)
        dbg_state    : out std_logic_vector(4 downto 0);                       -- position of the state in t_st
        in_data      : out std_logic;                                          -- level: in the data field
        rx_byte      : out std_logic_vector(7 downto 0) := (others => '0');    -- a data byte ...
        rx_byte_stb  : out std_logic := '0';                                   -- ... valid for one clock
        bit_stb      : out std_logic;                                          -- a bit was sampled
        bit_stuff    : out std_logic;                                          -- and it is a stuff bit
        fld          : out std_logic;                                          -- level: in the identifier or the CRC
        fld_val      : out std_logic_vector(31 downto 0) := (others => '0');   -- that field, hex digits from the left ...
        fld_nd       : out std_logic_vector(3 downto 0) := (others => '0');    -- ... this many of them ...
        fld_stb      : out std_logic := '0';                                   -- ... valid for one clock
        -- for a node that takes part (canfd_tx, the terminal)
        idle         : out std_logic;                                          -- level: waiting for a start of frame
        ack_dom      : out std_logic := '0';                                   -- level: the ACK slot of a frame with a good CRC
        -- settings, see above (they may change at any time; a frame then under way may be lost)
        cfg_nsp      : in  unsigned(8 downto 0) := to_unsigned(NSP, 9);
        cfg_filt     : in  unsigned(1 downto 0) := "10";
        cfg_catch    : in  std_logic := '0';
        cfg_hold     : in  unsigned(2 downto 0) := "101";
        cfg_win      : in  unsigned(1 downto 0) := "00"
    );
end entity canfd_rx;

architecture rtl of canfd_rx is
    constant SYNC_PH : natural := 2;     -- the edge is seen one clock after it happened (two with a filter of 3)

    type t_st is (ST_INTEG, ST_IDLE, ST_SOF, ST_ID, ST_RTR, ST_IDE, ST_IDX, ST_RTRX, ST_FDF, ST_R0,
                  ST_RES, ST_BRS, ST_ESI, ST_DLC, ST_DATA, ST_CRC, ST_SCNT, ST_FCRC,
                  ST_CDEL, ST_ACK, ST_ADEL, ST_EOF, ST_IFS);
    signal state : t_st := ST_INTEG;

    -- input: two-stage synchroniser, then a two-sample agreement filter (drops glitches under 20 ns)
    signal s0, s1, f, f_d : std_logic := '1';
    signal s1_d     : std_logic := '1';
    signal s2       : std_logic := '1';       -- the unfiltered level, in step with f
    -- the same for short pulses: c0 is set by a recessive level at once, whatever the clock does, and
    -- taken back at the first clock edge that finds the bus dominant. c3 is in step with s2: "recessive
    -- at some time in the 10 ns up to that sample"
    signal c0, c1, c2, c3 : std_logic := '1';
    signal c3_d     : std_logic := '1';
    signal hold     : unsigned(2 downto 0) := (others => '0');   -- clocks left in which recessive does not count
    -- data phase: the bit is recessive if the bus was seen recessive at any time in it
    signal rec      : std_logic := '0';       -- seen recessive in this bit
    signal pend     : std_logic := '0';       -- the bit time is over, decide in this clock
    signal rec_c    : std_logic := '0';       -- seen recessive in the clock the bit time ran out, for the next bit

    -- bit timing
    signal ph       : unsigned(8 downto 0) := (others => '0');
    signal sampled  : std_logic := '0';
    signal smp_r    : std_logic := '0';       -- a bit was sampled in the previous clock ...
    signal b_r      : std_logic := '1';       -- ... and this is its value
    signal fast     : std_logic := '0';
    signal brs_wait : std_logic := '0';       -- in the tail of a recessive BRS bit, still at the nominal rate
    signal brs_meas : std_logic := '0';       -- the edge that ends the BRS bit has not been seen yet
    signal brs_len  : unsigned(8 downto 0) := to_unsigned(BRS_INIT, 9);
    signal last_smp : std_logic := '1';

    -- stuffing
    signal stuff_dyn    : std_logic := '0';   -- dynamic stuffing applies to the next bit
    signal expect_stuff : std_logic := '0';   -- the next bit is a stuff bit
    signal run          : unsigned(2 downto 0) := (others => '0');
    signal last_b       : std_logic := '1';
    signal stuff_cnt    : unsigned(2 downto 0) := (others => '0');
    signal fsb_next     : std_logic := '0';   -- the next bit is a fixed stuff bit
    signal grp          : unsigned(1 downto 0) := (others => '0');

    -- frame fields
    signal cnt      : unsigned(9 downto 0) := (others => '0');
    signal id_r     : std_logic_vector(28 downto 0) := (others => '0');
    signal rtr_r, ide_r, fdf_r, brs_r : std_logic := '0';
    signal dlc_r    : std_logic_vector(3 downto 0) := (others => '0');
    signal sc_r     : std_logic_vector(3 downto 0) := (others => '0');
    signal long_crc : std_logic := '0';       -- CRC21 (more than 16 data octets)
    signal crc_ok   : std_logic := '0';
    signal acked    : std_logic := '0';
    signal ack2     : std_logic := '0';
    signal rec_cnt  : unsigned(3 downto 0) := (others => '0');
    signal byte_sh  : std_logic_vector(6 downto 0) := (others => '0');
    signal crc_sh   : std_logic_vector(19 downto 0) := (others => '0');   -- the CRC as received

    signal c15 : std_logic_vector(14 downto 0) := (others => '0');
    signal c17 : std_logic_vector(16 downto 0) := (others => '0');
    signal c21 : std_logic_vector(20 downto 0) := (others => '0');
    constant POLY15 : std_logic_vector(14 downto 0) := "100" & x"599";        -- 0x4599
    constant POLY17 : std_logic_vector(16 downto 0) := '1' & x"685B";         -- 0x3685B without x^17
    constant POLY21 : std_logic_vector(20 downto 0) := '1' & x"02899";        -- 0x302899 without x^21

    function crc_step(c : std_logic_vector; b : std_logic; poly : std_logic_vector) return std_logic_vector is
        variable r : std_logic_vector(c'length - 1 downto 0);
    begin
        r := c(c'high - 1 downto c'low) & '0';
        if (c(c'high) xor b) = '1' then
            r := r xor poly;
        end if;
        return r;
    end function;

    -- data octets for a DLC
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
begin
    assert NSP + 4 <= NBT and BRS_INIT > NSP + 4 and BRS_INIT <= NBT
        report "canfd_rx: the sample point must leave at least two clocks to the end of the bit" severity failure;

    process (clk, rxd)
    begin
        if rxd = '1' then
            c0 <= '1';
        elsif rising_edge(clk) then
            c0 <= '0';
        end if;
    end process;

    busy       <= '0' when state = ST_INTEG or state = ST_IDLE else '1';
    idle       <= '1' when state = ST_IDLE else '0';
    data_phase <= fast;
    id  <= id_r;
    ide <= ide_r;
    fdf <= fdf_r;
    brs <= brs_r;
    dlc <= dlc_r;
    dbg_state <= std_logic_vector(to_unsigned(t_st'pos(state), 5));
    in_data   <= '1' when state = ST_DATA else '0';
    bit_stb   <= smp_r when state /= ST_IDLE and state /= ST_INTEG else '0';
    bit_stuff <= expect_stuff or fsb_next;
    fld       <= '1' when state = ST_ID or state = ST_IDX or state = ST_CRC or state = ST_FCRC else '0';

    process (clk)
        variable p        : natural range 0 to 511;
        variable bt, sp   : natural range 0 to 511;
        variable fall     : std_logic;
        variable len      : natural range 0 to 1023;
        variable smp      : boolean;
        variable b        : std_logic;
        variable step     : boolean;                       -- hand this bit to the frame parser
        variable n15      : std_logic_vector(14 downto 0);
        variable n17      : std_logic_vector(16 downto 0);
        variable n21      : std_logic_vector(20 downto 0);
        variable d        : std_logic_vector(3 downto 0);
        variable nbytes   : natural range 0 to 64;
        variable g        : unsigned(2 downto 0);
        variable sc       : std_logic_vector(3 downto 0);
        variable to_crc   : boolean;                       -- the data field (or the DLC, if empty) just ended
        variable err      : boolean;
        variable early    : boolean;                       -- a falling edge ends a bit that is not decided yet
        variable wrapped  : boolean;
        variable lvl      : std_logic;                     -- data phase: recessive seen in this clock
        variable late     : natural range 0 to 2;          -- half clocks by which this edge is seen later still

        procedure fail is
        begin
            err := true;
        end procedure;
    begin
        if rising_edge(clk) then
            ev_sof <= '0'; ev_arb <= '0'; ev_fdf <= '0'; ev_brs <= '0'; ev_esi <= '0';
            ev_ack <= '0'; ev_nak <= '0'; ev_ok <= '0'; ev_ovl <= '0';
            ev_crc_err <= '0'; ev_stuff_err <= '0'; ev_form_err <= '0';
            rx_byte_stb <= '0';
            fld_stb <= '0';

            s0 <= rxd; s1 <= s0; s1_d <= s1;
            case cfg_filt is
                when "01"   => f <= s1;
                when "11"   => if s1 = s0 and s1 = s1_d then f <= s1; end if;
                when others => if s1 = s0 then f <= s1; end if;
            end case;
            s2   <= s1;
            c1 <= c0; c2 <= c1; c3 <= c2; c3_d <= c3;
            f_d  <= f;
            if fast = '1' and cfg_catch = '1' then
                -- data phase with short pulses caught: they have to count as edges too, or a run of
                -- lone recessive bits (a frame of zeros: five dominant, one stuff bit) leaves nothing to
                -- synchronise on. c3 goes low a clock after the level does
                fall := c3_d and not c3;
                late := 2;
            else
                fall := f_d and not f;
                if cfg_filt = "11" then late := 2; else late := 0; end if;
            end if;
            lvl  := s2 or (c3 and cfg_catch);
            if fast = '1' and hold /= 0 then
                fall := '0';
                lvl  := '0';
            end if;
            if hold /= 0 then hold <= hold - 1; end if;

            -- ---- bit timing ----------------------------------------------------
            if fast = '1' then bt := DBT; else bt := NBT; end if;
            sp := to_integer(cfg_nsp);
            if brs_wait = '1' then bt := to_integer(brs_len); end if;
            p := to_integer(ph) + 2;
            early   := false;
            wrapped := false;
            if fall = '1' and (state = ST_IDLE or state = ST_INTEG or last_smp = '1' or fast = '1') then
                early := fast = '1' and (pend = '1' or to_integer(ph) >= DBT / 2 + late);
                -- the edge that ends a recessive BRS bit: note how long the bit was. ph is the
                -- time from the start of the bit to the edge (which is seen one clock late)
                if brs_meas = '1' then
                    if brs_wait = '1' then len := to_integer(ph); else len := to_integer(brs_len) + to_integer(ph); end if;
                    if len > sp + 4 + late and len <= NBT + late then
                        brs_len <= to_unsigned(len - late, brs_len'length);
                    end if;
                end if;
                p := SYNC_PH + late;
                hold <= cfg_hold;
                sampled <= '0';
                if brs_wait = '1' then fast <= '1'; end if;
                brs_wait <= '0';
            elsif p >= bt then
                p := p - bt;
                wrapped := true;
                -- the ACK slot starts here; hold it for 85 % of the bit
                if state = ST_ACK and crc_ok = '1' and fast = '0' then ack_dom <= '1'; end if;
                sampled <= '0';
                if brs_wait = '1' then fast <= '1'; end if;
                brs_wait <= '0';
            end if;
            if fall = '1' or (smp_r = '1' and state /= ST_BRS) then
                brs_meas <= '0';
            end if;
            -- the sample is registered here and decoded in the next clock, which keeps the bit
            -- counter and the frame logic out of each other's timing paths
            if p >= (NBT * 17) / 20 then ack_dom <= '0'; end if;
            smp_r <= '0';
            if fast = '1' then
                -- Data phase. The tap sees the bus let go of a dominant bit so late that a lone
                -- recessive bit can be down to its last 20 ns, too little for a sample point.
                -- Dominant edges are on time, so a recessive level anywhere in the bit means a
                -- recessive bit. The bit is decided one clock after its time ran out, or by the
                -- edge that starts the next. Whether those last two clocks still count for it is
                -- cfg_win: a slow bus has the end of a lone recessive bit there, a fast one the
                -- start of the next bit.
                if fall = '1' then
                    if early then
                        smp_r <= '1'; b_r <= '1'; last_smp <= '1';
                    end if;
                    rec <= '0'; pend <= '0'; rec_c <= '0';
                elsif pend = '1' then
                    -- what this clock shows belongs to the bit that ended (cfg_win 2) or to the next
                    if cfg_win = 2 then
                        smp_r <= '1'; b_r <= rec or lvl; last_smp <= rec or lvl;
                        rec <= '0';
                    else
                        smp_r <= '1'; b_r <= rec; last_smp <= rec;
                        rec <= rec_c or lvl;
                    end if;
                    pend <= '0'; rec_c <= '0';
                else
                    if wrapped and cfg_win = 0 then
                        rec_c <= lvl;
                    else
                        rec <= rec or lvl;
                    end if;
                    if wrapped then pend <= '1'; end if;
                end if;
            else
                rec <= '0'; pend <= '0'; rec_c <= '0';
                if sampled = '0' and p >= sp and fall = '0' then
                    smp_r    <= '1';
                    b_r      <= f;
                    sampled  <= '1';
                    last_smp <= f;
                end if;
            end if;
            smp := smp_r = '1';
            b   := b_r;

            -- ---- start of frame --------------------------------------------------
            if fall = '1' and state = ST_IDLE then
                state        <= ST_SOF;
                run          <= (others => '0');
                last_b       <= '1';
                stuff_dyn    <= '1';
                expect_stuff <= '0';
                stuff_cnt    <= (others => '0');
                fsb_next     <= '0';
                c15 <= (others => '0');
                c17 <= (16 => '1', others => '0');
                c21 <= (20 => '1', others => '0');
                crc_ok <= '0'; acked <= '0'; ack2 <= '0';
            end if;

            -- ---- one received bit ------------------------------------------------
            err := false;
            if smp and state = ST_INTEG then
                -- bus integration: 11 recessive bits in a row
                if b = '0' then
                    rec_cnt <= (others => '0');
                elsif rec_cnt = 10 then
                    state <= ST_IDLE;
                else
                    rec_cnt <= rec_cnt + 1;
                end if;

            elsif smp and state /= ST_IDLE then
                step := true;
                n15 := c15; n17 := c17; n21 := c21;

                if expect_stuff = '1' then
                    -- a dynamic stuff bit: must differ, is dropped, but counts for the FD CRCs
                    step := false;
                    expect_stuff <= '0';
                    if b = last_b then
                        ev_stuff_err <= '1';
                        fail;
                    else
                        run       <= to_unsigned(1, 3);
                        last_b    <= b;
                        stuff_cnt <= stuff_cnt + 1;
                        n17 := crc_step(c17, b, POLY17);
                        n21 := crc_step(c21, b, POLY21);
                    end if;
                elsif stuff_dyn = '1' then
                    if b = last_b then
                        run <= run + 1;
                        if run = 4 then expect_stuff <= '1'; end if;
                    else
                        run <= to_unsigned(1, 3);
                    end if;
                    last_b <= b;
                    n15 := crc_step(c15, b, POLY15);
                    n17 := crc_step(c17, b, POLY17);
                    n21 := crc_step(c21, b, POLY21);
                elsif state = ST_SCNT or state = ST_FCRC then
                    if fsb_next = '1' then
                        -- fixed stuff bit: the inverse of the bit before it, not part of the CRC
                        step := false;
                        fsb_next <= '0';
                        grp <= (others => '0');
                        if b = last_b then
                            ev_form_err <= '1';
                            fail;
                        end if;
                    else
                        grp <= grp + 1;
                        if grp = 3 then fsb_next <= '1'; end if;
                        n17 := crc_step(c17, b, POLY17);
                        n21 := crc_step(c21, b, POLY21);
                    end if;
                    last_b <= b;
                end if;
                c15 <= n15; c17 <= n17; c21 <= n21;

                if step and not err then
                    to_crc := false;
                    case state is
                        when ST_SOF =>
                            if b = '1' then
                                state <= ST_IDLE;           -- a glitch, not a start of frame
                                stuff_dyn <= '0';
                            else
                                ev_sof <= '1';
                                state  <= ST_ID;
                                cnt    <= to_unsigned(10, cnt'length);
                                id_r   <= (others => '0');
                            end if;

                        when ST_ID =>
                            id_r(18 + to_integer(cnt(3 downto 0))) <= b;
                            if cnt = 0 then
                                state   <= ST_RTR;
                                fld_val <= '0' & id_r(28 downto 19) & b & x"00000";
                                fld_nd  <= x"3";
                                fld_stb <= '1';
                            else
                                cnt <= cnt - 1;
                            end if;

                        when ST_RTR =>                      -- RTR (classic), RRS (FD) or SRR (extended)
                            rtr_r <= b;
                            state <= ST_IDE;

                        when ST_IDE =>
                            ide_r <= b;
                            if b = '1' then
                                state <= ST_IDX;
                                cnt   <= to_unsigned(17, cnt'length);
                            else
                                state <= ST_FDF;
                            end if;

                        when ST_IDX =>
                            id_r(to_integer(cnt(4 downto 0))) <= b;
                            if cnt = 0 then
                                state   <= ST_RTRX;
                                fld_val <= "000" & id_r(28 downto 1) & b;
                                fld_nd  <= x"8";
                                fld_stb <= '1';
                            else
                                cnt <= cnt - 1;
                            end if;

                        when ST_RTRX =>
                            rtr_r <= b;
                            state <= ST_FDF;

                        when ST_FDF =>                      -- FDF, called r0 (base) or r1 (extended) in classic CAN
                            fdf_r  <= b;
                            brs_r  <= '0';
                            ev_arb <= '1';
                            cnt    <= to_unsigned(3, cnt'length);
                            if b = '1' then
                                ev_fdf <= '1';
                                state  <= ST_RES;
                            elsif ide_r = '1' then
                                state <= ST_R0;
                            else
                                state <= ST_DLC;
                            end if;

                        when ST_R0 =>
                            state <= ST_DLC;

                        when ST_RES =>                      -- recessive here is not CAN FD (CAN XL): give up on the frame
                            if b = '1' then
                                ev_form_err <= '1';
                                fail;
                            else
                                state <= ST_BRS;
                            end if;

                        when ST_BRS =>
                            brs_r <= b;
                            if b = '1' then
                                ev_brs   <= '1';
                                brs_wait <= '1';            -- the fast phase starts where this bit ends
                                brs_meas <= '1';
                            end if;
                            state <= ST_ESI;

                        when ST_ESI =>
                            if b = '1' then ev_esi <= '1'; end if;
                            state <= ST_DLC;

                        when ST_DLC =>
                            d := dlc_r(2 downto 0) & b;
                            dlc_r <= d;
                            if cnt = 0 then
                                if fdf_r = '1' then
                                    nbytes := fd_len(d);
                                elsif rtr_r = '1' then
                                    nbytes := 0;
                                elsif d(3) = '1' then
                                    nbytes := 8;
                                else
                                    nbytes := to_integer(unsigned(d));
                                end if;
                                if nbytes > 16 then long_crc <= '1'; else long_crc <= '0'; end if;
                                if nbytes = 0 then
                                    to_crc := true;
                                else
                                    state <= ST_DATA;
                                    cnt   <= to_unsigned(nbytes * 8 - 1, cnt'length);
                                end if;
                            else
                                cnt <= cnt - 1;
                            end if;

                        when ST_DATA =>
                            byte_sh <= byte_sh(5 downto 0) & b;
                            if cnt(2 downto 0) = 0 then
                                rx_byte     <= byte_sh & b;
                                rx_byte_stb <= '1';
                            end if;
                            if cnt = 0 then to_crc := true; else cnt <= cnt - 1; end if;

                        when ST_CRC =>
                            crc_sh <= crc_sh(18 downto 0) & b;
                            if cnt = 0 then
                                fld_val <= '0' & crc_sh(13 downto 0) & b & x"0000";
                                fld_nd  <= x"4";
                                fld_stb <= '1';
                                stuff_dyn <= '0';           -- a stuff bit still owed after the last CRC bit is taken above
                                state     <= ST_CDEL;
                                if n15 = (n15'range => '0') then
                                    crc_ok <= '1';
                                else
                                    ev_crc_err <= '1';
                                end if;
                            else
                                cnt <= cnt - 1;
                            end if;

                        when ST_SCNT =>                     -- three gray-coded bits and a parity bit
                            sc := sc_r(2 downto 0) & b;
                            sc_r <= sc;
                            if cnt = 0 then
                                state <= ST_FCRC;
                                if long_crc = '1' then
                                    cnt <= to_unsigned(20, cnt'length);
                                else
                                    cnt <= to_unsigned(16, cnt'length);
                                end if;
                            else
                                cnt <= cnt - 1;
                            end if;

                        when ST_FCRC =>
                            crc_sh <= crc_sh(18 downto 0) & b;
                            if cnt = 0 then
                                if long_crc = '1' then
                                    fld_val <= "000" & crc_sh(19 downto 0) & b & x"00";
                                    fld_nd  <= x"6";
                                else
                                    fld_val <= "000" & crc_sh(15 downto 0) & b & x"000";
                                    fld_nd  <= x"5";
                                end if;
                                fld_stb <= '1';
                                state <= ST_CDEL;
                                g := stuff_cnt xor ('0' & stuff_cnt(2 downto 1));
                                if ((long_crc = '1' and n21 = (n21'range => '0')) or
                                    (long_crc = '0' and n17 = (n17'range => '0')))
                                   and sc_r = std_logic_vector(g) & (g(2) xor g(1) xor g(0)) then
                                    crc_ok <= '1';
                                else
                                    ev_crc_err <= '1';
                                end if;
                            else
                                cnt <= cnt - 1;
                            end if;

                        when ST_CDEL =>
                            if fast = '1' then
                                fast <= '0';
                                -- the delimiter is DBT + NBT - brs_len long; carry on at the nominal
                                -- rate from the matching position (p is how far past DBT it is now)
                                p := p + to_integer(brs_len);
                                sampled <= '1';
                            end if;
                            if b = '0' then
                                ev_form_err <= '1';
                                fail;
                            else
                                state <= ST_ACK;
                            end if;

                        when ST_ACK =>
                            if b = '0' then
                                acked  <= '1';
                                ev_ack <= '1';
                            else
                                ev_nak <= '1';
                            end if;
                            state <= ST_ADEL;

                        when ST_ADEL =>
                            if b = '1' then
                                state <= ST_EOF;
                                cnt   <= to_unsigned(6, cnt'length);
                            elsif fdf_r = '1' and acked = '1' and ack2 = '0' then
                                ack2 <= '1';                -- CAN FD allows the ACK to be two bits long
                            else
                                ev_form_err <= '1';
                                fail;
                            end if;

                        when ST_EOF =>
                            if cnt = 0 then
                                -- the last EOF bit: a receiver already counts the frame as good, and
                                -- dominant here is an overload flag, not an error
                                if crc_ok = '1' and acked = '1' then
                                    ev_ok <= '1';
                                end if;
                                if b = '0' then
                                    ev_ovl <= '1';
                                    fail;
                                else
                                    state <= ST_IFS;
                                    cnt   <= to_unsigned(1, cnt'length);
                                end if;
                            elsif b = '0' then
                                ev_form_err <= '1';
                                fail;
                            else
                                cnt <= cnt - 1;
                            end if;

                        when ST_IFS =>                      -- two bits; a dominant third one is the next SOF
                            if b = '0' then
                                ev_ovl <= '1';
                                fail;
                            elsif cnt = 0 then
                                state <= ST_IDLE;
                            else
                                cnt <= cnt - 1;
                            end if;

                        when others => null;
                    end case;

                    if to_crc then
                        if fdf_r = '1' then
                            -- FD: no dynamic stuff bit after the data field, the first fixed one takes its place
                            stuff_dyn    <= '0';
                            expect_stuff <= '0';
                            fsb_next     <= '1';
                            state        <= ST_SCNT;
                            cnt          <= to_unsigned(3, cnt'length);
                        else
                            state <= ST_CRC;
                            cnt   <= to_unsigned(14, cnt'length);
                        end if;
                    end if;
                end if;
            end if;

            if err or en = '0' then
                state        <= ST_INTEG;
                rec_cnt      <= (others => '0');
                fast         <= '0';
                brs_wait     <= '0';
                brs_meas     <= '0';
                stuff_dyn    <= '0';
                expect_stuff <= '0';
                fsb_next     <= '0';
            end if;
            if en = '0' then
                ev_sof <= '0'; ev_arb <= '0'; ev_fdf <= '0'; ev_brs <= '0'; ev_esi <= '0';
                ev_ack <= '0'; ev_nak <= '0'; ev_ok <= '0'; ev_ovl <= '0';
                ev_crc_err <= '0'; ev_stuff_err <= '0'; ev_form_err <= '0';
            end if;

            ph <= to_unsigned(p, ph'length);
        end if;
    end process;
end architecture rtl;
