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
-- Capture (clk). Every COL_CLKS clocks one word goes into a ring of 2048:
-- lowest and highest line level of the column, decoder state, in-data flag,
-- a byte if one completed, bit tick. Once half a screen has been recorded
-- every trigger makes its column the middle of the view, and the capture is
-- finished when the half after the last trigger is recorded. There are four
-- rings: the one on screen, the last finished capture, the one recording, and
-- the one that records next; that last one is written along with the
-- recording one, so that it already holds the time before its first trigger.
-- So no trigger is missed, and what is shown is the last trigger whose
-- second half was complete when the picture was drawn.
--
-- Display (pclk). At the start of the vertical blanking it asks the capture
-- side for its last finished capture; that side answers with the ring and
-- where the trigger is in it, and from then on leaves that ring alone. If
-- it is a new one, the ring is read through once to find the
-- runs of equal state and the bytes; the ones wide enough for a label go
-- into two short lists (start pixel, what to print), centred. While drawing,
-- a cursor steps through the list of the band the line is in.
--
-- rgb / on / lab are valid four clocks after hc, as vga_status expects.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.vga_pkg.all;
use work.oled_font_pkg.all;

entity vga_scope is
    generic (
        H_ACT    : positive := 1920;          -- visible pixels per line
        SCALE    : positive := 4;             -- the mode's font scale (sets the row heights)
        COL_CLKS : positive := 3              -- clocks per pixel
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

    -- ---- the rings: [1:0] lowest level, [3:2] highest (0 negative, 1 idle, 2 positive),
    --      [8:4] state, [9] in data, [10] value complete, [42:11] the value, [46:43] its digits,
    --      [47] tick, [48] red tick
    subtype t_word is std_logic_vector(48 downto 0);
    type t_ram is array (0 to 2**(AW + 2) - 1) of t_word;
    signal ram : t_ram := (others => (others => '0'));

    -- capture side
    signal r0, r1, n0, n1 : std_logic := '1';
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of r0, r1, n0, n1 : signal is "TRUE";
    signal ccnt     : natural range 0 to COL_CLKS - 1 := 0;
    signal lmin, lmax, llast : unsigned(1 downto 0) := "01";
    signal c_bstb, c_tick, c_tred, c_trig : std_logic := '0';
    signal c_val    : std_logic_vector(31 downto 0) := (others => '0');
    signal c_nd     : std_logic_vector(3 downto 0) := (others => '0');
    type t_cap is (FILL, ARMED, POST);
    signal cap      : t_cap := FILL;
    signal widx     : unsigned(AW - 1 downto 0) := (others => '0');
    signal cur      : unsigned(1 downto 0) := "00";          -- the ring that records
    signal nxt      : unsigned(1 downto 0) := "01";          -- the one that takes over (written too)
    signal dup      : std_logic := '0';
    signal dup_ring : unsigned(1 downto 0) := "01";          -- nxt as it was when the column ended
    signal fillc    : natural range 0 to H_ACT := 0;
    signal we       : std_logic := '0';
    signal wa       : unsigned(AW + 1 downto 0) := (others => '0');
    signal wd       : t_word := (others => '0');
    signal h_base   : unsigned(AW - 1 downto 0) := (others => '0');
    -- the last finished capture
    signal lat      : unsigned(1 downto 0) := "00";
    signal lat_base : unsigned(AW - 1 downto 0) := (others => '0');
    signal lat_can, lat_v : std_logic := '0';
    signal lat_new  : std_logic := '0';                      -- the display has not been given it yet
    -- what the display was given (held while it reads it), and the ring it shows
    signal s_buf    : unsigned(1 downto 0) := "00";
    signal s_base   : unsigned(AW - 1 downto 0) := (others => '0');
    signal s_can    : std_logic := '0';
    signal s_new    : std_logic := '0';
    signal disp     : unsigned(1 downto 0) := "00";
    signal disp_v   : std_logic := '0';
    signal frozen   : std_logic := '0';
    signal a0, a1   : std_logic := '0';
    attribute ASYNC_REG of a0, a1 : signal is "TRUE";

    -- a ring that is none of three
    function other(a, b, c : unsigned(1 downto 0)) return unsigned is
    begin
        for i in 0 to 3 loop
            if i /= to_integer(a) and i /= to_integer(b) and i /= to_integer(c) then return to_unsigned(i, 2); end if;
        end loop;
        return "00";
    end function;

    -- display side
    signal y0, y1   : std_logic := '0';
    attribute ASYNC_REG of y0, y1 : signal is "TRUE";
    signal req      : std_logic := '0';
    signal d_base   : unsigned(AW - 1 downto 0) := (others => '0');
    signal d_buf    : unsigned(1 downto 0) := "00";
    signal d_can    : std_logic := '0';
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
    assert COL_CLKS >= 2 report "vga_scope: a column must be two clocks or more (it is written twice)" severity failure;
    assert H_ACT <= 2**AW report "vga_scope: the rings are narrower than the screen" severity failure;
    assert sc_body_h(SCALE) < 256 report "vga_scope: too tall" severity failure;

    -- =================================================================================
    -- capture (clk)
    -- =================================================================================
    process (clk)
        variable lv  : unsigned(1 downto 0);
        variable mn, mx : unsigned(1 downto 0);
        variable col_end : boolean;
        variable v_disp  : unsigned(1 downto 0);
        variable v_dv    : std_logic;
        variable hit     : boolean;
    begin
        if rising_edge(clk) then
            r0 <= rx_i; r1 <= r0; n0 <= rxn_i; n1 <= n0;
            a0 <= req; a1 <= a0;

            -- the display asks: give it the last finished capture, and keep off that ring.
            -- It is told whether it has had this one before (lat_new), and takes it exactly
            -- when it has not: so the ring kept free here is always the one it shows. (A
            -- capture count compared on the display side is not enough: it comes round, and
            -- then the display stays on a ring that is no longer kept free.)
            v_disp := disp; v_dv := disp_v;
            if a1 = '1' and frozen = '0' then
                s_buf <= lat; s_base <= lat_base; s_can <= lat_can; s_new <= lat_new;
                lat_new <= '0';                     -- (a capture that finishes in this clock sets it again below)
                if lat_v = '1' then v_disp := lat; v_dv := '1'; end if;
                frozen <= '1';
            elsif a1 = '0' then
                frozen <= '0';
            end if;
            disp <= v_disp; disp_v <= v_dv;

            if n1 = '0' then lv := "10"; elsif r1 = '0' then lv := "00"; else lv := "01"; end if;

            -- a column: the levels seen (the last of the column before included, so that an
            -- edge between two columns still draws as one), and what happened in it. It is
            -- written twice: into the ring that records, and into the one that takes over
            -- when a capture is finished, which so has the time before its first trigger too
            mn := lmin; mx := lmax;
            if lv < mn then mn := lv; end if;
            if lv > mx then mx := lv; end if;
            col_end := ccnt = COL_CLKS - 1;
            we  <= '0';
            dup <= '0';
            if dup = '1' then
                -- (dup_ring, not nxt: the column in which a capture finishes belongs in the
                -- ring that takes over, and nxt has moved on by now)
                we <= '1';
                wa <= dup_ring & wa(AW - 1 downto 0);
            end if;
            if col_end then
                ccnt <= 0;
                wd <= ((tick and tick_red) or c_tred) & (tick or c_tick) & c_nd & c_val & (val_stb or c_bstb) & in_data & state
                      & std_logic_vector(mx) & std_logic_vector(mn);
                if val_stb = '1' then wd(46 downto 11) <= nd & val; end if;
                wa   <= cur & widx;
                we   <= '1';
                dup  <= '1';
                dup_ring <= nxt;
                widx <= widx + 1;
                lmin <= lv; lmax <= lv;
                c_bstb <= '0'; c_tick <= '0'; c_tred <= '0';
            else
                ccnt <= ccnt + 1;
                lmin <= mn; lmax <= mx;
                if val_stb = '1' then c_bstb <= '1'; c_val <= val; c_nd <= nd; end if;
                if tick = '1' then c_tick <= '1'; c_tred <= tick_red; end if;
            end if;

            -- triggers: each one makes its column the middle of the view. The capture is
            -- finished when the half after the last trigger is in; another trigger before
            -- that just moves the middle
            hit := col_end and (trig = '1' or c_trig = '1');
            if col_end then
                c_trig <= '0';
            elsif trig = '1' then
                c_trig <= '1';
            end if;
            case cap is
                when FILL =>                        -- after power-up: half a screen before a trigger counts
                    c_trig <= '0';
                    if col_end then
                        if fillc = HALF then cap <= ARMED; else fillc <= fillc + 1; end if;
                    end if;
                when ARMED | POST =>
                    if hit then
                        h_base <= widx - to_unsigned(HALF, AW);
                        fillc  <= 0;
                        cap    <= POST;
                    elsif cap = POST and col_end then
                        if fillc = H_ACT - HALF + 1 then
                            -- finished: this ring is the last capture now, the other one records,
                            -- and a ring that is neither of them nor on screen comes next
                            lat      <= cur;
                            lat_base <= h_base;
                            lat_can  <= mode_can;
                            lat_new  <= '1';
                            lat_v    <= '1';
                            cur      <= nxt;
                            if v_dv = '1' then nxt <= other(cur, nxt, v_disp); else nxt <= other(cur, nxt, cur); end if;
                            cap      <= ARMED;
                        else
                            fillc <= fillc + 1;
                        end if;
                    end if;
            end case;
        end if;
    end process;

    process (clk)
    begin
        if rising_edge(clk) then
            if we = '1' then
                ram(to_integer(wa)) <= wd;
            end if;
        end if;
    end process;

    -- =================================================================================
    -- display (pclk)
    -- =================================================================================
    process (pclk)
    begin
        if rising_edge(pclk) then
            q1 <= ram(to_integer(d_buf & saddr));
            q2 <= q1;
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
                if s_new = '1' then
                    d_base  <= s_base;
                    d_buf   <= s_buf;
                    d_can   <= s_can;
                    d_valid <= '1';
                    scan_go <= '1';
                end if;
            end if;

            -- ---- read address: along the line, or along the whole capture for the scan ---
            if scan_go = '1' then
                saddr    <= d_base;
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
                saddr <= d_base;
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
            if line_on = '1' then
                if y < WH then
                    row_wave <= '1';
                    if y >= Y_POS and y < Y_POS + TH then on_pos <= '1'; end if;
                    if y >= Y_ZERO and y < Y_ZERO + TH then on_zero <= '1'; end if;
                    if y >= Y_NEG and y < Y_NEG + TH then on_neg <= '1'; end if;
                    if y >= Y_POS and y < Y_ZERO + TH then seg_hi <= '1'; end if;
                    if y >= Y_ZERO and y < Y_NEG + TH then seg_lo <= '1'; end if;
                elsif y < Y_TICK + TKH then
                    row_tick <= '1';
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

            -- stage 4: the colour
            p := (others => '0');
            o := '0';
            if vis_3 = '1' then
                if row_wave = '1' then
                    o := '1';
                    if wave_3 = '1' then p := RGB_WAVE;
                    elsif trg_3 = '1' then p := RGB_TRIG;
                    end if;
                elsif row_tick = '1' then
                    o := '1';
                    if tick_3 = '1' and tred_3 = '1' then p := RGB_STUF;
                    elsif tick_3 = '1' then p := RGB_TICK;
                    elsif trg_3 = '1' then p := RGB_TRIG;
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
