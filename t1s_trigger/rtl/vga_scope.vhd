-- Bus view for the VGA status screen: what was on the bus around the last
-- trigger, as a logic analyser would show it.
--
--   waveform   the line, three levels: positive (RXN low), idle, negative (RX
--              low). CAN only uses idle and one of the others
--   ticks      one per decoded bit (CAN; a stuff bit in red) or 5B symbol (T1S)
--   states     what the decoder took each stretch for, as a coloured band with
--              a three-letter name wherever the band is wide enough
--   bytes      the data bytes, each in a box under the bits it came from; the CAN
--              identifier and the CRC as received get a box the same way
--
-- The trigger is in the middle of the screen (yellow line). One pixel is
-- COL_CLKS clocks: 30 ns by default, the coarsest step at which a byte of
-- either bus (1 us on CAN FD at 8 Mbit/s, 0.8 us on 10BASE-T1S) is still
-- wide enough for its two hex digits.
--
-- Capture (clk). Every COL_CLKS clocks one word goes into a recording that
-- never stops, a ring of 2**RING_AW columns: lowest and highest line level of
-- the column, decoder state, in-data flag, a byte if one completed, bit tick.
-- A trigger puts its column into a short queue. Once half a screen has been
-- recorded after it, its window (half a screen either side) is read back out
-- of the ring, a column per clock, three times as fast as the ring is
-- written. So every trigger gets its own window, also triggers that are
-- closer together than the window is wide. One window takes H_ACT clocks
-- (19 us at 1920), which is the limit over time: about 50,000 triggers a
-- second. The ring's depth sets how far behind the reading may fall in a
-- burst before the start of a window is recorded over: 2**RING_AW - H_ACT
-- columns (4096: 65 us). A trigger whose window is lost, or that finds the
-- queue full, is dropped, and the trigger line is drawn red for half a second.
--
-- What is read back goes two ways:
--   * into a copy for the screen (two of them: the one on screen and the one
--     being written), so the screen always has the last trigger complete;
--   * with fade /= 0, into a count per pixel column of how often the line
--     was at each level, moved between two levels, and had a bit tick there.
--     A count is kept as its logarithm (5.7 bits: 8.0 after one hit, one more
--     for every doubling, the small steps made by chance), so it is narrow
--     and still holds millions of hits. Once a frame the counts fade: a step
--     down in the logarithm, which is an exponential decay; a single hit is
--     gone after 4, 16, 64, 256 or 1024 frames (fade 2..6), with fade 1 after
--     one frame and with fade 7 never. The same count is kept of the triggers
--     themselves, and the screen shows each count against that one: the top
--     colour for a pixel that was hit every time, one step down the ramp for
--     every halving, so rare things are told from common ones whatever the
--     trigger rate. The last trigger is drawn over it in white, and the state
--     band and the bytes are always the last trigger's.
--
-- Display (pclk). At the start of the vertical blanking it asks the capture
-- side for a picture. That side then swaps the two copies if a new one is
-- complete, fades the counts and writes their colour steps into a memory of
-- their own, and answers; all of it is over long before the first line of
-- the view. If the copy is a new one, it is read through once to find the
-- runs of equal state and the bytes; the ones wide enough for a label go
-- into two short lists (start pixel, what to print), centred. While drawing,
-- a cursor steps through the list of the band the line is in.
--
-- rgb / on / lab are valid four clocks after hc, as vga_status expects.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.vga_pkg.all;
use work.oled_font_pkg.all;

entity vga_scope is
    generic (
        H_ACT    : positive := 1920;          -- visible pixels per line
        SCALE    : positive := 4;             -- the mode's font scale (sets the row heights)
        COL_CLKS : positive := 3;             -- clocks per pixel
        RING_AW  : positive := 12;            -- the recording holds 2**RING_AW columns (see above)
        FIFO_AW  : positive := 5              -- and 2**FIFO_AW triggers can wait for their window
    );
    port (
        -- capture side
        clk       : in  std_logic;
        rx_i      : in  std_logic;                        -- low: line negative (asynchronous)
        rxn_i     : in  std_logic;                        -- low: line positive
        mode_can  : in  std_logic;
        state     : in  std_logic_vector(4 downto 0);     -- decoder state (names and colours below)
        in_data   : in  std_logic;                        -- level: data field
        val       : in  std_logic_vector(31 downto 0);    -- a byte or field, hex digits from the left
        nd        : in  std_logic_vector(3 downto 0);     -- how many digits (2 for a byte)
        val_stb   : in  std_logic;                        -- it is complete
        tick      : in  std_logic;                        -- a bit (CAN) or symbol (T1S) was decoded
        tick_red  : in  std_logic;                        -- ... and it is a stuff bit
        trig      : in  std_logic;
        fade      : in  std_logic_vector(2 downto 0) := "000";   -- 0: the last trigger only; 1..6: all of them,
                                                          -- fading faster .. slower; 7: all, never fading
        clear     : in  std_logic := '0';                 -- pulse: forget the counts
        -- display side
        pclk        : in  std_logic;
        frame_start : in  std_logic;                      -- pulse in the vertical blanking, once per frame
        eol         : in  std_logic;                      -- pulse in the last clock of a line
        hc          : in  unsigned(11 downto 0);          -- pixel in the line
        line_on     : in  std_logic;                      -- this line is in the bus view
        ly          : in  unsigned(7 downto 0);           -- and this is its number there
        rgb         : out std_logic_vector(11 downto 0) := (others => '0');
        on_o        : out std_logic := '0';               -- rgb is a pixel of the view
        lab         : out std_logic := '0'                -- a pixel of a label (white, on top)
    );
end entity vga_scope;

architecture rtl of vga_scope is
    constant AW   : natural := 11;
    constant HALF : natural := H_ACT / 2;
    constant LS   : natural := SC_LS;
    constant CHW  : natural := 6 * LS;              -- label character pitch
    -- state names are set one pixel tighter, so that a name still fits the 33 pixels of
    -- one bit at 1 Mbit/s (SOF, RTR, IDE, FDF, ACK ...)
    constant CHW_ST : natural := CHW - 1;
    constant ST_TXT : natural := 3 * CHW_ST - 1;    -- a state name: 32 pixels
    constant ST_MIN : natural := ST_TXT + 1;        -- narrowest run that gets its name (one pixel is its left edge)

    -- rows of the view
    constant WH     : natural := sc_wave_h(SCALE);
    constant TKH    : natural := sc_tick_h(SCALE);
    constant TH     : natural := (SCALE + 1) / 2;   -- thickness of the trace
    constant Y_TICK : natural := WH;
    constant Y_ST   : natural := WH + TKH + 2;
    constant Y_BY   : natural := Y_ST + SC_BH + 2;
    constant Y_POS  : natural := SCALE;             -- first line of each level of the trace
    constant Y_ZERO : natural := WH / 2 - TH / 2;
    constant Y_NEG  : natural := WH - SCALE - TH;

    subtype t_rgb is std_logic_vector(11 downto 0);
    constant RGB_WAVE : t_rgb := x"8F8";
    constant RGB_TRIG : t_rgb := x"FE0";
    constant RGB_MISS : t_rgb := x"F22";            -- the trigger line when triggers were dropped
    constant RGB_LAST : t_rgb := x"FFF";            -- the last trigger, over the counts
    -- the counts: from seldom (blue) to every time (yellow)
    type t_ramp is array (0 to 15) of t_rgb;
    constant RAMP : t_ramp := (x"000", x"34A", x"25B", x"26C", x"17C", x"08B", x"09A", x"0A8",
                               x"0B6", x"1C4", x"3D3", x"5E2", x"8E1", x"AE0", x"CE0", x"FD0");
    constant RGB_TICK : t_rgb := x"49F";
    constant RGB_STUF : t_rgb := x"F33";
    constant RGB_BYTE : t_rgb := x"021";
    constant RGB_SEP  : t_rgb := x"1B5";

    -- ---- decoder states: name and band colour; index = CAN & state -----------------
    type t_st_info is record
        name : string(1 to 3);
        col  : t_rgb;                               -- black: no band, no name
    end record;
    type t_st_tab is array (0 to 63) of t_st_info;
    constant NONE : t_st_info := ("   ", x"000");
    constant ST_TAB : t_st_tab := (
        -- 10BASE-T1S (t1s_pcs_rx.t_state)
        0 => NONE,           1 => ("BCN", x"850"), 2 => ("SYN", x"25A"), 3 => ("SSD", x"A22"),
        4 => ("PRE", x"555"), 5 => ("SFD", x"62A"), 6 => ("DAT", x"161"), 7 => ("ESD", x"077"),
        8 => ("BRS", x"850"), 9 => ("HB ", x"444"), 10 => ("JNK", x"A22"),
        -- CAN (canfd_rx.t_st)
        32 => NONE,           33 => NONE,           34 => ("SOF", x"A22"), 35 => ("ID ", x"25A"),
        36 => ("RTR", x"555"), 37 => ("IDE", x"346"), 38 => ("IDX", x"25A"), 39 => ("RTR", x"555"),
        40 => ("FDF", x"555"), 41 => ("R0 ", x"346"), 42 => ("RES", x"346"), 43 => ("BRS", x"A22"),
        44 => ("ESI", x"555"), 45 => ("DLC", x"62A"), 46 => ("DAT", x"161"), 47 => ("CRC", x"850"),
        48 => ("SCN", x"850"), 49 => ("CRC", x"850"), 50 => ("CDL", x"555"), 51 => ("ACK", x"077"),
        52 => ("ADL", x"346"), 53 => ("EOF", x"444"), 54 => ("IFS", x"333"),
        others => NONE);
    -- the same as font codes and colours, for the pixel logic
    type t_name_rom is array (0 to 255) of t_char;          -- index: CAN & state & character
    function make_names return t_name_rom is
        variable r : t_name_rom := (others => ch(' '));
    begin
        for i in 0 to 63 loop
            for k in 0 to 2 loop
                r(i * 4 + k) := ch(ST_TAB(i).name(k + 1));
            end loop;
        end loop;
        return r;
    end function;
    constant NAME_ROM : t_name_rom := make_names;
    type t_col_rom is array (0 to 63) of t_rgb;
    function make_cols return t_col_rom is
        variable r : t_col_rom;
    begin
        for i in r'range loop
            r(i) := ST_TAB(i).col;
        end loop;
        return r;
    end function;
    constant COL_ROM : t_col_rom := make_cols;

    -- ---- a column: [1:0] lowest level, [3:2] highest (0 negative, 1 idle, 2 positive),
    --      [8:4] state, [9] in data, [10] value complete, [42:11] the value, [46:43] its digits,
    --      [47] tick, [48] red tick
    subtype t_word is std_logic_vector(48 downto 0);
    constant RW    : natural := RING_AW;
    constant FA    : natural := FIFO_AW;
    constant GUARD : natural := 16;                 -- columns kept clear of the place being written
    constant DROP_AT : natural := 2**RW - GUARD;    -- a window that starts this far back is lost

    -- the recording
    type t_ring is array (0 to 2**RW - 1) of t_word;
    signal ring     : t_ring := (others => (others => '0'));
    signal ring_we  : std_logic := '0';
    signal ring_wa, ring_ra : unsigned(RW - 1 downto 0) := (others => '0');
    signal ring_wd, ring_q, ring_r : t_word := (others => '0');
    signal widx     : unsigned(RW - 1 downto 0) := (others => '0');       -- the column written next
    signal r0, r1, n0, n1 : std_logic := '1';
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of r0, r1, n0, n1 : signal is "TRUE";
    signal ccnt     : natural range 0 to COL_CLKS - 1 := 0;
    signal lmin, lmax, llast : unsigned(1 downto 0) := "01";
    signal c_bstb, c_tick, c_tred, c_trig : std_logic := '0';
    signal c_val    : std_logic_vector(31 downto 0) := (others => '0');
    signal c_nd     : std_logic_vector(3 downto 0) := (others => '0');
    signal fillc    : natural range 0 to H_ACT := 0;
    signal armed    : std_logic := '0';                                   -- half a screen is recorded

    -- triggers whose second half is still being recorded: their columns
    type t_fifo is array (0 to 2**FA - 1) of unsigned(RW - 1 downto 0);
    signal fifo     : t_fifo := (others => (others => '0'));
    signal f_wp, f_rp : unsigned(FA downto 0) := (others => '0');
    signal miss     : std_logic := '0';                                   -- one was dropped since the last frame

    -- the two copies for the screen: address = copy & pixel
    type t_snap is array (0 to 2**(AW + 1) - 1) of t_word;
    signal snap     : t_snap := (others => (others => '0'));
    signal snap_we  : std_logic := '0';
    signal snap_wa  : unsigned(AW downto 0) := (others => '0');
    signal snap_wd  : t_word := (others => '0');
    signal front    : std_logic := '0';                                   -- the copy on screen
    signal back     : std_logic := '1';                                   -- the one written
    signal snap_new : std_logic := '0';                                   -- back is complete and not shown yet
    signal can_b    : std_logic := '0';

    -- the counts: six per pixel, as logarithms (see above). 0: never hit
    constant NC : natural := 6;                     -- positive, idle, negative, pos-idle edge, idle-neg edge, tick
    subtype t_cnt is unsigned(11 downto 0);         -- 5.7 bits
    constant FIRST : t_cnt := to_unsigned(8 * 128, 12);                   -- after one hit
    subtype t_accw is std_logic_vector(NC * 12 - 1 downto 0);
    type t_acc is array (0 to 2**AW - 1) of t_accw;
    signal acc      : t_acc := (others => (others => '0'));
    signal acc_we   : std_logic := '0';
    signal acc_wa, acc_ra : unsigned(AW - 1 downto 0) := (others => '0');
    signal acc_wd, acc_q, acc_r : t_accw := (others => '0');
    signal ref      : t_cnt := (others => '0');                           -- the count of the triggers themselves
    -- their colour steps, for the screen: 0 nothing, 15 every time, one less for each halving
    subtype t_lvlw is std_logic_vector(NC * 4 - 1 downto 0);
    type t_lvl is array (0 to 2**AW - 1) of t_lvlw;
    signal lvl      : t_lvl := (others => (others => '0'));
    signal lvl_we   : std_logic := '0';
    signal lvl_wa   : unsigned(AW - 1 downto 0) := (others => '0');
    signal lvl_wd   : t_lvlw := (others => '0');

    -- One more hit on a count c is log2(c + 1) - log2(c) = log2(1 + 1/c) more in its logarithm.
    -- The table has that in 1/128 with 20 more bits, for c = 2**(n + 0.5): the count is only looked
    -- at in whole powers of two, so the middle of each is taken. The 20 bits are made up for by
    -- chance: one step more with that probability.
    type t_bump is array (0 to 23) of unsigned(27 downto 0);
    function make_bump return t_bump is
        variable r : t_bump;
    begin
        for n in r'range loop
            r(n) := to_unsigned(natural(round(128.0 * 1048576.0 * log2(1.0 + 2.0**(-(real(n) + 0.5))))), 28);
        end loop;
        return r;
    end function;
    constant BUMP : t_bump := make_bump;
    function add_hit(v : t_cnt; rnd : unsigned(19 downto 0)) return t_cnt is
        variable vi : natural range 0 to 31 := to_integer(v(11 downto 7));
        variable t  : unsigned(27 downto 0);
        variable d  : unsigned(8 downto 0);
        variable s  : unsigned(12 downto 0);
    begin
        if v = 0 then return FIRST; end if;
        -- (a count that has faded to under one hit: the hit and what is left of it)
        if vi < 8 then t := BUMP(7 - vi); else t := BUMP(vi - 8); end if;
        d := resize(t(27 downto 20), 9);
        if rnd < t(19 downto 0) then d := d + 1; end if;
        if vi < 8 then return FIRST + resize(d, 12); end if;
        s := resize(v, 13) + d;
        if s(12) = '1' then return (others => '1'); end if;
        return s(11 downto 0);
    end function;
    -- fading: a step down per frame. fade 1 empties, fade 7 keeps
    type t_dec is array (0 to 7) of t_cnt;
    constant DEC : t_dec := (x"000", x"FFF", x"100", x"040", x"010", x"004", x"001", x"000");
    function faded(v, d : t_cnt) return t_cnt is
    begin
        if v > d then return v - d; else return (others => '0'); end if;
    end function;
    function step(v, rf : t_cnt) return unsigned is
        variable df : unsigned(11 downto 0);
        variable n  : unsigned(5 downto 0);
    begin
        if v = 0 then return to_unsigned(0, 4); end if;
        if v >= rf then return to_unsigned(15, 4); end if;
        df := rf - v;
        n  := resize(shift_right(df + 64, 7), 6);   -- to the nearest whole halving
        if n >= 14 then return to_unsigned(1, 4); end if;
        return to_unsigned(15, 4) - n(3 downto 0);
    end function;
    function bool_sl(b : boolean) return std_logic is
    begin
        if b then return '1'; else return '0'; end if;
    end function;
    signal rnd      : unsigned(31 downto 0) := x"2545F491";

    -- reading a window back out (E_RUN, a column per clock), or going over the counts for a frame
    type t_eng is (E_IDLE, E_RUN, E_END);
    signal eng      : t_eng := E_IDLE;
    signal e_frame  : std_logic := '0';             -- the pass is the one for a frame
    signal e_acc    : std_logic := '0';             -- a window is counted too, not only copied
    signal e_clr    : std_logic := '0';
    signal e_dec, e_ref : t_cnt := (others => '0');
    signal e_x      : unsigned(AW - 1 downto 0) := (others => '0');
    signal e_ra     : unsigned(RW - 1 downto 0) := (others => '0');
    signal va, vq, vr : std_logic := '0';           -- address out, memories read, their words registered
    signal xa, xq, xr : unsigned(AW - 1 downto 0) := (others => '0');
    signal fade_r   : std_logic_vector(2 downto 0) := "000";
    signal clr_pend : std_logic := '0';
    signal done_acc : std_logic := '0';             -- pulse: a window is through (for the testbench)

    -- what the display is given (held while it reads it)
    signal s_buf, s_can, s_new, s_fade, s_miss : std_logic := '0';
    signal frozen   : std_logic := '0';
    signal a0, a1   : std_logic := '0';
    attribute ASYNC_REG of a0, a1 : signal is "TRUE";

    -- display side
    signal y0, y1   : std_logic := '0';
    attribute ASYNC_REG of y0, y1 : signal is "TRUE";
    signal req      : std_logic := '0';
    signal d_buf    : std_logic := '0';
    signal d_can    : std_logic := '0';
    signal d_fade   : std_logic := '0';                      -- the counts are shown
    signal miss_cnt : natural range 0 to 31 := 0;            -- frames the trigger line stays red
    signal l1, l2   : t_lvlw := (others => '0');
    signal d_valid  : std_logic := '0';                      -- there has been a capture
    signal saddr    : unsigned(AW - 1 downto 0) := (others => '0');
    signal q1, q2   : t_word := (others => '0');

    -- the pass over a new capture
    signal scan_go, scan_run, sv_1, sv_2 : std_logic := '0';
    signal scan_x, sx_1, sx_2 : unsigned(AW downto 0) := (others => '0');
    signal cur_st   : std_logic_vector(4 downto 0) := (others => '0');
    signal st_start, by_start : unsigned(AW downto 0) := (others => '0');
    signal by_open  : std_logic := '0';
    subtype t_ent is std_logic_vector(46 downto 0);          -- [46:36] first pixel, [35:32] digits, [31:0] state or value
    type t_list is array (0 to 127) of t_ent;
    signal lst_st, lst_by : t_list := (others => (others => '0'));
    signal n_st, n_by : unsigned(7 downto 0) := (others => '0');
    signal p_go, q_go : std_logic := '0';
    signal p_len, p_start : unsigned(AW downto 0) := (others => '0');
    signal p_pay    : std_logic_vector(35 downto 0) := (others => '0');
    signal q_ent    : t_ent := (others => '0');

    -- per line
    signal row_wave, row_tick, row_st, row_by : std_logic := '0';
    signal on_pos, on_zero, on_neg, seg_hi, seg_lo : std_logic := '0';
    signal lab_row  : std_logic := '0';                      -- the line crosses the labels of its band
    signal wsel     : natural range 0 to 7 := 7;             -- the count that belongs to this line (7: none)
    signal wlev_3   : unsigned(3 downto 0) := (others => '0');
    signal frow     : natural range 0 to 7 := 0;             -- font row there

    -- label cursor
    signal idx      : unsigned(7 downto 0) := (others => '0');
    signal ent      : t_ent := (others => '0');              -- the label the cursor waits for
    signal ent_q    : t_ent := (others => '0');              -- read from the list: the one after it
    signal ld       : std_logic_vector(1 downto 0) := "00";
    signal act_1, act_2, act_3 : std_logic := '0';
    signal cpx_1, cpx_2 : natural range 0 to CHW - 1 := 0;
    signal ck_1, lck_1 : natural range 0 to 7 := 0;
    signal pay_1    : std_logic_vector(31 downto 0) := (others => '0');
    signal char_2   : t_char := 0;
    signal g_3      : std_logic_vector(4 downto 0) := (others => '0');
    signal gcol_3   : natural range 0 to 7 := 0;

    -- pixel pipeline
    signal trg_1, trg_2, trg_3 : std_logic := '0';
    signal vis_1, vis_2, vis_3 : std_logic := '0';
    signal wave_3, tick_3, tred_3, data_3, sep_3, chg_3 : std_logic := '0';
    signal stcol_3  : t_rgb := (others => '0');
    signal st_prev  : std_logic_vector(4 downto 0) := (others => '0');
    signal data_prev : std_logic := '0';
begin
    assert H_ACT <= 2**AW report "vga_scope: the copies are narrower than the screen" severity failure;
    assert 2**RW >= H_ACT + GUARD + 64 report "vga_scope: the recording is shorter than a window" severity failure;
    assert sc_body_h(SCALE) < 256 report "vga_scope: too tall" severity failure;

    -- =================================================================================
    -- capture (clk)
    -- =================================================================================
    process (clk)
        variable lv  : unsigned(1 downto 0);
        variable mn, mx : unsigned(1 downto 0);
        variable col_end : boolean;
        variable push, pop, drop, have : boolean;
        variable f_n  : unsigned(FA downto 0);
        variable head, lag : unsigned(RW - 1 downto 0);
        variable x    : unsigned(31 downto 0);
        variable h    : std_logic_vector(0 to NC - 1);
        variable c    : t_cnt;
    begin
        if rising_edge(clk) then
            r0 <= rx_i; r1 <= r0; n0 <= rxn_i; n1 <= n0;
            a0 <= req; a1 <= a0;
            ring_we <= '0'; snap_we <= '0'; acc_we <= '0'; lvl_we <= '0';
            done_acc <= '0';
            x := rnd;                               -- (xorshift: a fresh word every clock)
            x := x xor shift_left(x, 13);
            x := x xor shift_right(x, 17);
            x := x xor shift_left(x, 5);
            rnd <= x;

            if a1 = '0' then frozen <= '0'; end if;

            if n1 = '0' then lv := "10"; elsif r1 = '0' then lv := "00"; else lv := "01"; end if;

            -- a column: the levels seen (the last of the column before included, so that an
            -- edge between two columns still draws as one), and what happened in it
            mn := lmin; mx := lmax;
            if lv < mn then mn := lv; end if;
            if lv > mx then mx := lv; end if;
            col_end := ccnt = COL_CLKS - 1;
            if col_end then
                ccnt <= 0;
                ring_wd <= ((tick and tick_red) or c_tred) & (tick or c_tick) & c_nd & c_val & (val_stb or c_bstb) & in_data & state
                           & std_logic_vector(mx) & std_logic_vector(mn);
                if val_stb = '1' then ring_wd(46 downto 11) <= nd & val; end if;
                ring_wa <= widx;
                ring_we <= '1';
                widx <= widx + 1;
                lmin <= lv; lmax <= lv;
                c_bstb <= '0'; c_tick <= '0'; c_tred <= '0';
            else
                ccnt <= ccnt + 1;
                lmin <= mn; lmax <= mx;
                if val_stb = '1' then c_bstb <= '1'; c_val <= val; c_nd <= nd; end if;
                if tick = '1' then c_tick <= '1'; c_tred <= tick_red; end if;
            end if;

            -- a trigger: its column joins the queue (after power-up, once half a screen is there)
            push := col_end and (trig = '1' or c_trig = '1') and armed = '1';
            if col_end then
                c_trig <= '0';
                if armed = '0' then
                    if fillc = HALF then armed <= '1'; else fillc <= fillc + 1; end if;
                end if;
            elsif trig = '1' then
                c_trig <= '1';
            end if;

            -- the oldest one waiting: how far back its window starts. Looked at every clock, so
            -- that it is given up before the recording comes round to it (and lag wraps)
            f_n  := f_wp - f_rp;
            have := f_n /= 0;
            head := fifo(to_integer(f_rp(FA - 1 downto 0)));
            lag  := widx - head + to_unsigned(HALF, RW);
            drop := have and lag >= DROP_AT;
            pop  := drop;

            va <= '0';
            case eng is
                when E_IDLE =>
                    if a1 = '1' and frozen = '0' then
                        -- the display asks. The newest complete copy becomes the one on screen
                        -- (the display takes it exactly when it is told it is new), and the
                        -- counts are gone over once: their colour steps, and the fading
                        s_new  <= snap_new;
                        s_miss <= miss;
                        miss   <= '0';
                        if fade_r /= "000" then s_fade <= '1'; else s_fade <= '0'; end if;
                        if snap_new = '1' then
                            s_buf <= back; s_can <= can_b;
                            front <= back; back <= front;
                            snap_new <= '0';
                        else
                            s_buf <= front;
                        end if;
                        if fade_r /= "000" or clr_pend = '1' then
                            e_frame <= '1';
                            e_clr   <= clr_pend;
                            e_dec   <= DEC(to_integer(unsigned(fade_r)));
                            e_ref   <= ref;
                            e_x     <= (others => '0');
                            clr_pend <= '0';
                            eng     <= E_RUN;
                        else
                            frozen <= '1';
                        end if;
                    elsif have and not drop and lag >= H_ACT + 2 then
                        -- a window is complete: read it back
                        pop     := true;
                        e_frame <= '0';
                        if fade_r /= "000" then e_acc <= '1'; else e_acc <= '0'; end if;
                        e_x     <= (others => '0');
                        e_ra    <= head - to_unsigned(HALF, RW);
                        can_b   <= mode_can;
                        eng     <= E_RUN;
                    end if;

                when E_RUN =>
                    ring_ra <= e_ra;
                    acc_ra  <= e_x;
                    va <= '1'; xa <= e_x;
                    e_ra <= e_ra + 1;
                    e_x  <= e_x + 1;
                    if e_x = H_ACT - 1 then eng <= E_END; end if;

                when E_END =>                       -- the last columns are still on their way
                    if va = '0' and vq = '0' and vr = '0' then
                        if e_frame = '1' then
                            if e_clr = '1' then ref <= (others => '0'); else ref <= faded(ref, e_dec); end if;
                            frozen <= '1';
                        else
                            if e_acc = '1' then ref <= add_hit(ref, rnd(31 downto 12)); end if;
                            snap_new <= '1';
                            done_acc <= '1';
                        end if;
                        eng <= E_IDLE;
                    end if;
            end case;

            -- another setting, or told to: the counts start again at the next frame (after the
            -- case above, so that a frame that starts in this very clock does not swallow it)
            if fade /= fade_r then
                fade_r   <= fade;
                clr_pend <= '1';
            end if;
            if clear = '1' then clr_pend <= '1'; end if;

            if pop then f_rp <= f_rp + 1; end if;
            if push then
                if f_n = 2**FA then
                    drop := true;                   -- no room: this one is not shown
                else
                    fifo(to_integer(f_wp(FA - 1 downto 0))) <= widx;
                    f_wp <= f_wp + 1;
                end if;
            end if;
            if drop then miss <= '1'; end if;

            -- the memories answer two clocks after the address; one more to register the words
            vq <= va; xq <= xa;
            vr <= vq; xr <= xq;
            ring_r <= ring_q;
            acc_r  <= acc_q;
            if vr = '1' then
                mn := unsigned(ring_r(1 downto 0)); mx := unsigned(ring_r(3 downto 2));
                h := (0 => bool_sl(mx = 2),
                      1 => bool_sl(mn <= 1 and mx >= 1),
                      2 => bool_sl(mn = 0),
                      3 => bool_sl(mx = 2 and mn <= 1),
                      4 => bool_sl(mn = 0 and mx >= 1),
                      5 => ring_r(47));
                if e_frame = '0' then
                    snap_we <= '1';
                    snap_wa <= back & xr;
                    snap_wd <= ring_r;
                    acc_we  <= e_acc;
                    for i in 0 to NC - 1 loop
                        c := unsigned(acc_r(12 * i + 11 downto 12 * i));
                        if h(i) = '1' then c := add_hit(c, rnd(19 + 2 * i downto 2 * i)); end if;
                        acc_wd(12 * i + 11 downto 12 * i) <= std_logic_vector(c);
                    end loop;
                else
                    acc_we <= '1';
                    lvl_we <= '1';
                    for i in 0 to NC - 1 loop
                        c := unsigned(acc_r(12 * i + 11 downto 12 * i));
                        if e_clr = '1' then
                            acc_wd(12 * i + 11 downto 12 * i) <= (others => '0');
                            lvl_wd(4 * i + 3 downto 4 * i)    <= (others => '0');
                        else
                            acc_wd(12 * i + 11 downto 12 * i) <= std_logic_vector(faded(c, e_dec));
                            lvl_wd(4 * i + 3 downto 4 * i)    <= std_logic_vector(step(c, e_ref));
                        end if;
                    end loop;
                end if;
                acc_wa <= xr;
                lvl_wa <= xr;
            end if;
        end if;
    end process;

    process (clk)
    begin
        if rising_edge(clk) then
            if ring_we = '1' then ring(to_integer(ring_wa)) <= ring_wd; end if;
            ring_q <= ring(to_integer(ring_ra));
            if snap_we = '1' then snap(to_integer(snap_wa)) <= snap_wd; end if;
            if acc_we = '1' then acc(to_integer(acc_wa)) <= acc_wd; end if;
            acc_q <= acc(to_integer(acc_ra));
            if lvl_we = '1' then lvl(to_integer(lvl_wa)) <= lvl_wd; end if;
        end if;
    end process;

    -- =================================================================================
    -- display (pclk)
    -- =================================================================================
    process (pclk)
    begin
        if rising_edge(pclk) then
            q1 <= snap(to_integer(unsigned'(d_buf & saddr)));
            q2 <= q1;
            l1 <= lvl(to_integer(saddr));
            l2 <= l1;
        end if;
    end process;


    process (pclk)
        variable w      : t_word;
        variable len    : unsigned(AW downto 0);
        variable close_st : boolean;
        variable st_idx : natural range 0 to 63;
        variable y      : natural range 0 to 255;
        variable hit    : boolean;
        variable n      : unsigned(7 downto 0);
        variable txt    : natural range 0 to 255;
        variable ra     : unsigned(6 downto 0);
        variable p      : t_rgb;
        variable o      : std_logic;
        variable mn, mx : unsigned(1 downto 0);
    begin
        if rising_edge(pclk) then
            p_go <= '0';
            q_go <= '0';

            -- ---- take over a finished capture, in the vertical blanking ----------------
            y0 <= frozen; y1 <= y0;
            scan_go <= '0';
            if frame_start = '1' then
                req <= '1';
            elsif req = '1' and y1 = '1' then
                req <= '0';                         -- (s_* hold still while the request is up)
                d_fade <= s_fade;
                if s_miss = '1' then miss_cnt <= 31; elsif miss_cnt /= 0 then miss_cnt <= miss_cnt - 1; end if;
                if s_new = '1' then
                    d_buf   <= s_buf;
                    d_can   <= s_can;
                    d_valid <= '1';
                    scan_go <= '1';
                end if;
            end if;

            -- ---- read address: along the line, or along the whole capture for the scan ---
            if scan_go = '1' then
                saddr    <= (others => '0');
                scan_run <= '1';
                scan_x   <= (others => '0');
                n_st     <= (others => '0');
                n_by     <= (others => '0');
                by_open  <= '0';
            elsif scan_run = '1' then
                saddr  <= saddr + 1;
                scan_x <= scan_x + 1;
                if scan_x = H_ACT then scan_run <= '0'; end if;     -- one step past the end closes the last run
            elsif eol = '1' then
                saddr <= (others => '0');
            else
                saddr <= saddr + 1;
            end if;
            sv_1 <= scan_run; sx_1 <= scan_x;
            sv_2 <= sv_1;     sx_2 <= sx_1;

            -- ---- the scan: runs of equal state and the bytes, the wide ones into the lists -
            if sv_2 = '1' then
                w := q2;
                -- states
                close_st := false;
                if sx_2 = 0 then
                    cur_st   <= w(8 downto 4);
                    st_start <= (others => '0');
                elsif sx_2 = H_ACT or w(8 downto 4) /= cur_st then
                    close_st := true;
                    cur_st   <= w(8 downto 4);
                    st_start <= sx_2;
                end if;
                if close_st then
                    len    := sx_2 - st_start;
                    st_idx := to_integer(unsigned(std_logic_vector'(d_can & cur_st)));
                    if len >= ST_MIN and COL_ROM(st_idx) /= x"000" and n_st /= 127 then
                        lst_st(to_integer(n_st(6 downto 0))) <=
                            std_logic_vector(resize(st_start + shift_right(len - ST_TXT + 1, 1), 11)) & x"0000000" & "000" & cur_st;
                        n_st <= n_st + 1;
                    end if;
                end if;
                -- bytes: a box runs from the start of the data, or the byte before, to the
                -- column in which the byte completes
                if sx_2 /= H_ACT then
                    if w(10) = '1' and by_open = '1' then
                        -- (the label is worked out over the next two clocks, see below)
                        p_go    <= '1';
                        p_len   <= sx_2 - by_start + 1;
                        p_start <= by_start;
                        p_pay   <= w(46 downto 11);
                        by_start <= sx_2 + 1;
                        by_open  <= w(9);
                    elsif w(9) = '1' and by_open = '0' then
                        by_open  <= '1';
                        by_start <= sx_2;
                    elsif w(9) = '0' then
                        by_open <= '0';
                    end if;
                end if;
            end if;

            -- a box that just closed: does its text fit, and where does it start
            if p_go = '1' then
                txt := CHW * to_integer(unsigned(p_pay(35 downto 32)));
                if p_len >= txt + 2 then q_go <= '1'; end if;
                q_ent <= std_logic_vector(resize(p_start + shift_right(p_len - txt, 1), 11)) & p_pay;
            end if;
            if q_go = '1' and n_by /= 127 then
                lst_by(to_integer(n_by(6 downto 0))) <= q_ent;
                n_by <= n_by + 1;
            end if;

            -- ---- what this line is ---------------------------------------------------------
            y := to_integer(ly);
            row_wave <= '0'; row_tick <= '0'; row_st <= '0'; row_by <= '0';
            on_pos <= '0'; on_zero <= '0'; on_neg <= '0'; seg_hi <= '0'; seg_lo <= '0';
            lab_row <= '0';
            wsel <= 7;
            if line_on = '1' then
                if y < WH then
                    row_wave <= '1';
                    -- the count for this line: a level's own lines, or the edge between two
                    if    y >= Y_POS and y < Y_POS + TH then wsel <= 0;
                    elsif y >= Y_ZERO and y < Y_ZERO + TH then wsel <= 1;
                    elsif y >= Y_NEG and y < Y_NEG + TH then wsel <= 2;
                    elsif y >= Y_POS and y < Y_ZERO then wsel <= 3;
                    elsif y >= Y_ZERO and y < Y_NEG then wsel <= 4;
                    end if;
                    if y >= Y_POS and y < Y_POS + TH then on_pos <= '1'; end if;
                    if y >= Y_ZERO and y < Y_ZERO + TH then on_zero <= '1'; end if;
                    if y >= Y_NEG and y < Y_NEG + TH then on_neg <= '1'; end if;
                    if y >= Y_POS and y < Y_ZERO + TH then seg_hi <= '1'; end if;
                    if y >= Y_ZERO and y < Y_NEG + TH then seg_lo <= '1'; end if;
                elsif y < Y_TICK + TKH then
                    row_tick <= '1';
                    wsel <= 5;
                elsif y >= Y_ST and y < Y_ST + SC_BH then
                    row_st <= '1';
                elsif y >= Y_BY and y < Y_BY + SC_BH then
                    row_by <= '1';
                end if;
                -- labels sit two lines into their band
                if y >= Y_ST + 2 and y < Y_ST + 2 + 7 * LS then
                    lab_row <= '1'; frow <= (y - (Y_ST + 2)) / LS;
                elsif y >= Y_BY + 2 and y < Y_BY + 2 + 7 * LS then
                    lab_row <= '1'; frow <= (y - (Y_BY + 2)) / LS;
                end if;
            end if;

            -- ---- label cursor: the next label of this band starts when hc reaches it ------
            if row_st = '1' then n := n_st; else n := n_by; end if;
            hit := lab_row = '1' and d_valid = '1' and act_1 = '0' and ld = "00" and idx < n and hc(10 downto 0) = unsigned(ent(46 downto 36))
                   and hc < H_ACT;
            -- The list is read a label ahead (ent_q), so that the cursor has its next label in
            -- the clock after one ends; labels can be two pixels apart.
            if ld(0) = '1' then ra := idx(6 downto 0); else ra := idx(6 downto 0) + 1; end if;
            if row_st = '1' then ent_q <= lst_st(to_integer(ra)); else ent_q <= lst_by(to_integer(ra)); end if;
            ld <= ld(0) & '0';
            if ld(1) = '1' then ent <= ent_q; end if;
            if hc = H_ACT + 20 then
                idx   <= (others => '0');           -- the next line starts with the first label again
                act_1 <= '0';
                ld    <= "01";
            elsif hit then
                act_1 <= '1'; cpx_1 <= 0; ck_1 <= 0; pay_1 <= ent(31 downto 0);
                if row_st = '1' then lck_1 <= 2; else lck_1 <= (to_integer(unsigned(ent(35 downto 32))) - 1) mod 8; end if;
            elsif act_1 = '1' then
                if ck_1 = lck_1 and cpx_1 = 5 * LS - 1 then
                    -- the last dot of the last character: free for a label that starts right after
                    act_1 <= '0';
                    idx   <= idx + 1;
                    ent   <= ent_q;
                elsif (row_st = '1' and cpx_1 = CHW_ST - 1) or cpx_1 = CHW - 1 then
                    cpx_1 <= 0;
                    ck_1  <= (ck_1 + 1) mod 8;
                    if row_st = '0' then pay_1 <= pay_1(27 downto 0) & "0000"; end if;   -- the next digit
                else
                    cpx_1 <= cpx_1 + 1;
                end if;
            elsif lab_row = '1' and ld = "00" and idx < n and hc < H_ACT and hc(10 downto 0) > unsigned(ent(46 downto 36)) then
                idx <= idx + 1;                     -- behind us (cannot happen with the lists as built): skip,
                ld  <= "01";                        -- and read the list afresh
            end if;
            -- the character, its row of dots, the dot
            if row_st = '1' then
                char_2 <= NAME_ROM(to_integer(unsigned(std_logic_vector'(d_can & pay_1(4 downto 0)))) * 4 + ck_1 mod 4);
            else
                char_2 <= to_integer(unsigned(pay_1(31 downto 28)));
            end if;
            act_2 <= act_1; cpx_2 <= cpx_1;
            if frow < 7 then g_3 <= FONT(char_2)(frow); else g_3 <= (others => '0'); end if;
            act_3 <= act_2; gcol_3 <= cpx_2 / LS;
            if act_3 = '1' and gcol_3 < 5 and g_3(4 - gcol_3) = '1' then lab <= '1'; else lab <= '0'; end if;

            -- ---- pixel pipeline (the ring is read in stages 1 and 2) -------------------------
            if hc = HALF then trg_1 <= '1'; else trg_1 <= '0'; end if;
            if hc < H_ACT and line_on = '1' and d_valid = '1' then vis_1 <= '1'; else vis_1 <= '0'; end if;
            trg_2 <= trg_1; vis_2 <= vis_1;

            -- stage 3: what the column holds, for the row this line is in
            w  := q2;
            mn := unsigned(w(1 downto 0)); mx := unsigned(w(3 downto 2));
            wave_3 <= '0';
            if (on_pos = '1' and mx = 2) or (on_zero = '1' and mn <= 1 and mx >= 1) or (on_neg = '1' and mn = 0)
               or (seg_hi = '1' and mx = 2 and mn <= 1) or (seg_lo = '1' and mn = 0 and mx >= 1) then
                wave_3 <= '1';
            end if;
            if d_fade = '1' and wsel < NC then
                wlev_3 <= unsigned(l2(4 * wsel + 3 downto 4 * wsel));
            else
                wlev_3 <= (others => '0');
            end if;
            tick_3  <= w(47);
            tred_3  <= w(48);
            stcol_3 <= COL_ROM(to_integer(unsigned(std_logic_vector'(d_can & w(8 downto 4)))));
            data_3  <= w(9) or w(10);
            -- box edges: where a byte completes and where the data starts; band edges: where the state changes
            if w(10) = '1' or (w(9) = '1' and data_prev = '0') then sep_3 <= '1'; else sep_3 <= '0'; end if;
            if w(8 downto 4) /= st_prev then chg_3 <= '1'; else chg_3 <= '0'; end if;
            if vis_2 = '1' then
                st_prev   <= w(8 downto 4);
                data_prev <= w(9);
            else
                st_prev   <= (others => '0');
                data_prev <= '0';
            end if;
            trg_3 <= trg_2; vis_3 <= vis_2;

            -- stage 4: the colour. With the counts shown, the last trigger is drawn over them
            p := (others => '0');
            o := '0';
            if vis_3 = '1' then
                if row_wave = '1' then
                    o := '1';
                    if wave_3 = '1' then
                        if d_fade = '1' then p := RGB_LAST; else p := RGB_WAVE; end if;
                    elsif wlev_3 /= 0 then p := RAMP(to_integer(wlev_3));
                    elsif trg_3 = '1' then
                        if miss_cnt /= 0 then p := RGB_MISS; else p := RGB_TRIG; end if;
                    end if;
                elsif row_tick = '1' then
                    o := '1';
                    if tick_3 = '1' and tred_3 = '1' then p := RGB_STUF;
                    elsif tick_3 = '1' then
                        if d_fade = '1' then p := RGB_LAST; else p := RGB_TICK; end if;
                    elsif wlev_3 /= 0 then p := RAMP(to_integer(wlev_3));
                    elsif trg_3 = '1' then
                        if miss_cnt /= 0 then p := RGB_MISS; else p := RGB_TRIG; end if;
                    end if;
                elsif row_st = '1' then
                    o := '1';
                    if chg_3 = '0' then p := stcol_3; end if;
                elsif row_by = '1' then
                    o := '1';
                    if sep_3 = '1' then p := RGB_SEP;
                    elsif data_3 = '1' then p := RGB_BYTE;
                    end if;
                end if;
            end if;
            rgb  <= p;
            on_o <= o;
        end if;
    end process;
end architecture rtl;
