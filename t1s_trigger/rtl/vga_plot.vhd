-- Scrolling plot of four values from the motor, for the terminal (/g). It
-- covers the upper rows of the terminal's text screen: four strips, one per
-- value, newest sample at the right edge, one sample per pixel column.
--
-- Samples arrive as the four floats of a MotorStatus (smp, smp_stb). Each is
-- turned into a fixed-point number with 12 fraction bits (the same as the
-- terminal prints) and the four go into a ring of 2048 samples. After every
-- sample the part of the ring that is on screen is read through for the
-- lowest and highest value of each strip; the strip then shows that range,
-- rounded up to a power of two per pixel, centred. So each strip scales
-- itself and there is no multiplier or divider anywhere.
--
-- Spectrum (spec = '1'): instead of the samples each strip shows the
-- spectrum of its last 1024 samples on log-log axes, worked out by plot_fft
-- one strip at a time whenever there is a new sample: frequency from
-- (sample rate / 1024) at the left to half the sample rate at the right,
-- 96 dB from the top of the strip, which is the strongest bin, to the
-- bottom, dotted lines at decades of frequency. Two curves: the latest
-- spectrum in the strip's colour and a running average in white.
--
-- A strip has a line of text on top of it (lab_*: 64 characters per strip,
-- written by the terminal with the name, the last value and the range).
--
-- Clock domains: samples, scaling and the labels' write side run on clk;
-- the picture on pclk. The scale values cross as a block that the picture
-- side takes once a frame when it has read the same twice.
--
-- rgb and area are valid five clocks after px_x / px_y. The trace takes
-- nine stages, so it works four pixels ahead in the line (H_TOT is needed
-- for that at the start of a line).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.term_font_pkg.all;

entity vga_plot is
    generic (
        H_ACT : positive := 1920;
        V_ACT : positive := 1080;
        H_TOT : positive := 2200;
        ROWS  : positive := 22;         -- the terminal's rows
        KEEP  : positive := 6;          -- rows at the bottom left to the terminal
        COLS  : positive := 80
    );
    port (
        -- sample side
        clk      : in  std_logic;
        clear    : in  std_logic;                           -- forget the samples
        spec     : in  std_logic := '0';                    -- show spectra
        kdec     : in  unsigned(15 downto 0) := to_unsigned(66, 16);   -- lowest decade line in bins (plot_fft)
        peaks    : out std_logic_vector(39 downto 0);       -- per strip: the strongest bin
        smp      : in  std_logic_vector(127 downto 0);      -- four floats, strip 0 in the low word
        smp_stb  : in  std_logic;
        lab_we   : in  std_logic;
        lab_addr : in  std_logic_vector(7 downto 0);        -- strip & column
        lab_data : in  std_logic_vector(7 downto 0);
        stats    : out std_logic_vector(383 downto 0);      -- per strip: last, lowest, highest (fixed point), strip 0 low
        -- picture side
        pclk     : in  std_logic;
        px_x     : in  unsigned(11 downto 0);
        px_y     : in  unsigned(11 downto 0);
        px_frame : in  std_logic;
        rgb      : out std_logic_vector(11 downto 0) := (others => '0');
        area     : out std_logic := '0'                     -- the pixel belongs to the plot
    );
end entity vga_plot;

architecture rtl of vga_plot is
    constant S    : positive := H_ACT / (COLS * 8);
    constant Y0   : natural := (V_ACT - ROWS * 16 * S) / 2;
    constant RPS  : positive := (ROWS - KEEP) / 4;          -- text rows per strip
    constant SH   : positive := RPS * 16 * S;               -- strip height in pixels
    constant MID  : natural := SH / 2;
    constant AW   : natural := 11;
    constant AHEAD : natural := 4;

    subtype t_rgb is std_logic_vector(11 downto 0);
    type t_cols is array (0 to 3) of t_rgb;
    constant RGB_TRACE : t_cols := (x"4F6", x"FB2", x"5CF", x"F6A");
    constant RGB_BACK  : t_rgb := x"011";
    constant RGB_EDGE  : t_rgb := x"134";
    constant RGB_MIDL  : t_rgb := x"023";
    constant RGB_TEXT  : t_rgb := x"DDD";
    constant RGB_GRID  : t_rgb := x"357";
    constant RGB_AVG   : t_rgb := x"FFF";

    subtype t_fix is signed(31 downto 0);
    type t_fix4 is array (0 to 3) of t_fix;
    type t_sh4 is array (0 to 3) of unsigned(4 downto 0);

    type t_ring is array (0 to 2**AW - 1) of std_logic_vector(127 downto 0);
    signal ring : t_ring := (others => (others => '0'));
    type t_lab is array (0 to 255) of std_logic_vector(7 downto 0);
    signal lab : t_lab := (others => x"20");

    -- ---- sample side ---------------------------------------------------------------
    type t_st is (S_IDLE, S_FFT, S_CONV, S_SHIFT, S_WRITE, S_SCAN, S_SCAN2, S_SCALE, S_SCALE2, S_PUB);
    signal st       : t_st := S_IDLE;
    signal raw      : std_logic_vector(127 downto 0) := (others => '0');
    signal ci       : natural range 0 to 3 := 0;
    signal mag      : unsigned(31 downto 0) := (others => '0');
    signal shn      : unsigned(5 downto 0) := (others => '0');
    signal shl, neg : std_logic := '0';
    signal fx       : t_fix4 := (others => (others => '0'));
    signal wp       : unsigned(AW - 1 downto 0) := (others => '0');     -- where the next sample goes
    signal count    : unsigned(AW downto 0) := (others => '0');         -- samples held, up to H_ACT
    signal a_we     : std_logic := '0';
    signal a_addr   : unsigned(AW - 1 downto 0) := (others => '0');
    signal a_q      : std_logic_vector(127 downto 0) := (others => '0');
    signal sn       : unsigned(AW downto 0) := (others => '0');
    signal vmin, vmax : t_fix4 := (others => (others => '0'));
    signal first    : std_logic := '0';
    signal rng      : unsigned(32 downto 0) := (others => '0');
    signal sh_i     : unsigned(4 downto 0) := (others => '0');
    signal pend     : std_logic := '0';                                 -- a sample is waiting
    signal vis      : unsigned(AW downto 0);                            -- samples on screen
    -- spectrum
    signal need     : std_logic_vector(3 downto 0) := "0000";           -- strips whose spectrum is out of date
    signal f_start, f_busy, f_done : std_logic := '0';
    signal f_strip  : unsigned(1 downto 0) := "00";
    signal f_addr   : unsigned(AW - 1 downto 0);
    signal f_peak   : unsigned(9 downto 0);
    type t_pk4 is array (0 to 3) of unsigned(9 downto 0);
    signal pk       : t_pk4 := (others => (others => '0'));
    signal sp_we    : std_logic;
    signal sp_addr  : unsigned(12 downto 0);
    signal sp_data  : std_logic_vector(18 downto 0);
    type t_sp is array (0 to 2**13 - 1) of std_logic_vector(18 downto 0);
    signal have     : std_logic_vector(3 downto 0) := "0000";           -- strips that have had a spectrum
    signal f_first  : std_logic := '0';
    signal fnext    : unsigned(1 downto 0) := "00";                     -- the strips take turns
    signal spr      : t_sp := (others => (others => '0'));
    signal sp_ok    : std_logic := '0';                                 -- the heights are from real spectra
    signal ring_a   : unsigned(AW - 1 downto 0);
    -- published
    signal p_last, p_min, p_max, p_cen : t_fix4 := (others => (others => '0'));
    signal p_sh     : t_sh4 := (others => (others => '0'));
    signal p_wp     : unsigned(AW - 1 downto 0) := (others => '0');
    signal p_count  : unsigned(AW downto 0) := (others => '0');
    signal xbus     : std_logic_vector(4 * 37 + AW + AW + 1 + 2 - 1 downto 0);

    -- ---- picture side ----------------------------------------------------------------
    signal x1, x2, xs : std_logic_vector(xbus'range) := (others => '0');
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of x1 : signal is "TRUE";
    signal d_cen    : t_fix4 := (others => (others => '0'));
    signal d_sh     : t_sh4 := (others => (others => '0'));
    signal d_wp     : unsigned(AW - 1 downto 0) := (others => '0');
    signal d_count  : unsigned(AW downto 0) := (others => '0');
    signal d_spec, d_spok : std_logic := '0';
    signal s_addr   : unsigned(12 downto 0) := (others => '0');
    signal s_q, s_q3, s_q4 : std_logic_vector(18 downto 0) := (others => '0');
    signal grid5, grid6, sp5, lit2 : std_logic := '0';
    signal yy2, yprev2 : natural range 0 to SH - 1 := 0;

    -- the line: which strip, which line of it
    signal in_y     : std_logic := '0';
    signal strip    : natural range 0 to 3 := 0;
    signal ly       : natural range 0 to SH - 1 := 0;
    signal fy       : unsigned(3 downto 0) := (others => '0');
    signal sy       : natural range 0 to S - 1 := 0;
    signal trow     : std_logic := '0';                 -- the strip's text row
    -- label text, as in vga_term
    signal in_x     : std_logic := '0';
    signal col      : unsigned(6 downto 0) := (others => '0');
    signal fxp      : unsigned(2 downto 0) := (others => '0');
    signal sx       : natural range 0 to S - 1 := 0;
    signal lq       : std_logic_vector(7 downto 0) := x"20";
    signal fx_2, fx_3 : unsigned(2 downto 0) := (others => '0');
    signal fy_2     : unsigned(3 downto 0) := (others => '0');
    signal t_2, t_3, txt_4 : std_logic := '0';
    signal g        : std_logic_vector(7 downto 0) := (others => '0');
    signal act_1, act_2, act_3, act_4 : std_logic := '0';
    signal edge_1, edge_2, edge_3, edge_4, mid_1, mid_2, mid_3, mid_4 : std_logic := '0';
    signal strip_4  : natural range 0 to 3 := 0;
    -- the trace, three pixels ahead
    signal b_addr   : unsigned(AW - 1 downto 0) := (others => '0');
    signal xa_r     : unsigned(12 downto 0) := (others => '0');
    signal xin_r    : std_logic := '0';
    signal d_cm1    : unsigned(AW downto 0) := (others => '0');
    signal g_val1, g_val2, g_val3, g_val4, g_val5 : std_logic := '0';
    signal g_new1, g_new2, g_new3, g_new4, g_new5 : std_logic := '0';
    signal b_q      : std_logic_vector(127 downto 0) := (others => '0');
    signal diff     : t_fix := (others => '0');
    signal shf      : t_fix := (others => '0');
    signal yy, yprev : natural range 0 to SH - 1 := 0;
    signal lit      : std_logic := '0';
begin
    assert RPS >= 2 report "vga_plot: not enough rows for four strips" severity failure;

    -- ---- memories ----------------------------------------------------------------------
    process (clk)
    begin
        if rising_edge(clk) then
            if a_we = '1' then
                ring(to_integer(a_addr)) <= std_logic_vector(fx(3)) & std_logic_vector(fx(2)) & std_logic_vector(fx(1)) & std_logic_vector(fx(0));
            end if;
            a_q <= ring(to_integer(ring_a));
            if sp_we = '1' then
                spr(to_integer(sp_addr)) <= sp_data;
            end if;
            if lab_we = '1' then
                lab(to_integer(unsigned(lab_addr))) <= lab_data;
            end if;
        end if;
    end process;
    process (pclk)
    begin
        if rising_edge(pclk) then
            b_q <= ring(to_integer(b_addr));
            s_q <= spr(to_integer(s_addr));
        end if;
    end process;

    ring_a <= f_addr when f_busy = '1' else a_addr;
    vis    <= count when count < H_ACT else to_unsigned(H_ACT, AW + 1);

    u_fft : entity work.plot_fft
        generic map (W => H_ACT, SH => SH, TOP => 16 * S)
        port map (clk => clk, start => f_start, strip => f_strip, first => f_first, wp => wp, kdec => kdec,
                  rd_addr => f_addr, rd_q => a_q, busy => f_busy, done => f_done, peak => f_peak,
                  sp_we => sp_we, sp_addr => sp_addr, sp_data => sp_data);
    g_pk : for i in 0 to 3 generate
        peaks(10 * i + 9 downto 10 * i) <= std_logic_vector(pk(i));
    end generate;

    g_stats : for i in 0 to 3 generate
        stats(96 * i + 31 downto 96 * i)      <= std_logic_vector(p_last(i));
        stats(96 * i + 63 downto 96 * i + 32) <= std_logic_vector(p_min(i));
        stats(96 * i + 95 downto 96 * i + 64) <= std_logic_vector(p_max(i));
        xbus(37 * i + 31 downto 37 * i)       <= std_logic_vector(p_cen(i));
        xbus(37 * i + 36 downto 37 * i + 32)  <= std_logic_vector(p_sh(i));
    end generate;
    xbus(4 * 37 + AW - 1 downto 4 * 37)            <= std_logic_vector(p_wp);
    xbus(4 * 37 + 2 * AW downto 4 * 37 + AW)       <= std_logic_vector(p_count);
    xbus(4 * 37 + 2 * AW + 1)                      <= spec;
    xbus(4 * 37 + 2 * AW + 2)                      <= sp_ok;

    -- ---- samples: float to fixed point, into the ring, then the range of each strip --------
    process (clk)
        variable w  : std_logic_vector(31 downto 0);
        variable e  : unsigned(7 downto 0);
        variable v  : t_fix;
        variable c  : signed(32 downto 0);
    begin
        if rising_edge(clk) then
            a_we <= '0'; f_start <= '0';
            if smp_stb = '1' then
                raw <= smp; pend <= '1';
            end if;
            if f_done = '1' then
                pk(to_integer(f_strip)) <= f_peak;
                have(to_integer(f_strip)) <= '1';
            end if;
            if have = "1111" then sp_ok <= '1'; end if;
            case st is
                when S_IDLE =>
                    if f_busy = '1' or f_start = '1' then
                        null;                       -- a spectrum is being worked out: the ring is its
                    elsif pend = '1' then
                        pend <= '0'; ci <= 0;
                        st   <= S_CONV;
                    elsif spec = '1' and need /= "0000" and count >= 1024 then
                        -- the next strip in turn that has new samples (with a sample every
                        -- millisecond there is time for one spectrum between two)
                        for i in 3 downto 0 loop
                            if need(to_integer(fnext + i)) = '1' then f_strip <= fnext + i; end if;
                        end loop;
                        st <= S_FFT;
                    end if;
                when S_FFT =>
                    need(to_integer(f_strip)) <= '0';
                    f_first <= not have(to_integer(f_strip));
                    fnext   <= f_strip + 1;
                    f_start <= '1';
                    st <= S_IDLE;

                when S_CONV =>                      -- 1.m * 2**(e - 127) as m24 shifted by e - 138
                    w   := raw(32 * ci + 31 downto 32 * ci);
                    e   := unsigned(w(30 downto 23));
                    neg <= w(31);
                    mag <= x"00" & '1' & unsigned(w(22 downto 0));
                    shl <= '0'; shn <= (others => '0');
                    if e = 255 or e < 114 then
                        mag <= (others => '0');     -- not a number, or too small to matter
                    elsif e > 144 then
                        mag <= x"7FFFFFFF";         -- too large: pinned at the top
                    elsif e >= 138 then
                        shl <= '1'; shn <= resize(e - 138, 6);
                    else
                        shn <= resize(138 - e, 6);
                    end if;
                    st <= S_SHIFT;
                when S_SHIFT =>
                    if shn /= 0 then
                        shn <= shn - 1;
                        if shl = '1' then mag <= shift_left(mag, 1); else mag <= shift_right(mag, 1); end if;
                    else
                        if neg = '1' then v := -signed(mag); else v := signed(mag); end if;
                        fx(ci) <= v;
                        if ci = 3 then st <= S_WRITE; else ci <= ci + 1; st <= S_CONV; end if;
                    end if;

                when S_WRITE =>
                    a_we   <= '1';
                    a_addr <= wp;
                    wp     <= wp + 1;
                    if count /= 2**AW - 1 then count <= count + 1; end if;
                    need <= "1111";
                    sn     <= (others => '0');
                    first  <= '1';
                    st     <= S_SCAN;

                -- the samples on screen, newest first
                when S_SCAN =>
                    if sn = vis then
                        ci <= 0;
                        st <= S_SCALE;
                    else
                        a_addr <= wp - 1 - sn(AW - 1 downto 0);
                        st <= S_SCAN2;
                    end if;
                when S_SCAN2 =>                     -- (a clock for the memory)
                    st <= S_SCALE2;
                when S_SCALE2 =>
                    for i in 0 to 3 loop
                        v := signed(a_q(32 * i + 31 downto 32 * i));
                        if first = '1' or v < vmin(i) then vmin(i) <= v; end if;
                        if first = '1' or v > vmax(i) then vmax(i) <= v; end if;
                    end loop;
                    first <= '0';
                    sn <= sn + 1;
                    st <= S_SCAN;

                -- per strip: the middle of the range, and the power of two that fits it
                when S_SCALE =>
                    c := resize(vmax(ci), 33) - resize(vmin(ci), 33);
                    rng  <= unsigned(c);
                    sh_i <= (others => '0');
                    st   <= S_PUB;
                when S_PUB =>
                    -- (a strip never shows less than 256 / 4096 of a unit: noise stays small)
                    if (rng >= SH - 4 or sh_i < 1) and sh_i /= 31 then
                        if rng >= SH - 4 then rng <= shift_right(rng, 1); end if;
                        sh_i <= sh_i + 1;
                    else
                        c := resize(vmax(ci), 33) + resize(vmin(ci), 33);
                        p_cen(ci)  <= c(32 downto 1);
                        p_sh(ci)   <= sh_i;
                        p_last(ci) <= fx(ci);
                        p_min(ci)  <= vmin(ci);
                        p_max(ci)  <= vmax(ci);
                        if ci = 3 then
                            p_wp    <= wp;
                            p_count <= count;
                            st      <= S_IDLE;
                        else
                            ci <= ci + 1;
                            st <= S_SCALE;
                        end if;
                    end if;
            end case;

            if clear = '1' then
                count <= (others => '0'); p_count <= (others => '0');
                need <= "0000"; sp_ok <= '0'; pend <= '0'; have <= "0000";
                st <= S_IDLE;
            end if;
        end if;
    end process;

    -- ---- the picture ------------------------------------------------------------------------
    process (pclk)
        variable xa   : unsigned(12 downto 0);
        variable back : unsigned(12 downto 0);
        variable v    : t_fix;
        variable c    : unsigned(7 downto 0);
        variable fa   : unsigned(10 downto 0);
        variable off  : signed(31 downto 0);
        variable y    : integer;
        variable lo, hi : natural range 0 to SH - 1;
        variable p    : t_rgb;
    begin
        if rising_edge(pclk) then
            x1 <= xbus; x2 <= x1;
            if px_frame = '1' and x1 = x2 then xs <= x2; end if;
            for i in 0 to 3 loop
                d_cen(i) <= signed(xs(37 * i + 31 downto 37 * i));
                d_sh(i)  <= unsigned(xs(37 * i + 36 downto 37 * i + 32));
            end loop;
            d_wp    <= unsigned(xs(4 * 37 + AW - 1 downto 4 * 37));
            d_count <= unsigned(xs(4 * 37 + 2 * AW downto 4 * 37 + AW));
            d_spec  <= xs(4 * 37 + 2 * AW + 1);
            d_spok  <= xs(4 * 37 + 2 * AW + 2);

            -- ---- the line ---------------------------------------------------------------------
            if px_x = 0 then
                if px_y = Y0 then
                    in_y <= '1'; strip <= 0; ly <= 0; fy <= (others => '0'); sy <= 0; trow <= '1';
                elsif px_y = 0 then
                    in_y <= '0';
                elsif in_y = '1' then
                    if sy = S - 1 then
                        sy <= 0;
                        fy <= fy + 1;
                        if fy = 15 then trow <= '0'; end if;
                    else
                        sy <= sy + 1;
                    end if;
                    if ly = SH - 1 then
                        ly <= 0; fy <= (others => '0'); sy <= 0; trow <= '1';
                        if strip = 3 then in_y <= '0'; else strip <= strip + 1; end if;
                    else
                        ly <= ly + 1;
                    end if;
                end if;
            end if;

            -- ---- text: stage 1 (position), 2 (character), 3 (its dots), 4 (the dot) ----------
            if px_x = (H_ACT - COLS * 8 * S) / 2 then
                in_x <= '1'; col <= (others => '0'); fxp <= (others => '0'); sx <= 0;
            elsif in_x = '1' then
                if sx = S - 1 then
                    sx <= 0;
                    fxp <= fxp + 1;
                    if fxp = 7 then
                        if col = COLS - 1 then in_x <= '0'; else col <= col + 1; end if;
                    end if;
                else
                    sx <= sx + 1;
                end if;
            end if;
            if px_x < H_ACT and in_y = '1' then act_1 <= '1'; else act_1 <= '0'; end if;
            if ly = 0 then edge_1 <= '1'; else edge_1 <= '0'; end if;
            if ly = MID then mid_1 <= '1'; else mid_1 <= '0'; end if;

            lq   <= lab(to_integer(to_unsigned(strip, 2) & col(5 downto 0)));
            fx_2 <= fxp; fy_2 <= fy;
            if in_x = '1' and trow = '1' and col < 64 then t_2 <= '1'; else t_2 <= '0'; end if;
            act_2 <= act_1; edge_2 <= edge_1; mid_2 <= mid_1;

            c := unsigned(lq);
            if c < 32 or c > 127 then c := to_unsigned(32, 8); end if;
            fa := resize(c - 32, 7) & fy_2;
            g    <= TERM_FONT(to_integer(fa));
            fx_3 <= fx_2; t_3 <= t_2;
            act_3 <= act_2; edge_3 <= edge_2; mid_3 <= mid_2;

            txt_4 <= t_3 and g(7 - to_integer(fx_3));
            act_4 <= act_3; edge_4 <= edge_3; mid_4 <= mid_3;
            strip_4 <= strip;

            -- ---- trace, for the pixel AHEAD further on in the line ------------------------------
            -- g0: the pixel that far ahead
            xa := resize(px_x, 13) + AHEAD;
            if xa >= H_TOT then xa := xa - H_TOT; end if;
            xa_r <= xa;
            if xa < H_ACT then xin_r <= '1'; else xin_r <= '0'; end if;
            d_cm1 <= d_count - 1;
            -- g1: which sample. The newest is at the right edge
            back := to_unsigned(H_ACT - 1, 13) - xa_r;          -- samples back from the newest
            b_addr <= d_wp - 1 - back(AW - 1 downto 0);
            s_addr <= to_unsigned(strip, 2) & xa_r(10 downto 0);
            if d_spec = '1' then
                -- spectrum: every column has a height once there are spectra
                g_val1 <= xin_r and d_spok;
                if xa_r = 0 then g_new1 <= '1'; else g_new1 <= '0'; end if;
            else
                if xin_r = '1' and back < d_count then g_val1 <= '1'; else g_val1 <= '0'; end if;
                if xin_r = '1' and d_count /= 0 and back = d_cm1 then g_new1 <= '1'; else g_new1 <= '0'; end if;   -- the oldest one
            end if;
            -- g2: b_q
            g_val2 <= g_val1; g_new2 <= g_new1;
            -- g3: distance from the middle of the strip's range
            v := signed(b_q(32 * strip + 31 downto 32 * strip));
            diff <= v - d_cen(strip);
            g_val3 <= g_val2; g_new3 <= g_new2;
            s_q3 <= s_q;
            -- g4: in pixels
            shf <= shift_right(diff, to_integer(d_sh(strip)));
            g_val4 <= g_val3; g_new4 <= g_new3;
            s_q4 <= s_q3;
            -- g5: the line of the strip, kept inside it
            off := shf;
            if off > MID - 2 then
                y := 1;
            elsif off < -(SH - MID - 2) then
                y := SH - 2;
            else
                y := MID - to_integer(off);
            end if;
            if d_spec = '1' then
                y := to_integer(unsigned(s_q4(8 downto 0)));
                if y > SH - 2 then y := SH - 2; end if;
            end if;
            yy <= y;
            y := to_integer(unsigned(s_q4(18 downto 10)));
            if y > SH - 2 then y := SH - 2; end if;
            yy2 <= y;
            g_val5 <= g_val4; g_new5 <= g_new4;
            grid5 <= d_spec and g_val4 and s_q4(9);
            sp5   <= d_spec and g_val4;
            -- g6: lit from the sample before to this one
            if g_val5 = '1' then
                yprev <= yy;
            end if;
            lo := yy; hi := yy;
            if g_new5 = '0' then
                if yprev < yy then lo := yprev + 1; elsif yprev > yy then hi := yprev - 1; end if;
            end if;
            if g_val5 = '1' and ly >= lo and ly <= hi then lit <= '1'; else lit <= '0'; end if;
            if grid5 = '1' and ly mod 4 = 0 then grid6 <= '1'; else grid6 <= '0'; end if;
            -- the average curve of a spectrum, the same way
            if sp5 = '1' then yprev2 <= yy2; end if;
            lo := yy2; hi := yy2;
            if g_new5 = '0' then
                if yprev2 < yy2 then lo := yprev2 + 1; elsif yprev2 > yy2 then hi := yprev2 - 1; end if;
            end if;
            if sp5 = '1' and ly >= lo and ly <= hi then lit2 <= '1'; else lit2 <= '0'; end if;

            -- ---- g7 = stage 5: the colour ---------------------------------------------------------
            p := RGB_BACK;
            if txt_4 = '1' then
                p := RGB_TEXT;
            elsif lit2 = '1' then
                p := RGB_AVG;
            elsif lit = '1' then
                p := RGB_TRACE(strip_4);
            elsif grid6 = '1' then
                p := RGB_GRID;
            elsif edge_4 = '1' then
                p := RGB_EDGE;
            elsif mid_4 = '1' then
                p := RGB_MIDL;
            end if;
            rgb  <= p;
            area <= act_4;
        end if;
    end process;
end architecture rtl;
