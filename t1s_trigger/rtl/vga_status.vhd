-- VGA status screen: the per-second event counts of the OLED as text, and
-- four graphs that scroll right to left.
--
-- Scrolling is locked to the video frames: a new column every N frames, with
-- N = 1, 2, 3, 6, 12, 30 or 60, stepped by the faster / slower inputs. At
-- N = 1 the graphs move one pixel per frame, which is as smooth as the
-- monitor can show; the slower speeds step every N frames, never unevenly.
-- Changing the speed clears the graphs, because the old columns would be on
-- another time scale.
--
--   row 0     10BASE-T1S  PLCA  NODE 5  SQI+ 31  WORST 28     (or the CAN header)
--   row 1     EVENTS PER SECOND
--   row 2-5   BCN 12345    CMT 12345    SSD 12345    SFD 12345    the 14 counters of the
--             ...                                                 OLED, white when the
--                                                                 entry's switch is on
--   graphs    GOOD FRAMES/S  TOP=1000       good frames, scale picked to fit;   1 S PER MARK
--             ERRORS/S  TOP=100             any error (what TRIG3 shows), scale picked to fit
--             BUS LOAD  TOP=100%            share of the time the bus is busy
--             WORST SQI+  TOP=31            worst SQI+ of the column's 0.1 s (T1S), or
--             FRAME STARTS/S                frame starts on the scale of the first graph (CAN)
--   bus view  BUS AT THE LAST TRIGGER       waveform, decoder states and data bytes around
--                                           the last TRIG0 hit, and (sc_fade) how often the
--                                           line was where over all of them (vga_scope)
--
-- The text is a grid of 6 x 8 font-pixel cells, scaled by the mode's font
-- scale. The graphs share what is left of the screen equally; each starts
-- with one text row for its title (ROM rows 6..9), wherever that falls. What each cell shows comes from a ROM built at elaboration (one
-- picture for T1S, one for CAN): a fixed character, a digit of one of the
-- live values, or a character of a graph's scale label.
--
-- Graphs. One memory word per column holds the four counts of that column's
-- time. A filled column is drawn where count > threshold of the line; the
-- threshold steps down by full-scale/height per line, so no multiplier or
-- divider is needed. Scales are in events per second: the step per line is
-- looked up for the scale and the speed. The two rate graphs pick the
-- smallest full scale of 1-2-5 steps that holds the largest value on screen.
-- A dim vertical line marks whole seconds or minutes (the title says which).
--
-- Clock domains. Counting is done on clk (100 MHz). The pixel domain flips a
-- toggle at the start of the vertical blanking of every Nth frame; clk then
-- parks its counts (and the text values) in holding registers and starts a
-- new column; 64 pixel clocks later the pixel domain copies them.
--
-- Pixel pipeline: counters -> ROM / graph memory -> value select -> character
-- -> glyph row -> colour -> pad register, six clocks; the sync pulses are delayed to match.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.vga_pkg.all;
use work.oled_font_pkg.all;
use work.trig_screen_pkg.all;

entity vga_status is
    generic (
        MODE      : natural  := 2;              -- video mode, see vga_pkg
        CLK_HZ    : positive := 100_000_000;    -- clk frequency, for the bus load percentage
        DEF_SPEED : natural  := 0;              -- scroll speed at power-up: index into N = 1, 2, 3, 6, 12, 30, 60
        SC_RING_AW : positive := 12;            -- bus view: its recording is 2**SC_RING_AW columns (see vga_scope)
        FAST_TICK_LINES : natural := 0          -- simulation only: a column every so many lines instead
    );
    port (
        clk         : in  std_logic;
        sw          : in  std_logic_vector(15 downto 0);
        plca_synced : in  std_logic;
        mode_can    : in  std_logic;
        rates       : in  t_rates(0 to N_RATES - 1);      -- per-second counts, BCD (see trig_screen)
        sqi_last    : in  unsigned(4 downto 0);
        sqi_min     : in  unsigned(4 downto 0);
        sqi         : in  unsigned(4 downto 0);           -- SQI+ of a transmission ...
        sqi_valid   : in  std_logic;                      -- ... valid for one clock
        ev_good     : in  std_logic;                      -- a good frame
        ev_start    : in  std_logic;                      -- a frame start (drawn on CAN only)
        ev_err      : in  std_logic;                      -- any error
        activity    : in  std_logic;                      -- level: the bus is busy
        faster      : in  std_logic := '0';               -- one-clock pulses: scroll speed
        slower      : in  std_logic := '0';
        hold        : in  std_logic := '0';               -- level: stop taking columns
        -- bus view (see vga_scope): the line, what the decoder makes of it, the trigger
        sc_rx       : in  std_logic := '1';
        sc_rxn      : in  std_logic := '1';
        sc_state    : in  std_logic_vector(4 downto 0) := (others => '0');
        sc_in_data  : in  std_logic := '0';
        sc_byte     : in  std_logic_vector(7 downto 0) := (others => '0');
        sc_byte_stb : in  std_logic := '0';
        sc_in_fld   : in  std_logic := '0';                    -- a longer field (CAN identifier, CRC):
        sc_fld_val  : in  std_logic_vector(31 downto 0) := (others => '0');   -- hex digits from the left,
        sc_fld_nd   : in  std_logic_vector(3 downto 0) := (others => '0');    -- this many
        sc_fld_stb  : in  std_logic := '0';
        sc_tick     : in  std_logic := '0';
        sc_tick_red : in  std_logic := '0';
        sc_trig     : in  std_logic := '0';
        sc_fade     : in  std_logic_vector(2 downto 0) := "000";   -- 0: the last trigger only; 1..7: all of them, fading
        sc_clear    : in  std_logic := '0';                        -- pulse: start the picture of all of them again
        -- something else may take over the whole picture (the game in vga_rally)
        px_x        : out unsigned(11 downto 0);          -- the pixel being worked on ...
        px_y        : out unsigned(11 downto 0);
        px_frame    : out std_logic;                      -- ... and a pulse per frame, in the vertical blanking
        ovl_on      : in  std_logic := '0';               -- show ovl_rgb instead
        ovl_rgb     : in  std_logic_vector(11 downto 0) := (others => '0');   -- five clocks after px_x / px_y
        -- video
        pclk        : in  std_logic;
        vga_r, vga_g, vga_b : out std_logic_vector(3 downto 0) := (others => '0');
        vga_hs, vga_vs      : out std_logic := '0'
    );
end entity vga_status;

architecture rtl of vga_status is
    function imin(a, b : integer) return integer is
    begin
        if a < b then return a; else return b; end if;
    end function;
    function imax(a, b : integer) return integer is
    begin
        if a > b then return a; else return b; end if;
    end function;

    constant M      : t_vmode := VMODES(MODE);
    constant S      : natural := M.scale;
    constant CW     : natural := 6 * S;                  -- cell size in pixels
    constant CHP    : natural := 8 * S;
    constant H_ACT  : natural := M.h_act;
    constant V_ACT  : natural := M.v_act;
    constant H_TOT  : natural := M.h_act + M.h_fp + M.h_sync + M.h_bp;
    constant V_TOT  : natural := M.v_act + M.v_fp + M.v_sync + M.v_bp;
    constant TC     : natural := imin(H_ACT / CW, 128);  -- text columns
    constant TOP_ROWS : natural := 6;
    constant GY0    : natural := TOP_ROWS * CHP;         -- first line of the graphs
    constant SC_COL_CLKS : natural := 3;                 -- bus view: clocks per pixel
    constant SC_H   : natural := CHP + sc_body_h(S);     -- lines of the bus view, title row included
    constant GP     : natural := (V_ACT - GY0 - SC_H) / 4;   -- lines per graph, title row included
    constant GH     : natural := GP - CHP - 2 * S;       -- lines of the plot itself
    constant AW     : natural := 11;                     -- graph memory: 2048 columns

    -- ---- colours ---------------------------------------------------------------
    constant C_OFF    : natural := 0;
    constant C_GREY   : natural := 1;
    constant C_WHITE  : natural := 2;
    constant C_YELLOW : natural := 3;
    constant C_CYAN   : natural := 4;
    constant C_GREEN  : natural := 5;
    constant C_RED    : natural := 6;
    constant C_AMBER  : natural := 7;
    subtype t_rgb is std_logic_vector(11 downto 0);
    type t_palette is array (0 to 7) of t_rgb;
    constant PALETTE : t_palette := (x"000", x"777", x"FFF", x"FE0", x"0CF", x"0E0", x"F33", x"FB0");
    type t_gcol is array (0 to 3) of t_rgb;
    constant GCOL     : t_gcol := (x"0C0", x"E22", x"09D", x"DA0");
    constant GTITLE   : t_gcol := (PALETTE(C_GREEN), PALETTE(C_RED), PALETTE(C_CYAN), PALETTE(C_AMBER));
    constant RGB_GRID : t_rgb := x"444";
    constant RGB_PLOT : t_rgb := x"111";

    -- ---- scroll speeds -----------------------------------------------------------
    constant N_SPD : natural := 7;
    type t_nat_arr is array (natural range <>) of natural;
    constant NF : t_nat_arr(0 to 7) := (1, 2, 3, 6, 12, 30, 60, 60);     -- frames per column
    constant FPS : natural := M.fps;

    -- time between the vertical marks: the first of these that is a whole number of
    -- columns, at least 50
    constant MARK_S : t_nat_arr(0 to 8) := (1, 2, 5, 10, 20, 60, 120, 300, 600);
    function mark_sel(spd : natural) return natural is
    begin
        for i in MARK_S'range loop
            if (MARK_S(i) * FPS) mod NF(spd) = 0 and MARK_S(i) * FPS / NF(spd) >= 50 then return i; end if;
        end loop;
        return MARK_S'high;
    end function;
    function make_mark_cols return t_nat_arr is
        variable r : t_nat_arr(0 to 7);
    begin
        for i in r'range loop
            r(i) := MARK_S(mark_sel(i)) * FPS / NF(i);
        end loop;
        return r;
    end function;
    constant MARK_COLS : t_nat_arr(0 to 7) := make_mark_cols;

    -- ---- graph scales ----------------------------------------------------------
    -- index 0..12: full scales of the rate graphs, in events per second;
    -- 13: bus load (percent); 14: SQI+ (stored as SQI+ + 1, so 32 is the top)
    constant N_SC : natural := 13;
    constant FS : t_nat_arr(0 to 15) := (10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000,
                                         50000, 100000, 100, 32, 1);
    -- the same in counts per column at a speed: what the memory holds
    function fs_cols(spd, i : natural) return real is
    begin
        if i < N_SC then
            return real(FS(i)) * real(NF(spd)) / real(FPS);
        else
            return real(FS(i));
        end if;
    end function;
    type t_k_arr is array (0 to 127) of unsigned(39 downto 0);           -- index: speed * 16 + scale
    -- threshold step per line, full scale / height, with 20 fraction bits
    function make_k return t_k_arr is
        variable r : t_k_arr;
        variable v : real;
    begin
        for spd in 0 to 7 loop
            for i in 0 to 15 loop
                v := floor(fs_cols(spd, i) * 1048576.0 / real(GH));
                assert v < 2.0**31 report "vga_status: scale step too large" severity failure;
                r(spd * 16 + i) := to_unsigned(natural(v), 40);
            end loop;
        end loop;
        return r;
    end function;
    constant K : t_k_arr := make_k;
    function make_ktop return t_k_arr is
        variable r : t_k_arr;
    begin
        for i in r'range loop
            r(i) := resize(K(i)(30 downto 0) * to_unsigned(GH - 1, 12), 40);
        end loop;
        return r;
    end function;
    constant KTOP : t_k_arr := make_ktop;                -- threshold of the top line
    -- the largest count per column each rate scale holds
    type t_tsc is array (0 to N_SC - 1) of unsigned(19 downto 0);
    type t_tsc_tab is array (0 to 7) of t_tsc;
    function make_tsc return t_tsc_tab is
        variable r : t_tsc_tab;
    begin
        for spd in 0 to 7 loop
            for i in 0 to N_SC - 1 loop
                r(spd)(i) := to_unsigned(natural(floor(fs_cols(spd, i))), 20);
            end loop;
        end loop;
        return r;
    end function;
    constant TSC_TAB : t_tsc_tab := make_tsc;

    -- the mark spacing as text, right-aligned in six characters: "   1 S", " 1 MIN"
    type t_label6 is array (0 to 5) of t_char;
    type t_spd_labels is array (0 to 7) of t_label6;
    function make_spd_labels return t_spd_labels is
        variable r : t_spd_labels := (others => (others => ch(' ')));
        variable secs : natural;
        variable v : natural;
        variable p : integer;
    begin
        for i in r'range loop
            secs := MARK_S(mark_sel(i));
            if secs >= 60 then
                r(i)(3) := ch('M'); r(i)(4) := ch('I'); r(i)(5) := ch('N');
                v := secs / 60; p := 1;
            else
                r(i)(5) := ch('S');
                v := secs; p := 3;
            end if;
            while v > 0 and p >= 0 loop
                r(i)(p) := v mod 10;
                v := v / 10;
                p := p - 1;
            end loop;
        end loop;
        return r;
    end function;
    constant SPD_LABELS : t_spd_labels := make_spd_labels;

    -- the bus view's fade setting as text, left-aligned in seven characters: how long one hit stays
    constant FADE_FRAMES : t_nat_arr(0 to 7) := (0, 1, 4, 16, 64, 256, 1024, 0);
    type t_label7 is array (0 to 6) of t_char;
    type t_fade_labels is array (0 to 7) of t_label7;
    function make_fade_labels return t_fade_labels is
        variable r : t_fade_labels := (others => (others => ch(' ')));
        procedure txt(variable l : inout t_label7; str : in string) is
        begin
            for i in str'range loop
                if i - str'low <= 6 then l(i - str'low) := ch(str(i)); end if;
            end loop;
        end procedure;
        variable ms : natural;
        variable n  : natural;
    begin
        txt(r(0), "OFF");
        txt(r(1), "1 FRAME");
        txt(r(7), "NEVER");
        for i in 2 to 6 loop
            ms := FADE_FRAMES(i) * 1000 / FPS;
            n  := 0;
            if ms < 95 then                              -- 0.07 S
                r(i)(0) := 0; r(i)(1) := ch('.'); r(i)(2) := ((ms + 5) / 100) mod 10; r(i)(3) := ((ms + 5) / 10) mod 10;
                n := 4;
            elsif ms < 950 then                          -- 0.3 S
                r(i)(0) := 0; r(i)(1) := ch('.'); r(i)(2) := ((ms + 50) / 100) mod 10;
                n := 3;
            elsif ms < 9500 then                         -- 4 S
                r(i)(0) := ((ms + 500) / 1000) mod 10;
                n := 1;
            else                                         -- 17 S
                r(i)(0) := ((ms + 500) / 10000) mod 10; r(i)(1) := ((ms + 500) / 1000) mod 10;
                n := 2;
            end if;
            r(i)(n + 1) := ch('S');
        end loop;
        return r;
    end function;
    constant FADE_LABELS : t_fade_labels := make_fade_labels;

    -- scale labels: events per second, left-aligned in seven characters
    type t_label is array (0 to 6) of t_char;
    type t_labels is array (0 to 15) of t_label;
    function make_labels return t_labels is
        variable r   : t_labels := (others => (others => ch(' ')));
        variable v   : natural;
        variable n   : natural;
        variable d   : t_nat_arr(0 to 6);
    begin
        for i in 0 to N_SC - 1 loop
            v := FS(i);
            n := 0;
            while v > 0 loop
                d(n) := v mod 10;
                v := v / 10;
                n := n + 1;
            end loop;
            for j in 0 to n - 1 loop
                r(i)(j) := d(n - 1 - j);                 -- digits are font codes 0..9
            end loop;
        end loop;
        return r;
    end function;
    constant LABELS : t_labels := make_labels;

    -- ---- the text ROM ----------------------------------------------------------
    -- word: [5:0] character, [7:6] kind, [12:8] source, [15:13] digit, [18:16] colour,
    --       [22:19] entry (its switch dims the cell; 15: none)
    constant K_STATIC : natural := 0;
    constant K_DIGIT  : natural := 1;    -- digit [15:13] of live value [12:8], leading zeros blank
    constant K_ALT    : natural := 2;    -- character, or the one in [13:8] (grey) when PLCA is not in sync
    constant K_SCALE  : natural := 3;    -- character [15:13] of a label: [9:8] = 0, 1 the scale of that graph, 2 the mark spacing,
                                         -- 3 the bus view's fade setting
    constant SRC_ID   : natural := 14;   -- live values 0..13 are the rates
    constant SRC_SQIL : natural := 15;
    constant SRC_SQIM : natural := 16;
    constant NO_ENT   : natural := 15;
    subtype t_word is std_logic_vector(22 downto 0);
    type t_rom is array (0 to 4095) of t_word;           -- address: CAN & row(3:0) & column(6:0)

    function cell(chr, kind, src, dig, col, ent : natural) return t_word is
    begin
        return std_logic_vector(unsigned'(to_unsigned(ent, 4) & to_unsigned(col, 3) & to_unsigned(dig, 3)
                                          & to_unsigned(src, 5) & to_unsigned(kind, 2) & to_unsigned(chr, 6)));
    end function;

    procedure put(variable r : inout t_rom; base, row, col : in natural; str : in string;
                  color : in natural; ent : in natural := NO_ENT) is
    begin
        for i in str'range loop
            if row < 16 and col + (i - str'low) < 128 then
                r(base + row * 128 + col + (i - str'low)) := cell(ch(str(i)), K_STATIC, 0, 0, color, ent);
            end if;
        end loop;
    end procedure;

    -- n digits of a live value, most significant first
    procedure num(variable r : inout t_rom; base, row, col : in natural; src, n : in natural;
                  color : in natural; ent : in natural := NO_ENT) is
    begin
        for i in 0 to n - 1 loop
            if row < 16 and col + i < 128 then
                r(base + row * 128 + col + i) := cell(0, K_DIGIT, src, n - 1 - i, color, ent);
            end if;
        end loop;
    end procedure;

    type t_names is array (0 to N_RATES - 1) of string(1 to 3);
    -- the same names as on the OLED (trig_screen)
    constant T1S_NAMES : t_names := ("BCN", "CMT", "SSD", "SFD", "EOK", "EER", "JAB", "BRS", "CRC", "PRT",
                                     "ID ", "TRG", "ERR", "HB ");
    constant CAN_NAMES : t_names := ("SOF", "FDF", "BRS", "ACK", "EOK", "ESI", "NAK", "OVL", "CRC", "STF",
                                     "ID ", "TRG", "ERR", "EXT");

    function make_rom return t_rom is
        variable r     : t_rom := (others => cell(ch(' '), K_STATIC, 0, 0, C_OFF, NO_ENT));
        variable b     : natural;
        variable row   : natural;
        variable col   : natural;
        variable color : natural;
        constant PW    : natural := TC / 4;              -- columns per table entry
        constant PLCA  : string := "PLCA";
        constant CSMA  : string := "CSMA";
        variable a     : natural;
    begin
        for can in 0 to 1 loop
            b := can * 2048;
            if can = 0 then
                put(r, b, 0, 0, "10BASE-T1S", C_YELLOW);
                for i in 0 to 3 loop
                    a := ch(CSMA(i + 1));
                    r(b + 12 + i) := cell(ch(PLCA(i + 1)), K_ALT, a mod 32, a / 32, C_GREEN, NO_ENT);
                end loop;
                put(r, b, 0, 18, "NODE", C_GREY);   num(r, b, 0, 23, SRC_ID, 1, C_WHITE);
                put(r, b, 0, 26, "SQI+", C_GREY);   num(r, b, 0, 31, SRC_SQIL, 2, C_WHITE);
                put(r, b, 0, 35, "WORST", C_GREY);  num(r, b, 0, 41, SRC_SQIM, 2, C_WHITE);
            else
                put(r, b, 0, 0, "CAN / CAN FD", C_YELLOW);
                put(r, b, 0, 14, "1M/8M", C_GREEN);
                put(r, b, 0, 21, "ID MATCH", C_GREY); num(r, b, 0, 30, SRC_ID, 1, C_WHITE);
            end if;
            put(r, b, 1, 0, "EVENTS PER SECOND", C_GREY);

            for i in 0 to N_RATES - 1 loop
                row := 2 + i / 4;
                col := (i mod 4) * PW;
                if i = 11 or i = 12 then color := C_CYAN; else color := C_WHITE; end if;
                if can = 0 then
                    put(r, b, row, col, T1S_NAMES(i), color, i);
                else
                    put(r, b, row, col, CAN_NAMES(i), color, i);
                end if;
                if i = 10 then
                    num(r, b, row, col + 2, SRC_ID, 1, color, i);       -- "ID5"
                end if;
                num(r, b, row, col + 4, i, 5, color, i);
            end loop;

            -- graph titles, in the first text row of each graph
            row := TOP_ROWS;
            put(r, b, row, 0, "GOOD FRAMES/S  TOP=", C_GREEN);
            for i in 0 to 6 loop
                r(b + row * 128 + 19 + i) := cell(0, K_SCALE, 0, i, C_GREEN, NO_ENT);
            end loop;
            for i in 0 to 5 loop
                r(b + row * 128 + TC - 15 + i) := cell(0, K_SCALE, 2, i, C_GREY, NO_ENT);
            end loop;
            put(r, b, row, TC - 9, " PER MARK", C_GREY);
            row := TOP_ROWS + 1;
            put(r, b, row, 0, "ERRORS/S  TOP=", C_RED);
            for i in 0 to 6 loop
                r(b + row * 128 + 14 + i) := cell(0, K_SCALE, 1, i, C_RED, NO_ENT);
            end loop;
            row := TOP_ROWS + 2;
            put(r, b, row, 0, "BUS LOAD  TOP=100%", C_CYAN);
            row := TOP_ROWS + 3;
            if can = 0 then
                put(r, b, row, 0, "WORST SQI+  TOP=31", C_AMBER);
            else
                put(r, b, row, 0, "FRAME STARTS/S  TOP=", C_AMBER);
                for i in 0 to 6 loop
                    r(b + row * 128 + 20 + i) := cell(0, K_SCALE, 0, i, C_AMBER, NO_ENT);
                end loop;
            end if;
            row := TOP_ROWS + 4;
            put(r, b, row, 0, "BUS AT THE LAST TRIGGER", C_WHITE);
            put(r, b, row, 25, integer'image(SC_COL_CLKS * (1_000_000_000 / CLK_HZ)) & " NS PER PIXEL", C_GREY);
            put(r, b, row, 41, "FADE", C_GREY);
            for i in 0 to 6 loop
                r(b + row * 128 + 46 + i) := cell(0, K_SCALE, 3, i, C_WHITE, NO_ENT);
            end loop;
        end loop;
        return r;
    end function;
    constant TEXT_ROM : t_rom := make_rom;

    -- ---- clk domain ------------------------------------------------------------
    -- busy clocks that make one percent of a column
    function make_pct return t_nat_arr is
        variable r : t_nat_arr(0 to 7);
        variable pclk_hz : real := 100.0e6 * M.mult / real(M.div) / M.odiv;
    begin
        for i in r'range loop
            if FAST_TICK_LINES = 0 then
                r(i) := imax(integer(real(CLK_HZ) * real(NF(i)) / real(FPS) / 100.0), 1);
            else
                r(i) := imax(integer(real(CLK_HZ) * real(FAST_TICK_LINES * H_TOT) / pclk_hz / 100.0), 1);
            end if;
        end loop;
        return r;
    end function;
    constant PCT_CLKS : t_nat_arr(0 to 7) := make_pct;
    signal c0, c1, c2 : std_logic := '0';
    signal tick     : std_logic;
    signal speed, cur_speed, h_speed : natural range 0 to N_SPD - 1 := DEF_SPEED;
    signal h_rates  : t_rates(0 to N_RATES - 1) := (others => (others => '0'));
    signal a_frames, a_errs, a_starts : unsigned(15 downto 0) := (others => '0');
    signal busy_cnt : natural range 0 to 2**21 - 1 := 0;
    signal a_load   : unsigned(6 downto 0) := (others => '0');
    signal a_sqi    : unsigned(5 downto 0) := (others => '0');    -- SQI+ + 1, 0: no transmission
    signal h_frames, h_errs : unsigned(15 downto 0) := (others => '0');
    signal h_load   : unsigned(6 downto 0) := (others => '0');
    signal h_g3     : unsigned(15 downto 0) := (others => '0');   -- fourth graph: SQI+ + 1 (T1S), frame starts (CAN)
    signal h_sw     : std_logic_vector(15 downto 0) := (others => '0');
    signal h_plca, h_can : std_logic := '0';
    signal h_fade   : natural range 0 to 7 := 0;
    signal h_sqil, h_sqim : std_logic_vector(7 downto 0) := (others => '0');   -- two BCD digits

    function bcd2(v : unsigned(4 downto 0)) return std_logic_vector is
        variable n : natural range 0 to 31 := to_integer(v);
        variable t : natural range 0 to 3;
    begin
        if n >= 30 then t := 3; elsif n >= 20 then t := 2; elsif n >= 10 then t := 1; else t := 0; end if;
        return std_logic_vector(unsigned'(to_unsigned(t, 4) & to_unsigned(n - 10 * t, 4)));
    end function;

    -- ---- pixel domain ----------------------------------------------------------
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of c0, c1 : signal is "TRUE";
    signal ptgl     : std_logic := '0';                 -- flips when a column ends
    signal col_tick : std_logic := '0';
    signal rdc      : natural range 0 to 64 := 0;       -- pixel clocks until the holding registers are read
    signal fcnt     : natural range 0 to 63 := 0;       -- frames into the column
    signal lcnt     : natural range 0 to 255 := 0;      -- (simulation) lines into the column
    signal hold0, hold1 : std_logic := '0';
    attribute ASYNC_REG of hold0, hold1 : signal is "TRUE";
    signal s_speed  : natural range 0 to 7 := DEF_SPEED;
    signal s_fade   : natural range 0 to 7 := 0;
    signal clr_run  : std_logic := '0';
    signal clr_addr : unsigned(AW - 1 downto 0) := (others => '0');
    signal waddr    : unsigned(AW - 1 downto 0);
    signal ram_we   : std_logic;
    signal ram_wd   : std_logic_vector(55 downto 0);
    signal tsc      : t_tsc := (others => (others => '0'));

    -- live values for the text
    type t_src is array (0 to 31) of std_logic_vector(19 downto 0);
    type t_nz  is array (0 to 31) of unsigned(2 downto 0);
    signal srcv  : t_src := (others => (others => '0'));
    signal srcnz : t_nz  := (others => (others => '0'));       -- index of the first digit to show
    signal s_sw  : std_logic_vector(15 downto 0) := (others => '0');
    signal s_gate : std_logic_vector(15 downto 0) := (others => '1');
    signal s_plca, s_can : std_logic := '0';

    -- graph memory: [15:0] frames, [31:16] errors, [38:32] load, [54:39] fourth graph, [55] 10 s mark
    type t_ram is array (0 to 2**AW - 1) of std_logic_vector(55 downto 0);
    signal ram    : t_ram := (others => (others => '0'));
    signal we     : std_logic := '0';
    signal wdata  : std_logic_vector(55 downto 0) := (others => '0');
    signal wptr   : unsigned(AW - 1 downto 0) := (others => '0');
    signal base   : unsigned(AW - 1 downto 0) := (others => '0');   -- column 0 of the frame being drawn
    signal mk     : natural range 0 to 2047 := 0;
    signal ram_q1, ram_q2 : std_logic_vector(55 downto 0) := (others => '0');

    -- counters (pipeline stage 0)
    signal hc     : natural range 0 to H_TOT - 1 := 0;
    signal vc     : natural range 0 to V_TOT - 1 := 0;
    signal sx     : natural range 0 to S - 1 := 0;
    signal sy     : natural range 0 to S - 1 := 0;
    signal fx     : natural range 0 to 5 := 0;
    signal fy     : natural range 0 to 7 := 0;
    signal col    : unsigned(6 downto 0) := (others => '0');
    signal row    : unsigned(6 downto 0) := (others => '0');
    signal gaddr  : unsigned(AW - 1 downto 0) := (others => '0');

    -- per-line graph state, worked out in the horizontal blanking for the next line
    signal g_on   : std_logic := '0';
    signal g_idx  : natural range 0 to 4 := 0;                  -- 0..3 the graphs, 4 the bus view
    signal g_ly   : natural range 0 to imax(GP, SC_H) - 1 := 0;
    signal n_plot, n_first, n_grid : std_logic := '0';
    signal kidx   : natural range 0 to 127 := 0;
    signal kv, kt : unsigned(39 downto 0) := (others => '0');
    signal kv_r, kt_r : unsigned(39 downto 0) := (others => '0');   -- once more: the table is a block RAM, slow to read
    signal acc    : unsigned(39 downto 0) := (others => '0');   -- threshold of the line, 20 fraction bits
    signal ln_plot, ln_grid : std_logic := '0';
    signal ln_g   : natural range 0 to 3 := 0;
    signal ln_sc  : std_logic := '0';                           -- the line is in the body of the bus view
    signal ln_sly : unsigned(7 downto 0) := (others => '0');
    signal hc_u   : unsigned(11 downto 0);
    signal eol_s  : std_logic;
    signal frame_start : std_logic := '0';
    signal sc_rgb : t_rgb;
    signal sc_on, sc_lab : std_logic;

    -- scale selection
    signal m0, m1   : unsigned(15 downto 0) := (others => '0');  -- largest value on screen
    signal cmp0, cmp1 : std_logic_vector(N_SC - 1 downto 0) := (others => '0');
    signal sc0, sc1 : natural range 0 to N_SC - 1 := 0;

    -- pipeline
    signal rom_q, w_2 : t_word := (others => '0');
    signal v_2    : std_logic_vector(19 downto 0) := (others => '0');
    signal nz_2   : unsigned(2 downto 0) := (others => '0');
    signal fx_1, fx_2, fx_3, fx_4 : natural range 0 to 5 := 0;
    signal fy_1, fy_2, fy_3 : natural range 0 to 7 := 0;
    signal tv_1, tv_2, tv_3, tv_4 : std_logic := '0';
    signal de_1, de_2, de_3, de_4 : std_logic := '0';
    signal hs_1, hs_2, hs_3, hs_4 : std_logic := '0';
    signal vs_1, vs_2, vs_3, vs_4 : std_logic := '0';
    signal char_3 : t_char := 0;
    signal col_3, col_4 : natural range 0 to 7 := 0;
    signal gval_3 : unsigned(19 downto 0) := (others => '0');
    signal mark_3, mark_4, lit_4 : std_logic := '0';
    signal glyph_4 : std_logic_vector(4 downto 0) := (others => '0');
    signal rgb, rgb_5 : t_rgb := (others => '0');
    signal de_5, hs_5, vs_5 : std_logic := '0';

    function first_digit(v : std_logic_vector(19 downto 0)) return unsigned is
    begin
        for d in 4 downto 1 loop
            if v(4 * d + 3 downto 4 * d) /= "0000" then return to_unsigned(d, 3); end if;
        end loop;
        return to_unsigned(0, 3);
    end function;
    signal sc_in, sc_stb : std_logic;
    signal sc_val   : std_logic_vector(31 downto 0);
    signal sc_nd    : std_logic_vector(3 downto 0);
begin
    -- what the bus view prints in its lower band: data bytes, and longer fields
    sc_in  <= sc_in_data or sc_in_fld;
    sc_stb <= sc_byte_stb or sc_fld_stb;
    sc_val <= sc_fld_val when sc_fld_stb = '1' else sc_byte & x"000000";
    sc_nd  <= sc_fld_nd  when sc_fld_stb = '1' else x"2";
    assert DEF_SPEED < N_SPD report "vga_status: no such scroll speed" severity failure;
    assert H_ACT <= 2**AW report "vga_status: the graph memory is narrower than the screen" severity failure;
    assert GH >= 16 and GH < 4096 and GY0 + 4 * GP + SC_H <= V_ACT report "vga_status: the graphs do not fit" severity failure;
    assert M.h_fp + M.h_sync + M.h_bp >= 16 and H_ACT >= 256 report "vga_status: line too short" severity failure;
    assert ch('0') = 0 and ch('9') = 9 and ch('F') = 15
        report "font order changed: digits must be codes 0..15" severity failure;

    -- ---- clk domain: count, and park the values when the pixel domain ends a column
    tick <= c1 xor c2;
    process (clk)
        variable v : unsigned(5 downto 0);
    begin
        if rising_edge(clk) then
            c0 <= ptgl; c1 <= c0; c2 <= c1;

            if faster = '1' and speed /= 0 then speed <= speed - 1; end if;
            if slower = '1' and speed /= N_SPD - 1 then speed <= speed + 1; end if;

            if tick = '1' then
                h_frames <= a_frames;
                h_errs   <= a_errs;
                h_load   <= a_load;
                if mode_can = '1' then h_g3 <= a_starts; else h_g3 <= resize(a_sqi, 16); end if;
                h_rates  <= rates;
                h_sw     <= sw;
                h_plca   <= plca_synced;
                h_can    <= mode_can;
                h_fade   <= to_integer(unsigned(sc_fade));
                h_sqil   <= bcd2(sqi_last);
                h_sqim   <= bcd2(sqi_min);
                h_speed  <= speed;                    -- the speed of the column that starts now
                cur_speed <= speed;
                a_frames <= (0 => ev_good, others => '0');
                a_errs   <= (0 => ev_err, others => '0');
                a_starts <= (0 => ev_start, others => '0');
                a_load   <= (others => '0');
                a_sqi    <= (others => '0');
                busy_cnt <= 0;
            else
                if ev_good = '1' and a_frames /= x"FFFF" then a_frames <= a_frames + 1; end if;
                if ev_err = '1' and a_errs /= x"FFFF" then a_errs <= a_errs + 1; end if;
                if ev_start = '1' and a_starts /= x"FFFF" then a_starts <= a_starts + 1; end if;
                if activity = '1' then
                    if busy_cnt >= PCT_CLKS(cur_speed) - 1 then
                        busy_cnt <= 0;
                        if a_load /= 100 then a_load <= a_load + 1; end if;
                    else
                        busy_cnt <= busy_cnt + 1;
                    end if;
                end if;
            end if;
            if sqi_valid = '1' and mode_can = '0' then
                v := resize(sqi, 6) + 1;
                if tick = '1' or a_sqi = 0 or v < a_sqi then a_sqi <= v; end if;
            end if;
        end if;
    end process;

    -- ---- pixel domain: end a column, take the parked values, write the graph memory
    process (pclk)
        variable t : boolean;
    begin
        if rising_edge(pclk) then
            hold0 <= hold; hold1 <= hold0;

            -- a column ends at the start of the vertical blanking of every NF-th frame
            t := false;
            if FAST_TICK_LINES = 0 then
                if vc = V_ACT and hc = 0 and hold1 = '0' then
                    if fcnt >= NF(s_speed) - 1 then fcnt <= 0; t := true; else fcnt <= fcnt + 1; end if;
                end if;
            elsif hc = 0 and hold1 = '0' then
                if lcnt >= FAST_TICK_LINES - 1 then lcnt <= 0; t := true; else lcnt <= lcnt + 1; end if;
            end if;
            col_tick <= '0';
            if t then
                ptgl <= not ptgl;
                col_tick <= '1';
            end if;
            if col_tick = '1' then rdc <= 64; elsif rdc /= 0 then rdc <= rdc - 1; end if;

            we <= '0';
            if rdc = 1 then
                -- clk has parked everything by now
                for i in 0 to N_RATES - 1 loop
                    srcv(i) <= h_rates(i);
                end loop;
                srcv(SRC_ID)   <= x"0000" & h_sw(15 downto 12);
                srcv(SRC_SQIL) <= x"000" & h_sqil;
                srcv(SRC_SQIM) <= x"000" & h_sqim;
                s_sw    <= h_sw;
                s_plca  <= h_plca;
                s_can   <= h_can;
                s_fade  <= h_fade;
                s_speed <= h_speed;
                wdata(15 downto 0)  <= std_logic_vector(h_frames);
                wdata(31 downto 16) <= std_logic_vector(h_errs);
                wdata(38 downto 32) <= std_logic_vector(h_load);
                wdata(54 downto 39) <= std_logic_vector(h_g3);
                if mk = 0 then wdata(55) <= '1'; else wdata(55) <= '0'; end if;
                if h_speed /= s_speed then
                    clr_run  <= '1';                  -- new speed: start again with empty graphs
                    clr_addr <= (others => '0');
                    mk       <= 0;
                elsif clr_run = '0' then
                    if mk >= MARK_COLS(s_speed) - 1 then mk <= 0; else mk <= mk + 1; end if;
                    we <= '1';
                end if;
            end if;
            if we = '1' then
                wptr <= wptr + 1;
            end if;
            if clr_run = '1' then
                clr_addr <= clr_addr + 1;
                if clr_addr = 2**AW - 1 then clr_run <= '0'; end if;
            end if;

            for i in srcv'range loop
                srcnz(i) <= first_digit(srcv(i));
            end loop;
            -- which entries are lit: 0..9 by their switch, 10 by SW11, the rest always
            s_gate <= (others => '1');
            s_gate(9 downto 0) <= s_sw(9 downto 0);
            s_gate(10) <= s_sw(11);
            tsc <= TSC_TAB(s_speed);
        end if;
    end process;

    waddr <= clr_addr when clr_run = '1' else wptr;
    ram_we <= we or clr_run;
    ram_wd <= (others => '0') when clr_run = '1' else wdata;

    process (pclk)
    begin
        if rising_edge(pclk) then
            if ram_we = '1' then                    -- one write port: a column, or zeros while clearing
                ram(to_integer(waddr)) <= ram_wd;
            end if;
            ram_q1 <= ram(to_integer(gaddr));
            ram_q2 <= ram_q1;
        end if;
    end process;

    process (pclk)
    begin
        if rising_edge(pclk) then
            rom_q <= TEXT_ROM(to_integer(unsigned'(s_can & row(3 downto 0) & col)));
        end if;
    end process;

    -- ---- counters and per-line state ---------------------------------------------
    process (pclk)
        variable eol : boolean;
    begin
        if rising_edge(pclk) then
            eol := hc = H_TOT - 1;
            if eol then
                hc <= 0;
                if vc = V_TOT - 1 then vc <= 0; else vc <= vc + 1; end if;
            else
                hc <= hc + 1;
            end if;

            -- text cell counters: scale step, font pixel, cell
            if eol then
                sx <= 0; fx <= 0; col <= (others => '0');
            elsif sx = S - 1 then
                sx <= 0;
                if fx = 5 then fx <= 0; col <= col + 1; else fx <= fx + 1; end if;
            else
                sx <= sx + 1;
            end if;
            if eol then
                if vc = V_TOT - 1 then
                    sy <= 0; fy <= 0; row <= (others => '0');
                elsif g_on = '1' and g_ly = 0 then
                    -- the line that follows starts a graph (g_on, g_idx and g_ly already describe
                    -- it): its title row
                    sy <= 0; fy <= 0; row <= to_unsigned(TOP_ROWS + g_idx, row'length);
                elsif sy = S - 1 then
                    sy <= 0;
                    if fy = 7 then
                        fy <= 0;
                        if row /= 127 then row <= row + 1; end if;
                    else
                        fy <= fy + 1;
                    end if;
                else
                    sy <= sy + 1;
                end if;
            end if;

            if eol then gaddr <= base; else gaddr <= gaddr + 1; end if;

            -- the next line's graph, plot row and threshold, a step per clock once the
            -- pipeline has drained
            if hc = H_ACT + 8 then
                if vc = V_TOT - 1 then
                    g_on <= '0';
                elsif vc = GY0 - 1 then
                    g_on <= '1'; g_idx <= 0; g_ly <= 0;
                elsif g_on = '1' then
                    if (g_idx /= 4 and g_ly = GP - 1) or (g_idx = 4 and g_ly = SC_H - 1) then
                        g_ly <= 0;
                        if g_idx = 4 then g_on <= '0'; else g_idx <= g_idx + 1; end if;
                    else
                        g_ly <= g_ly + 1;
                    end if;
                end if;
            end if;
            if hc = H_ACT + 9 then
                if g_on = '1' and g_idx /= 4 and g_ly >= CHP and g_ly < CHP + GH then n_plot <= '1'; else n_plot <= '0'; end if;
                if g_ly = CHP then n_first <= '1'; else n_first <= '0'; end if;
                if g_ly = CHP + GH / 4 or g_ly = CHP + GH / 2 or g_ly = CHP + (3 * GH) / 4 or g_ly = CHP + GH - 1 then
                    n_grid <= '1';
                else
                    n_grid <= '0';
                end if;
                case g_idx is
                    when 0 => kidx <= s_speed * 16 + sc0;
                    when 1 => kidx <= s_speed * 16 + sc1;
                    when 2 => kidx <= s_speed * 16 + 13;
                    when 4 => null;
                    when others =>
                        if s_can = '1' then kidx <= s_speed * 16 + sc0; else kidx <= s_speed * 16 + 14; end if;
                end case;
            end if;
            if hc = H_ACT + 10 then
                kv <= K(kidx);
                kt <= KTOP(kidx);
            end if;
            kv_r <= kv; kt_r <= kt;
            if hc = H_ACT + 12 then
                if n_first = '1' then acc <= kt_r; else acc <= acc - kv_r; end if;
            end if;
            if hc = H_ACT + 11 then
                ln_plot <= n_plot;
                ln_grid <= n_plot and n_grid;
                if g_idx /= 4 then ln_g <= g_idx; end if;
                if g_on = '1' and g_idx = 4 and g_ly >= CHP then ln_sc <= '1'; else ln_sc <= '0'; end if;
                ln_sly <= to_unsigned((g_ly - CHP) mod 256, 8);
            end if;
            if vc = V_ACT and hc = 0 then frame_start <= '1'; else frame_start <= '0'; end if;

            -- largest rate on screen (read off one graph line), then the scale that holds it
            if vc = GY0 and de_2 = '1' then
                if unsigned(ram_q2(15 downto 0)) > m0 then m0 <= unsigned(ram_q2(15 downto 0)); end if;
                if unsigned(ram_q2(31 downto 16)) > m1 then m1 <= unsigned(ram_q2(31 downto 16)); end if;
            end if;
            -- on CAN the fourth graph (frame starts) shares the scale of the first
            if vc = GY0 + 1 and de_2 = '1' and s_can = '1' then
                if unsigned(ram_q2(54 downto 39)) > m0 then m0 <= unsigned(ram_q2(54 downto 39)); end if;
            end if;
            -- (after the column that ends in this blanking has been written)
            if vc = V_ACT and hc = 128 then
                for i in 0 to N_SC - 1 loop
                    if m0 <= tsc(i) then cmp0(i) <= '1'; else cmp0(i) <= '0'; end if;
                    if m1 <= tsc(i) then cmp1(i) <= '1'; else cmp1(i) <= '0'; end if;
                end loop;
                base <= wptr - to_unsigned(H_ACT mod 2**AW, AW);
            end if;
            if vc = V_ACT and hc = 129 then
                sc0 <= N_SC - 1;
                sc1 <= N_SC - 1;
                for i in N_SC - 1 downto 0 loop
                    if cmp0(i) = '1' then sc0 <= i; end if;
                    if cmp1(i) = '1' then sc1 <= i; end if;
                end loop;
                m0 <= (others => '0');
                m1 <= (others => '0');
            end if;
        end if;
    end process;

    -- ---- pixel pipeline ----------------------------------------------------------
    process (pclk)
        variable kind : natural range 0 to 3;
        variable src  : natural range 0 to 31;
        variable dig  : natural range 0 to 7;
        variable ent  : natural range 0 to 15;
        variable c    : natural range 0 to 63;
        variable colr : natural range 0 to 7;
        variable nib  : unsigned(3 downto 0);
        variable sc   : natural range 0 to 15;
        variable p    : t_rgb;
    begin
        if rising_edge(pclk) then
            -- stage 1: (the ROM and the graph memory are read in this clock)
            fx_1 <= fx; fy_1 <= fy;
            -- text: above the graphs, and in the title row of each graph
            if (g_on = '0' and vc < GY0) or (g_on = '1' and g_ly < CHP) then tv_1 <= '1'; else tv_1 <= '0'; end if;
            if hc < H_ACT and vc < V_ACT then de_1 <= '1'; else de_1 <= '0'; end if;
            if hc >= H_ACT + M.h_fp and hc < H_ACT + M.h_fp + M.h_sync then hs_1 <= '1'; else hs_1 <= '0'; end if;
            if vc >= V_ACT + M.v_fp and vc < V_ACT + M.v_fp + M.v_sync then vs_1 <= '1'; else vs_1 <= '0'; end if;

            -- stage 2: the live value the cell refers to
            w_2  <= rom_q;
            src  := to_integer(unsigned(rom_q(12 downto 8)));
            v_2  <= srcv(src);
            nz_2 <= srcnz(src);
            fx_2 <= fx_1; fy_2 <= fy_1; tv_2 <= tv_1; de_2 <= de_1; hs_2 <= hs_1; vs_2 <= vs_1;

            -- stage 3: the character and its colour; the graph value of this line's graph
            kind := to_integer(unsigned(w_2(7 downto 6)));
            dig  := to_integer(unsigned(w_2(15 downto 13)));
            ent  := to_integer(unsigned(w_2(22 downto 19)));
            colr := to_integer(unsigned(w_2(18 downto 16)));
            c    := to_integer(unsigned(w_2(5 downto 0)));
            case kind is
                when K_DIGIT =>
                    case dig is
                        when 0 => nib := unsigned(v_2(3 downto 0));
                        when 1 => nib := unsigned(v_2(7 downto 4));
                        when 2 => nib := unsigned(v_2(11 downto 8));
                        when 3 => nib := unsigned(v_2(15 downto 12));
                        when others => nib := unsigned(v_2(19 downto 16));
                    end case;
                    if dig > nz_2 then c := ch(' '); else c := to_integer(nib); end if;
                when K_ALT =>
                    if s_plca = '0' then
                        c    := to_integer(unsigned(w_2(13 downto 8)));
                        colr := C_GREY;
                    end if;
                when K_SCALE =>
                    if w_2(8) = '0' then sc := sc0; else sc := sc1; end if;
                    if w_2(9 downto 8) = "11" then
                        if dig <= 6 then c := FADE_LABELS(s_fade)(dig); else c := ch(' '); end if;
                    elsif w_2(9) = '1' then
                        if dig <= 5 then c := SPD_LABELS(s_speed)(dig); else c := ch(' '); end if;
                    elsif dig <= 6 then
                        c := LABELS(sc)(dig);
                    else
                        c := ch(' ');
                    end if;
                when others => null;
            end case;
            if s_gate(ent) = '0' then colr := C_GREY; end if;
            if c < N_GLYPHS then char_3 <= c; else char_3 <= ch(' '); end if;
            col_3 <= colr;
            case ln_g is
                when 0 => gval_3 <= resize(unsigned(ram_q2(15 downto 0)), 20);
                when 1 => gval_3 <= resize(unsigned(ram_q2(31 downto 16)), 20);
                when 2 => gval_3 <= resize(unsigned(ram_q2(38 downto 32)), 20);
                when others => gval_3 <= resize(unsigned(ram_q2(54 downto 39)), 20);
            end case;
            mark_3 <= ram_q2(55);
            fx_3 <= fx_2; fy_3 <= fy_2; tv_3 <= tv_2; de_3 <= de_2; hs_3 <= hs_2; vs_3 <= vs_2;

            -- stage 4: the glyph row; is the graph column filled on this line
            if fy_3 < 7 then glyph_4 <= FONT(char_3)(fy_3); else glyph_4 <= (others => '0'); end if;
            col_4 <= col_3;
            if gval_3 > acc(39 downto 20) then lit_4 <= '1'; else lit_4 <= '0'; end if;
            mark_4 <= mark_3;
            fx_4 <= fx_3; tv_4 <= tv_3; de_4 <= de_3; hs_4 <= hs_3; vs_4 <= vs_3;

            -- stage 5: the pixel
            p := (others => '0');
            if de_4 = '1' then
                if tv_4 = '1' and fx_4 < 5 and glyph_4(4 - fx_4) = '1' then
                    p := PALETTE(col_4);
                elsif ln_plot = '1' then
                    if lit_4 = '1' then p := GCOL(ln_g);
                    elsif ln_grid = '1' or mark_4 = '1' then p := RGB_GRID;
                    else p := RGB_PLOT;
                    end if;
                elsif ln_sc = '1' then
                    if sc_lab = '1' then p := PALETTE(C_WHITE);
                    elsif sc_on = '1' then p := sc_rgb;
                    end if;
                end if;
            end if;
            rgb_5 <= p;
            de_5 <= de_4; hs_5 <= hs_4; vs_5 <= vs_4;

            -- stage 6: the pad registers; an overlay (the game) replaces the whole picture
            if ovl_on = '1' and de_5 = '1' then rgb <= ovl_rgb; else rgb <= rgb_5; end if;
            if M.sync_pos then
                vga_hs <= hs_5; vga_vs <= vs_5;
            else
                vga_hs <= not hs_5; vga_vs <= not vs_5;
            end if;
        end if;
    end process;

    -- ---- bus view ------------------------------------------------------------------
    hc_u  <= to_unsigned(hc, 12);
    px_x  <= hc_u;
    px_y  <= to_unsigned(vc, 12);
    px_frame <= frame_start;
    eol_s <= '1' when hc = H_TOT - 1 else '0';
    u_scope : entity work.vga_scope
        generic map (H_ACT => H_ACT, SCALE => S, COL_CLKS => SC_COL_CLKS, RING_AW => SC_RING_AW)
        port map (
            clk => clk, rx_i => sc_rx, rxn_i => sc_rxn, mode_can => mode_can,
            state => sc_state, in_data => sc_in, val => sc_val, nd => sc_nd, val_stb => sc_stb,
            tick => sc_tick, tick_red => sc_tick_red, trig => sc_trig, fade => sc_fade, clear => sc_clear,
            pclk => pclk, frame_start => frame_start, eol => eol_s, hc => hc_u,
            line_on => ln_sc, ly => ln_sly, rgb => sc_rgb, on_o => sc_on, lab => sc_lab);

    vga_r <= rgb(11 downto 8);
    vga_g <= rgb(7 downto 4);
    vga_b <= rgb(3 downto 0);
end architecture rtl;
