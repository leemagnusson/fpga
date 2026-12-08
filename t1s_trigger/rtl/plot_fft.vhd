-- Spectrum for the plot (vga_plot): the last 1024 samples of one strip as a
-- log-log curve, one height per pixel column.
--
--   1  mean, lowest and highest of the 1024 samples
--   2  each sample less the mean, scaled so that the block fills 14 bits,
--      times a Hann window, into the FFT memory in bit-reversed order
--   3  radix-2 FFT in place, 10 passes of 512 butterflies (25-bit data, 18-bit
--      sines from a table of 1024, four multipliers)
--   4  per bin 1..511: magnitude as max + 3/8 min of |re|, |im| (within 0.6 dB),
--      then its log2 with four fraction bits: a number in steps of 0.376 dB
--   5  per pixel column: the bins it covers on a log axis from bin 1 at the
--      left to bin 512 at the right, the largest of them, as lines down from
--      the top with the strongest bin of all at the top (under the strip's
--      text) and 256 steps (96 dB) down to the bottom of the strip. A column that holds a decade of
--      frequency (kdec, kdec * 10, kdec * 100, in bins) is marked
--
-- Next to that latest spectrum there is a running average: per bin, of the log
-- magnitude (so of dB values, which sits about 2.5 dB under an average of
-- power for noise), moving an eighth of the way to each new spectrum. The two
-- curves share the reference at the top, the stronger of their peaks.
--
-- Absolute level is not kept: the curve hangs from its own peak. peak is the
-- bin of that peak (frequency = bin * sample rate / 1024).
--
-- The engine reads the plot's sample ring through rd_addr / rd_q (one clock)
-- and writes the column heights through sp_*.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity plot_fft is
    generic (
        W  : positive := 1920;          -- pixel columns
        SH : positive := 192;           -- strip height in pixels
        TOP : natural := 48             -- lines at the top of the strip left to its text
    );
    port (
        clk     : in  std_logic;
        start   : in  std_logic;                        -- pulse: work out strip
        strip   : in  unsigned(1 downto 0);
        first   : in  std_logic;                        -- the strip's first spectrum: the average starts from it
        wp      : in  unsigned(10 downto 0);            -- the ring: where the next sample goes
        kdec    : in  unsigned(15 downto 0);            -- lowest decade line, in bins, 6 fraction bits
        rd_addr : out unsigned(10 downto 0) := (others => '0');
        rd_q    : in  std_logic_vector(127 downto 0);
        busy    : out std_logic := '0';
        done    : out std_logic := '0';                 -- pulse
        peak    : out unsigned(9 downto 0) := (others => '0');
        sp_we   : out std_logic := '0';
        sp_addr : out unsigned(12 downto 0) := (others => '0');     -- strip & column
        sp_data : out std_logic_vector(18 downto 0) := (others => '0')  -- [18:10] average, [9] decade line, [8:0] latest: lines from the top
    );
end entity plot_fft;

architecture rtl of plot_fft is
    constant NP    : natural := 1024;
    constant DW   : natural := 25;

    -- sin(2 pi i / 1024) * 65535
    type t_tw is array (0 to NP - 1) of signed(17 downto 0);
    function make_tw return t_tw is
        variable r : t_tw;
    begin
        for i in 0 to NP - 1 loop
            r(i) := to_signed(integer(round(65535.0 * sin(MATH_2_PI * real(i) / real(NP)))), 18);
        end loop;
        return r;
    end function;
    constant TW : t_tw := make_tw;

    -- 2**(i / 32) * 1024
    type t_p2 is array (0 to 31) of unsigned(10 downto 0);
    function make_p2 return t_p2 is
        variable r : t_p2;
    begin
        for i in 0 to 31 loop
            r(i) := to_unsigned(integer(round(1024.0 * 2.0 ** (real(i) / 32.0))), 11);
        end loop;
        return r;
    end function;
    constant P2 : t_p2 := make_p2;

    -- log2(1 + i / 16) * 16
    type t_lg is array (0 to 15) of unsigned(3 downto 0);
    function make_lg return t_lg is
        variable r : t_lg;
    begin
        for i in 0 to 15 loop
            r(i) := to_unsigned(integer(round(16.0 * log2(1.0 + real(i) / 16.0))), 4);
        end loop;
        return r;
    end function;
    constant LG : t_lg := make_lg;

    -- columns per octave of the axis: 9 octaves (bin 1 to 512) over W columns, as a step of
    -- the exponent per column with 16 fraction bits
    constant ESTEP : natural := (9 * 65536) / W;

    function msb(v : unsigned) return natural is
    begin
        for i in v'high downto v'low loop
            if v(i) = '1' then return i; end if;
        end loop;
        return 0;
    end function;

    type t_fr is array (0 to NP - 1) of std_logic_vector(2 * DW - 1 downto 0);
    signal fr      : t_fr := (others => (others => '0'));
    signal f_we    : std_logic := '0';
    signal f_wa, f_ra : unsigned(9 downto 0) := (others => '0');
    signal f_wd, f_q : std_logic_vector(2 * DW - 1 downto 0) := (others => '0');
    type t_lm is array (0 to 511) of unsigned(8 downto 0);
    signal lm      : t_lm := (others => (others => '0'));
    signal l_we    : std_logic := '0';
    signal l_wa, l_ra : unsigned(8 downto 0) := (others => '0');
    signal l_wd, l_q : unsigned(8 downto 0) := (others => '0');
    signal tw_a, tw_b : unsigned(9 downto 0) := (others => '0');
    -- running average of the log magnitude, three more fraction bits; strip & bin
    type t_av is array (0 to 2047) of unsigned(11 downto 0);
    signal av      : t_av := (others => (others => '0'));
    signal av_we   : std_logic := '0';
    signal av_wa, av_ra : unsigned(10 downto 0) := (others => '0');
    signal av_wd, av_q : unsigned(11 downto 0) := (others => '0');
    signal first_r : std_logic := '0';
    signal lg_r    : unsigned(8 downto 0) := (others => '0');
    signal nav_r   : unsigned(11 downto 0) := (others => '0');
    signal amax, cmax2 : unsigned(8 downto 0) := (others => '0');
    signal tw_s, tw_c : signed(17 downto 0) := (others => '0');

    type t_st is (S_IDLE, A_RD, A_WAIT, A_ACC, A_END,
                  L_RD, L_WAIT, L_SUB, L_NORM, L_WIN, L_WR,
                  F_A, F_B, F_LA, F_LB, F_MUL, F_PUTA, F_PUTB,
                  M_RD, M_WAIT, M_ABS, M_MAG, M_LOG, M_AVG, M_AVG2,
                  C_K, C_K2, C_BIN, C_WAIT, C_MAX, C_OUT, S_DONE);
    signal st      : t_st := S_IDLE;
    signal sidx    : unsigned(1 downto 0) := "00";
    signal base    : unsigned(10 downto 0) := (others => '0');
    signal sn       : unsigned(10 downto 0) := (others => '0');
    signal v       : signed(31 downto 0) := (others => '0');
    signal sum     : signed(42 downto 0) := (others => '0');
    signal vmin, vmax, mean : signed(31 downto 0) := (others => '0');
    signal nshift  : natural range 0 to 32 := 0;
    signal d       : signed(32 downto 0) := (others => '0');
    signal x14     : signed(13 downto 0) := (others => '0');
    signal xw      : signed(31 downto 0) := (others => '0');
    -- FFT
    signal stage   : natural range 1 to 10 := 1;
    signal half    : unsigned(9 downto 0) := (others => '0');   -- butterflies per group
    signal kk, jj  : unsigned(10 downto 0) := (others => '0');
    signal ia, ib  : unsigned(9 downto 0) := (others => '0');
    signal ar, ai, br, bi : signed(DW - 1 downto 0) := (others => '0');
    signal p1, p2r, p3, p4 : signed(DW + 17 downto 0) := (others => '0');
    -- magnitude
    signal mx, mn  : unsigned(DW - 1 downto 0) := (others => '0');
    signal mag     : unsigned(DW + 1 downto 0) := (others => '0');
    signal lmax    : unsigned(8 downto 0) := (others => '0');
    signal kpk     : unsigned(9 downto 0) := (others => '0');
    -- columns
    signal col     : unsigned(11 downto 0) := (others => '0');
    signal eacc    : unsigned(19 downto 0) := (others => '0');   -- exponent of the next column's left edge
    signal kq, kq_n : unsigned(15 downto 0) := (others => '0');  -- bin at the column's left and right edge
    signal p2q     : unsigned(10 downto 0) := (others => '0');
    signal bin     : unsigned(9 downto 0) := (others => '0');
    signal cmax    : unsigned(8 downto 0) := (others => '0');
    signal dec1, dec2 : unsigned(22 downto 0) := (others => '0');
begin
    process (clk)
    begin
        if rising_edge(clk) then
            if f_we = '1' then fr(to_integer(f_wa)) <= f_wd; end if;
            f_q <= fr(to_integer(f_ra));
            if l_we = '1' then lm(to_integer(l_wa)) <= l_wd; end if;
            l_q <= lm(to_integer(l_ra));
            if av_we = '1' then av(to_integer(av_wa)) <= av_wd; end if;
            av_q <= av(to_integer(av_ra));
            tw_s <= TW(to_integer(tw_a));
            tw_c <= TW(to_integer(tw_b));
        end if;
    end process;

    process (clk)
        variable w32  : std_logic_vector(31 downto 0);
        variable rng  : unsigned(32 downto 0);
        variable dx   : signed(44 downto 0);
        variable hann : signed(17 downto 0);
        variable rev  : unsigned(9 downto 0);
        variable tr, ti : signed(DW - 1 downto 0);
        variable a_r, a_i : unsigned(DW - 1 downto 0);
        variable m    : natural range 0 to 31;
        variable fracb : unsigned(3 downto 0);
        variable lgv   : unsigned(8 downto 0);
        variable ei   : natural range 0 to 15;
        variable k32  : unsigned(31 downto 0);
        variable diff : unsigned(8 downto 0);
        variable y, y2 : unsigned(17 downto 0);
        variable ref  : unsigned(8 downto 0);
        variable nav  : unsigned(11 downto 0);
        variable dav  : signed(13 downto 0);
        variable hit  : boolean;
        variable kd   : unsigned(22 downto 0);
    begin
        if rising_edge(clk) then
            done <= '0'; f_we <= '0'; l_we <= '0'; sp_we <= '0'; av_we <= '0';

            -- the strip's word of the sample read
            w32 := rd_q(31 downto 0);
            for i in 0 to 3 loop
                if sidx = i then w32 := rd_q(32 * i + 31 downto 32 * i); end if;
            end loop;

            case st is
                when S_IDLE =>
                    busy <= '0';
                    if start = '1' then
                        busy <= '1';
                        sidx <= strip;
                        first_r <= first;
                        base <= wp - to_unsigned(NP, 11);
                        sn    <= (others => '0');
                        sum  <= (others => '0');
                        st   <= A_RD;
                    end if;

                -- ---- 1: mean and range ---------------------------------------------------
                when A_RD =>
                    rd_addr <= base + sn;
                    st <= A_WAIT;
                when A_WAIT =>
                    st <= A_ACC;
                when A_ACC =>
                    v   <= signed(w32);
                    sum <= sum + resize(signed(w32), 43);
                    if sn = 0 or signed(w32) < vmin then vmin <= signed(w32); end if;
                    if sn = 0 or signed(w32) > vmax then vmax <= signed(w32); end if;
                    if sn = NP - 1 then st <= A_END; else sn <= sn + 1; st <= A_RD; end if;
                when A_END =>
                    mean   <= sum(41 downto 10);
                    rng    := unsigned(resize(vmax, 33) - resize(vmin, 33));
                    nshift <= msb(rng);
                    sn      <= (others => '0');
                    st     <= L_RD;

                -- ---- 2: windowed samples into the FFT memory --------------------------------
                when L_RD =>
                    rd_addr <= base + sn;
                    tw_b    <= sn(9 downto 0) + 256;         -- cos(2 pi sn / NP)
                    st <= L_WAIT;
                when L_WAIT =>
                    st <= L_SUB;
                when L_SUB =>
                    d  <= resize(signed(w32), 33) - resize(mean, 33);
                    st <= L_NORM;
                when L_NORM =>                              -- |d| < 2**(nshift + 1): bring it to 14 bits
                    dx  := shift_right(shift_left(resize(d, 45), 12), nshift);
                    x14 <= dx(13 downto 0);
                    st  <= L_WIN;
                when L_WIN =>
                    hann := to_signed(32768, 18) - shift_right(tw_c, 1);    -- (1 - cos) / 2, times 65536
                    xw   <= x14 * hann;
                    st   <= L_WR;
                when L_WR =>
                    for i in 0 to 9 loop
                        rev(i) := sn(9 - i);
                    end loop;
                    f_we <= '1'; f_wa <= rev;
                    f_wd <= std_logic_vector(resize(xw(29 downto 16), DW)) & std_logic_vector(to_signed(0, DW));
                    if sn = NP - 1 then
                        stage <= 1; half <= to_unsigned(1, 10);
                        kk <= (others => '0'); jj <= (others => '0');
                        st <= F_A;
                    else
                        sn <= sn + 1;
                        st <= L_RD;
                    end if;

                -- ---- 3: butterflies ------------------------------------------------------------
                when F_A =>
                    ia   <= kk(9 downto 0) + jj(9 downto 0);
                    ib   <= kk(9 downto 0) + jj(9 downto 0) + half;
                    f_ra <= kk(9 downto 0) + jj(9 downto 0);
                    tw_a <= shift_left(jj(9 downto 0), 10 - stage);             -- sin
                    tw_b <= shift_left(jj(9 downto 0), 10 - stage) + 256;       -- cos
                    st <= F_B;
                when F_B =>
                    f_ra <= ib;
                    st <= F_LA;
                when F_LA =>
                    ar <= signed(f_q(2 * DW - 1 downto DW)); ai <= signed(f_q(DW - 1 downto 0));
                    st <= F_LB;
                when F_LB =>
                    br <= signed(f_q(2 * DW - 1 downto DW)); bi <= signed(f_q(DW - 1 downto 0));
                    st <= F_MUL;
                when F_MUL =>                               -- (cos - i sin) * (br + i bi)
                    p1  <= tw_c * br;
                    p2r <= tw_s * bi;
                    p3  <= tw_c * bi;
                    p4  <= tw_s * br;
                    st <= F_PUTA;
                when F_PUTA =>
                    tr := resize(shift_right(p1 + p2r, 16), DW);
                    ti := resize(shift_right(p3 - p4, 16), DW);
                    f_we <= '1'; f_wa <= ia;
                    f_wd <= std_logic_vector(ar + tr) & std_logic_vector(ai + ti);
                    -- (the difference goes out in the next clock from the same products)
                    br <= ar - tr; bi <= ai - ti;
                    st <= F_PUTB;
                when F_PUTB =>
                    f_we <= '1'; f_wa <= ib;
                    f_wd <= std_logic_vector(br) & std_logic_vector(bi);
                    st <= F_A;
                    if jj + 1 = half then
                        jj <= (others => '0');
                        if kk + shift_left(resize(half, 11), 1) >= NP then
                            kk <= (others => '0');
                            if stage = 10 then
                                sn <= to_unsigned(1, 11);
                                lmax <= (others => '0'); kpk <= to_unsigned(1, 10); amax <= (others => '0');
                                st <= M_RD;
                            else
                                stage <= stage + 1;
                                half  <= shift_left(half, 1);
                            end if;
                        else
                            kk <= kk + shift_left(resize(half, 11), 1);
                        end if;
                    else
                        jj <= jj + 1;
                    end if;

                -- ---- 4: log magnitude of bins 1..511 ---------------------------------------------
                when M_RD =>
                    f_ra <= sn(9 downto 0);
                    av_ra <= sidx & sn(8 downto 0);
                    st <= M_WAIT;
                when M_WAIT =>
                    st <= M_ABS;
                when M_ABS =>
                    a_r := unsigned(abs(signed(f_q(2 * DW - 1 downto DW))));
                    a_i := unsigned(abs(signed(f_q(DW - 1 downto 0))));
                    if a_r > a_i then mx <= a_r; mn <= a_i; else mx <= a_i; mn <= a_r; end if;
                    st <= M_MAG;
                when M_MAG =>
                    mag <= resize(mx, DW + 2) + shift_right(resize(mn, DW + 2), 2) + shift_right(resize(mn, DW + 2), 3);
                    st <= M_LOG;
                when M_LOG =>
                    if mag = 0 then
                        lgv := (others => '0');
                    else
                        m := msb(mag);
                        if m >= 4 then
                            fracb := resize(shift_right(mag, m - 4), 4);
                        else
                            fracb := resize(shift_left(mag, 4 - m), 4);
                        end if;
                        lgv := to_unsigned(m * 16, 9) + LG(to_integer(fracb));
                    end if;
                    lg_r <= lgv;
                    st <= M_AVG;
                when M_AVG =>                               -- into the memories, and the running average
                    lgv := lg_r;
                    l_we <= '1'; l_wa <= sn(8 downto 0); l_wd <= lgv;
                    if lgv > lmax then lmax <= lgv; kpk <= sn(9 downto 0); end if;
                    if first_r = '1' then
                        nav := lgv & "000";
                    else
                        dav := signed(resize(lgv & "000", 14)) - signed(resize(av_q, 14));
                        nav := unsigned(resize(signed(resize(av_q, 14)) + shift_right(dav, 3), 12));
                    end if;
                    nav_r <= nav;
                    st <= M_AVG2;
                when M_AVG2 =>
                    av_we <= '1'; av_wa <= sidx & sn(8 downto 0); av_wd <= nav_r;
                    if nav_r(11 downto 3) > amax then amax <= nav_r(11 downto 3); end if;
                    if sn = NP / 2 - 1 then
                        col  <= (others => '0');
                        kq   <= to_unsigned(64, 16);            -- bin 1.0
                        eacc <= to_unsigned(ESTEP, 20);
                        dec1 <= shift_left(resize(kdec, 23), 3) + shift_left(resize(kdec, 23), 1);
                        st   <= C_K;
                    else
                        sn <= sn + 1;
                        st <= M_RD;
                    end if;

                -- ---- 5: columns ---------------------------------------------------------------------
                when C_K =>                                 -- the bin at the right edge of the column: 2**eacc
                    dec2 <= shift_left(dec1, 3) + shift_left(dec1, 1);
                    p2q  <= P2(to_integer(eacc(15 downto 11)));
                    st   <= C_K2;
                when C_K2 =>
                    ei  := to_integer(eacc(19 downto 16));
                    k32 := shift_left(resize(p2q, 32), ei);         -- 10 fraction bits
                    kq_n <= resize(shift_right(k32, 4), 16);        -- 6 fraction bits
                    bin  <= kq(15 downto 6);
                    cmax <= (others => '0'); cmax2 <= (others => '0');
                    st   <= C_BIN;
                when C_BIN =>
                    l_ra <= bin(8 downto 0);
                    av_ra <= sidx & bin(8 downto 0);
                    st <= C_WAIT;
                when C_WAIT =>
                    st <= C_MAX;
                when C_MAX =>
                    if l_q > cmax then cmax <= l_q; end if;
                    if av_q(11 downto 3) > cmax2 then cmax2 <= av_q(11 downto 3); end if;
                    if bin + 1 < kq_n(15 downto 6) and bin < NP / 2 - 1 then
                        bin <= bin + 1;
                        st <= C_BIN;
                    else
                        st <= C_OUT;
                    end if;
                when C_OUT =>
                    if amax > lmax then ref := amax; else ref := lmax; end if;
                    diff := ref - cmax;
                    y := diff * to_unsigned(SH - TOP, 9);           -- 256 steps for the strip below its text
                    y := shift_right(y, 8) + TOP + 1;
                    if y > SH - 2 then y := to_unsigned(SH - 2, 18); end if;
                    diff := ref - cmax2;
                    y2 := diff * to_unsigned(SH - TOP, 9);
                    y2 := shift_right(y2, 8) + TOP + 1;
                    if y2 > SH - 2 then y2 := to_unsigned(SH - 2, 18); end if;
                    sp_data(18 downto 10) <= std_logic_vector(y2(8 downto 0));
                    hit := false;
                    for i in 0 to 2 loop
                        case i is
                            when 0 => kd := resize(kdec, 23);
                            when 1 => kd := dec1;
                            when others => kd := dec2;
                        end case;
                        if kd >= resize(kq, 23) and kd < resize(kq_n, 23) then hit := true; end if;
                    end loop;
                    sp_we   <= '1';
                    sp_addr <= sidx & col(10 downto 0);
                    sp_data(8 downto 0) <= std_logic_vector(y(8 downto 0));
                    if hit then sp_data(9) <= '1'; else sp_data(9) <= '0'; end if;
                    kq   <= kq_n;
                    eacc <= eacc + ESTEP;
                    if col = W - 1 then
                        st <= S_DONE;
                    else
                        col <= col + 1;
                        st <= C_K;
                    end if;

                when S_DONE =>
                    peak <= kpk;
                    done <= '1';
                    st   <= S_IDLE;
            end case;
        end if;
    end process;
end architecture rtl;
