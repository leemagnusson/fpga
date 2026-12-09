-- Text screen for the terminal: COLS x ROWS characters of the 8 x 16 font
-- (term_font_pkg), each font pixel S x S screen pixels, S chosen so that
-- COLS columns fill the width (640: 1, 1280: 2, 1920: 3).
--
-- The text memory is written by the terminal (clk) and read here (pclk). It
-- holds 32 rows of 128; the terminal scrolls by moving the row shown at the
-- top (top_row), so nothing is ever copied.
--
-- rgb is valid five clocks after px_x / px_y, like the other overlay
-- (vga_rally).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.term_font_pkg.all;

entity vga_term is
    generic (
        H_ACT : positive := 1920;
        V_ACT : positive := 1080;
        ROWS  : positive := 22;
        COLS  : positive := 80
    );
    port (
        -- terminal side
        clk      : in  std_logic;
        scr_we   : in  std_logic;
        scr_addr : in  std_logic_vector(11 downto 0);
        scr_data : in  std_logic_vector(7 downto 0);
        top_row  : in  std_logic_vector(4 downto 0);
        cur_row  : in  std_logic_vector(4 downto 0);
        cur_col  : in  std_logic_vector(6 downto 0);
        -- picture side
        pclk     : in  std_logic;
        px_x     : in  unsigned(11 downto 0);
        px_y     : in  unsigned(11 downto 0);
        px_frame : in  std_logic;
        rgb      : out std_logic_vector(11 downto 0) := (others => '0')
    );
end entity vga_term;

architecture rtl of vga_term is
    constant S  : positive := H_ACT / (COLS * 8);
    constant X0 : natural := (H_ACT - COLS * 8 * S) / 2;
    constant Y0 : natural := (V_ACT - ROWS * 16 * S) / 2;

    subtype t_rgb is std_logic_vector(11 downto 0);
    constant RGB_BACK : t_rgb := x"012";
    constant RGB_TEXT : t_rgb := x"BFC";
    constant RGB_CURS : t_rgb := x"FD0";

    type t_ram is array (0 to 4095) of std_logic_vector(7 downto 0);
    signal ram : t_ram := (others => x"20");

    -- values from the terminal, taken once they read the same twice
    signal x1, x2, xs : std_logic_vector(16 downto 0) := (others => '0');
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of x1 : signal is "TRUE";
    signal blink    : unsigned(5 downto 0) := (others => '0');

    -- stage 1: where the pixel is in the text
    signal in_x, in_y : std_logic := '0';
    signal col      : unsigned(6 downto 0) := (others => '0');
    signal row      : unsigned(4 downto 0) := (others => '0');
    signal fx       : unsigned(2 downto 0) := (others => '0');
    signal fy       : unsigned(3 downto 0) := (others => '0');
    signal sx, sy   : natural range 0 to S - 1 := 0;
    signal raddr    : unsigned(11 downto 0);
    -- stage 2
    signal q        : std_logic_vector(7 downto 0) := x"20";
    signal fx_2     : unsigned(2 downto 0) := (others => '0');
    signal fy_2     : unsigned(3 downto 0) := (others => '0');
    signal act_2, cur_2 : std_logic := '0';
    -- stage 3
    signal g        : std_logic_vector(7 downto 0) := (others => '0');
    signal fx_3     : unsigned(2 downto 0) := (others => '0');
    signal act_3, cur_3 : std_logic := '0';
    -- stage 4
    signal rgb_4    : t_rgb := (others => '0');
begin
    assert S >= 1 and ROWS * 16 * S <= V_ACT report "vga_term: the text does not fit the screen" severity failure;

    process (clk)
    begin
        if rising_edge(clk) then
            if scr_we = '1' then
                ram(to_integer(unsigned(scr_addr))) <= scr_data;
            end if;
        end if;
    end process;

    raddr <= (unsigned(xs(16 downto 12)) + row) & col;

    process (pclk)
        variable c  : unsigned(7 downto 0);
        variable fa : unsigned(10 downto 0);
    begin
        if rising_edge(pclk) then
            x1 <= top_row & cur_row & cur_col;
            x2 <= x1;
            if px_frame = '1' then
                if x1 = x2 then xs <= x2; end if;
                blink <= blink + 1;
            end if;

            -- ---- stage 1 ---------------------------------------------------------------
            if px_x = X0 then
                in_x <= '1'; col <= (others => '0'); fx <= (others => '0'); sx <= 0;
            elsif in_x = '1' then
                if sx = S - 1 then
                    sx <= 0;
                    fx <= fx + 1;
                    if fx = 7 then
                        if col = COLS - 1 then in_x <= '0'; else col <= col + 1; end if;
                    end if;
                else
                    sx <= sx + 1;
                end if;
            end if;
            if px_x = 0 then
                if px_y = Y0 then
                    in_y <= '1'; row <= (others => '0'); fy <= (others => '0'); sy <= 0;
                elsif px_y = 0 then
                    in_y <= '0';
                elsif in_y = '1' then
                    if sy = S - 1 then
                        sy <= 0;
                        fy <= fy + 1;
                        if fy = 15 then
                            if row = ROWS - 1 then in_y <= '0'; else row <= row + 1; end if;
                        end if;
                    else
                        sy <= sy + 1;
                    end if;
                end if;
            end if;

            -- ---- stage 2: the character ----------------------------------------------
            q     <= ram(to_integer(raddr));
            fx_2  <= fx; fy_2 <= fy;
            act_2 <= in_x and in_y;
            if row = unsigned(xs(11 downto 7)) and col = unsigned(xs(6 downto 0)) then cur_2 <= '1'; else cur_2 <= '0'; end if;

            -- ---- stage 3: its row of dots ---------------------------------------------
            c := unsigned(q);
            if c < 32 or c > 127 then c := to_unsigned(32, 8); end if;
            fa := resize(c - 32, 7) & fy_2;
            g     <= TERM_FONT(to_integer(fa));
            fx_3  <= fx_2;
            act_3 <= act_2; cur_3 <= cur_2;

            -- ---- stage 4: the dot ------------------------------------------------------
            rgb_4 <= RGB_BACK;
            if act_3 = '1' then
                if cur_3 = '1' and blink(4) = '0' then
                    if g(7 - to_integer(fx_3)) = '1' then rgb_4 <= RGB_BACK; else rgb_4 <= RGB_CURS; end if;
                elsif g(7 - to_integer(fx_3)) = '1' then
                    rgb_4 <= RGB_TEXT;
                end if;
            end if;
            rgb <= rgb_4;
        end if;
    end process;
end architecture rtl;
