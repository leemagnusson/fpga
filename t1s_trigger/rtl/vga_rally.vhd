-- Easter egg for the VGA status screen: "Joint Rally", a bat-and-ball game
-- played with motor joints. Everything is in this file: finding the motors
-- on the bus, turning a joint angle into a bat position, the game, the
-- picture.
--
-- When it shows. All 16 switches up, and at least one motor sending its
-- MotorStatus message more than 60 times a second. One motor plays the
-- left bat against the machine; with two, the first one seen plays left
-- and the second right. Take a switch down, or stop the motors, and the
-- status screen is back.
--
-- MotorStatus on the wire (obot motor_messages.h, 64 bytes, little endian;
-- joint_position is the float at byte 12):
--   CAN FD     11-bit identifier 0x180 + node (mailbox 3 in bits 10..7), 64 data bytes
--   10BASE-T1S frame octets 20, 21 = 0x01, 0x80 + node; the 64 bytes follow from octet 24
-- Only frames the decoder passed as good are used.
--
-- Bat position. The float is turned into 1/1024 rad (a shift of the mantissa
-- by the exponent, one place per clock). The angle of the first message
-- after the game starts is the middle of the court; half a radian either
-- way is the full travel (TRAVEL_RAD). A larger angle moves the bat up.
--
-- The game runs once per video frame: ball in 1/16 pixel steps, bounces
-- off the top and bottom rails, comes off a bat faster and at an angle set
-- by where it was hit, and is a point for the other side when it gets
-- past. First to nine, then it starts again.
--
-- Clock domains: the bus side runs on clk, the game and the picture on the
-- pixel clock. The few values that cross (bat positions, who plays) change
-- slowly; the pixel side takes them when it has read the same value twice.
--
-- rgb is valid five clocks after px_x / px_y (as vga_status expects).
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.oled_font_pkg.all;

entity vga_rally is
    generic (
        H_ACT    : positive := 1920;
        V_ACT    : positive := 1080;
        SCALE    : positive := 4;                -- the mode's font scale: sets the sizes
        FPS      : positive := 60;
        WIN_CLKS : positive := 50_000_000;       -- clk cycles in which messages are counted: half a second
        MIN_MSGS : positive := 31;               -- messages in that time for a motor to count: more than 60 a second
        ANG_OFS  : natural  := 12                -- byte of joint_position in MotorStatus
    );
    port (
        -- bus side
        clk         : in  std_logic;
        sw          : in  std_logic_vector(15 downto 0);
        mode_can    : in  std_logic;
        byte        : in  std_logic_vector(7 downto 0);   -- data bytes of the frame on the bus ...
        byte_stb    : in  std_logic;                      -- ... one pulse each
        frame_start : in  std_logic;                      -- the data starts again from byte 0 (CAN SOF, T1S SFD)
        frame_ok    : in  std_logic;                      -- the frame ended and was good
        can_id      : in  std_logic_vector(10 downto 0);  -- its identifier (CAN)
        can_ide     : in  std_logic;                      -- which is a 29-bit one
        -- picture side
        pclk        : in  std_logic;
        px_x        : in  unsigned(11 downto 0);
        px_y        : in  unsigned(11 downto 0);
        px_frame    : in  std_logic;                      -- one pulse per frame, in the vertical blanking
        rgb         : out std_logic_vector(11 downto 0) := (others => '0');
        on_o        : out std_logic := '0'                -- show the game instead of the status screen
    );
end entity vga_rally;

architecture rtl of vga_rally is
    function imax(a, b : integer) return integer is
    begin
        if a > b then return a; else return b; end if;
    end function;

    -- ---- sizes, in pixels ------------------------------------------------------------
    constant RAIL   : natural := 2 * SCALE;              -- rails along the top and bottom
    constant BAT_W  : natural := 3 * SCALE;
    constant BAT_X  : natural := 6 * SCALE;              -- distance of a bat from its end of the court
    constant BAT_HH : natural := V_ACT / 12;             -- half the height of a bat
    constant BALL_R : natural := 2 * SCALE + 1;          -- the ball is a diamond of this radius
    constant Y_MIN  : natural := RAIL + BALL_R;          -- where the centre of the ball can be
    constant Y_MAX  : natural := V_ACT - RAIL - BALL_R - 1;
    constant X_L    : natural := BAT_X + BAT_W + BALL_R; -- ball centre when it touches a bat
    constant X_R    : natural := H_ACT - BAT_X - BAT_W - BALL_R - 1;
    constant BAT_MIN : natural := RAIL + BAT_HH;         -- where the centre of a bat can be
    constant BAT_MAX : natural := V_ACT - RAIL - BAT_HH - 1;
    constant TRAVEL  : natural := BAT_MAX - BAT_MIN;     -- pixels of bat travel, for one radian (+-0.5 rad)
    -- speeds per frame, ball in 1/16 pixel
    constant VX0    : natural := (H_ACT / 8) * 60 / FPS; -- two seconds across the court
    constant VX_MAX : natural := 2 * VX0;
    constant VX_INC : natural := imax(VX0 / 16, 1);
    constant VY_MAX : natural := VX0;
    constant CPU_V  : natural := imax((V_ACT * 60) / (FPS * 110), 1);
    constant PAUSE  : natural := FPS;                    -- frames before a serve

    -- text: font pixels are 2**SH screen pixels, characters sit in cells of 8 font pixels
    function big_sh return natural is
    begin
        if SCALE >= 3 then return 4; else return 3; end if;
    end function;
    constant SH_BIG : natural := big_sh;                 -- the score
    constant SH_TXT : natural := big_sh - 2;             -- the words
    constant N_BOX  : natural := 5;
    type t_box is record
        x0, y0 : natural;
        n      : natural;                                -- characters
        sh     : natural;
    end record;
    type t_boxes is array (0 to N_BOX - 1) of t_box;
    constant TITLE : string := "JOINT RALLY";
    constant BOXES : t_boxes := (
        0 => (H_ACT / 2 - (TITLE'length * 8 * 2**SH_TXT) / 2 + 2**SH_TXT, 3 * RAIL, TITLE'length, SH_TXT),
        1 => (H_ACT / 4 - (5 * 2**SH_BIG) / 2, V_ACT / 2 - (7 * 2**SH_BIG) / 2, 1, SH_BIG),          -- left score
        2 => ((3 * H_ACT) / 4 - (5 * 2**SH_BIG) / 2, V_ACT / 2 - (7 * 2**SH_BIG) / 2, 1, SH_BIG),    -- right score
        3 => (H_ACT / 4 - (7 * 8 * 2**SH_TXT) / 2, V_ACT - 3 * RAIL - 7 * 2**SH_TXT, 7, SH_TXT),     -- who plays left
        4 => ((3 * H_ACT) / 4 - (7 * 8 * 2**SH_TXT) / 2, V_ACT - 3 * RAIL - 7 * 2**SH_TXT, 7, SH_TXT));
    type t_chars is array (natural range <>) of t_char;
    function text(s : string) return t_chars is
        variable r : t_chars(0 to 15) := (others => ch(' '));
    begin
        for i in s'range loop
            r(i - s'low) := ch(s(i));
        end loop;
        return r;
    end function;
    constant T_TITLE : t_chars(0 to 15) := text(TITLE);
    constant T_NODE  : t_chars(0 to 15) := text("NODE   ");
    constant T_CPU   : t_chars(0 to 15) := text("MACHINE");

    subtype t_rgb is std_logic_vector(11 downto 0);
    constant RGB_COURT : t_rgb := x"013";
    constant RGB_RAIL  : t_rgb := x"0AC";
    constant RGB_NET   : t_rgb := x"135";
    constant RGB_BALL  : t_rgb := x"FB0";
    constant RGB_LEFT  : t_rgb := x"2E4";
    constant RGB_RIGHT : t_rgb := x"F4A";
    constant RGB_CPU   : t_rgb := x"8AC";
    constant RGB_SCORE : t_rgb := x"247";
    constant RGB_TEXT  : t_rgb := x"7AD";

    -- =================================================================================
    -- bus side (clk)
    -- =================================================================================
    signal bi        : unsigned(7 downto 0) := (others => '0');     -- data byte number, stops at 255
    signal ang       : std_logic_vector(31 downto 0) := (others => '0');
    signal t_hi, t_lo : std_logic := '0';
    signal t_nd      : std_logic_vector(6 downto 0) := (others => '0');
    signal msg       : std_logic := '0';                            -- a MotorStatus: its node and angle
    signal msg_node  : std_logic_vector(6 downto 0) := (others => '0');
    signal msg_ang   : std_logic_vector(31 downto 0) := (others => '0');

    -- the two motors that play
    type t_node2 is array (0 to 1) of std_logic_vector(6 downto 0);
    type t_cnt2  is array (0 to 1) of unsigned(7 downto 0);
    type t_q2    is array (0 to 1) of signed(19 downto 0);
    type t_y2    is array (0 to 1) of unsigned(11 downto 0);
    signal s_node  : t_node2 := (others => (others => '0'));
    signal s_used, s_active, s_zero : std_logic_vector(1 downto 0) := "00";
    signal s_cnt   : t_cnt2 := (others => (others => '0'));
    signal s_q0    : t_q2 := (others => (others => '0'));           -- angle that is the middle of the court
    signal s_y     : t_y2 := (others => to_unsigned(V_ACT / 2, 12));
    signal wcnt    : natural range 0 to WIN_CLKS - 1 := 0;
    signal game_en, game_en_d : std_logic := '0';

    -- float to 1/1024 rad, then to a bat position
    type t_cv is (CV_IDLE, CV_SHIFT, CV_SIGN, CV_DIFF, CV_MUL, CV_ADD, CV_PUT);
    signal cv      : t_cv := CV_IDLE;
    signal cv_sl   : natural range 0 to 1 := 0;
    signal cv_m    : unsigned(23 downto 0) := (others => '0');
    signal cv_n    : unsigned(7 downto 0) := (others => '0');
    signal cv_neg  : std_logic := '0';
    signal cv_q    : signed(19 downto 0) := (others => '0');
    signal cv_d    : signed(11 downto 0) := (others => '0');        -- from the middle, held to +-1 rad
    signal cv_p    : signed(23 downto 0) := (others => '0');
    signal cv_y    : signed(13 downto 0) := (others => '0');

    -- what the picture side needs: left and right bat, who they are
    signal x_bus   : std_logic_vector(39 downto 0) := (others => '0');

    -- =================================================================================
    -- picture side (pclk)
    -- =================================================================================
    signal x1, x2, xs : std_logic_vector(39 downto 0) := (others => '0');
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of x1 : signal is "TRUE";
    signal on_s, two_s : std_logic := '0';
    signal ly_s, ry_s : unsigned(11 downto 0) := to_unsigned(V_ACT / 2, 12);
    signal ln_s, rn_s : std_logic_vector(6 downto 0) := (others => '0');

    -- the game
    signal bx, by   : signed(17 downto 0) := (others => '0');       -- ball centre, 1/16 pixel
    signal vx, vy   : signed(12 downto 0) := (others => '0');
    signal sc_l, sc_r : unsigned(3 downto 0) := (others => '0');
    signal cpu_y    : unsigned(11 downto 0) := to_unsigned(V_ACT / 2, 12);
    signal rbat_y   : unsigned(11 downto 0) := to_unsigned(V_ACT / 2, 12);
    signal wait_f   : natural range 0 to 255 := PAUSE;              -- frames until the serve
    signal serve_l  : std_logic := '0';                             -- serve towards the left
    signal missed   : std_logic := '0';                             -- the ball is past a bat
    signal lfsr     : unsigned(7 downto 0) := x"5A";
    signal step     : natural range 0 to 15 := 0;
    signal on_d     : std_logic := '0';
    -- worked out ahead for the steps of the game (see there)
    signal bat_h, aim_h, cpu_hi, cpu_lo : unsigned(11 downto 0) := (others => '0');
    signal byp_h, off_h : signed(12 downto 0) := (others => '0');
    signal hit_h, atl_h, atr_h, outl_h, outr_h, up_h, dn_h : std_logic := '0';
    signal vxl_h, vxr_h, vyc_h : signed(12 downto 0) := (others => '0');
    signal nvy_h    : signed(13 downto 0) := (others => '0');

    -- pixel pipeline
    signal dx_1, dy_1 : unsigned(11 downto 0) := (others => '0');
    signal rail_1, net_1, lbat_1, rbat_1 : std_logic := '0';
    signal rail_2, net_2, lbat_2, rbat_2, ball_2 : std_logic := '0';
    signal rail_3, net_3, lbat_3, rbat_3, ball_3 : std_logic := '0';
    signal rail_4, net_4, lbat_4, rbat_4, ball_4 : std_logic := '0';
    type t_fr is array (0 to N_BOX - 1) of natural range 0 to 7;
    type t_fx is array (0 to N_BOX - 1) of natural range 0 to 127;
    signal yin, xin_1 : std_logic_vector(N_BOX - 1 downto 0) := (others => '0');
    signal yfr     : t_fr := (others => 0);
    signal fx_1    : t_fx := (others => 0);
    signal tin_2, tin_3, tin_4 : std_logic := '0';
    signal tbox_2, tbox_3, tbox_4 : natural range 0 to N_BOX - 1 := 0;
    signal tci_2   : natural range 0 to 15 := 0;
    signal tfc_2, tfc_3, tfc_4 : natural range 0 to 7 := 0;
    signal tfr_2, tfr_3 : natural range 0 to 7 := 0;
    signal char_3  : t_char := 0;
    signal glyph_4 : std_logic_vector(4 downto 0) := (others => '0');
begin
    assert ch('0') = 0 and ch('F') = 15 report "vga_rally: digits must be font codes 0..15" severity failure;
    assert V_ACT >= 240 and H_ACT >= 320 report "vga_rally: court too small" severity failure;

    -- =================================================================================
    -- bus side: MotorStatus messages, two motors, their angles as bat positions
    -- =================================================================================
    process (clk)
        variable base  : natural range 0 to 255;
        variable ok    : boolean;
        variable node  : std_logic_vector(6 downto 0);
        variable sl    : natural range 0 to 1;
        variable take  : boolean;
        variable e     : unsigned(7 downto 0);
        variable d     : signed(20 downto 0);
    begin
        if rising_edge(clk) then
            -- ---- pick the message out of the byte stream -----------------------------------
            if mode_can = '1' then base := 0; else base := 24; end if;
            if frame_start = '1' then
                bi <= (others => '0');
                t_hi <= '0'; t_lo <= '0';
            elsif byte_stb = '1' then
                if bi = 20 and byte = x"01" then t_hi <= '1'; end if;
                if bi = 21 then t_lo <= byte(7); t_nd <= byte(6 downto 0); end if;
                for k in 0 to 3 loop
                    if bi = base + ANG_OFS + k then ang(8 * k + 7 downto 8 * k) <= byte; end if;
                end loop;
                if bi /= 255 then bi <= bi + 1; end if;
            end if;
            msg <= '0';
            if frame_ok = '1' then
                if mode_can = '1' then
                    ok   := can_ide = '0' and can_id(10 downto 7) = "0011" and bi = 64;
                    node := can_id(6 downto 0);
                else
                    ok   := t_hi = '1' and t_lo = '1' and bi >= 24 + 64;
                    node := t_nd;
                end if;
                if ok then
                    msg <= '1'; msg_node <= node; msg_ang <= ang;
                end if;
            end if;

            -- ---- who plays: the first two nodes heard from, while they keep sending -----------
            take := false;
            sl   := 0;
            if msg = '1' then
                if s_used(0) = '1' and s_node(0) = msg_node then take := true; sl := 0;
                elsif s_used(1) = '1' and s_node(1) = msg_node then take := true; sl := 1;
                elsif s_used(0) = '0' then take := true; sl := 0;
                elsif s_used(1) = '0' then take := true; sl := 1;
                end if;
                if take then
                    if s_used(sl) = '0' then
                        s_used(sl) <= '1'; s_node(sl) <= msg_node; s_zero(sl) <= '1';
                    end if;
                    if s_cnt(sl) /= 255 then s_cnt(sl) <= s_cnt(sl) + 1; end if;
                end if;
            end if;
            if wcnt = WIN_CLKS - 1 then
                wcnt <= 0;
                for i in 0 to 1 loop
                    if s_cnt(i) >= MIN_MSGS then s_active(i) <= '1'; else s_active(i) <= '0'; end if;
                    if s_cnt(i) = 0 then s_used(i) <= '0'; end if;        -- gone: someone else can have the bat
                    s_cnt(i) <= (others => '0');
                end loop;
            else
                wcnt <= wcnt + 1;
            end if;

            if sw = x"FFFF" and s_active /= "00" then game_en <= '1'; else game_en <= '0'; end if;
            game_en_d <= game_en;
            if game_en = '1' and game_en_d = '0' then
                s_zero <= "11";                     -- a new game: where the joints are now is the middle
            end if;

            -- ---- the angle of that message as a bat position -------------------------------
            -- float = 1.m * 2**(e - 127); in 1/1024 rad that is the 24-bit 1.m shifted right
            -- by 140 - e. Past +-512 rad the bat just stays at its end.
            case cv is
                when CV_IDLE =>
                    if msg = '1' and take then
                        e      := unsigned(msg_ang(30 downto 23));
                        cv_sl  <= sl;
                        cv_m   <= unsigned('1' & msg_ang(22 downto 0));
                        cv_neg <= msg_ang(31);
                        if e = 255 then
                            null;                   -- not a number: leave the bat where it is
                        elsif e > 135 then
                            cv_m <= (others => '1'); cv_n <= to_unsigned(5, 8); cv <= CV_SHIFT;
                        elsif e < 116 then
                            cv_m <= (others => '0'); cv_n <= (others => '0'); cv <= CV_SHIFT;
                        else
                            cv_n <= 140 - e; cv <= CV_SHIFT;
                        end if;
                    end if;
                when CV_SHIFT =>
                    if cv_n = 0 then
                        cv <= CV_SIGN;
                    else
                        cv_m <= '0' & cv_m(23 downto 1);
                        cv_n <= cv_n - 1;
                    end if;
                when CV_SIGN =>
                    if cv_neg = '1' then cv_q <= -signed('0' & cv_m(18 downto 0));
                    else cv_q <= signed('0' & cv_m(18 downto 0));
                    end if;
                    cv <= CV_DIFF;
                when CV_DIFF =>
                    if s_zero(cv_sl) = '1' then
                        s_q0(cv_sl)   <= cv_q;
                        s_zero(cv_sl) <= '0';
                        cv_d <= (others => '0');
                    else
                        d := resize(cv_q, 21) - resize(s_q0(cv_sl), 21);
                        if d > 1024 then cv_d <= to_signed(1024, 12);
                        elsif d < -1024 then cv_d <= to_signed(-1024, 12);
                        else cv_d <= resize(d, 12);
                        end if;
                    end if;
                    cv <= CV_MUL;
                when CV_MUL =>
                    cv_p <= cv_d * to_signed(TRAVEL, 12);          -- pixels * 1024
                    cv   <= CV_ADD;
                when CV_ADD =>
                    cv_y <= to_signed(V_ACT / 2, 14) - resize(shift_right(cv_p, 10), 14);   -- up is a larger angle
                    cv   <= CV_PUT;
                when CV_PUT =>
                    if cv_y < BAT_MIN then s_y(cv_sl) <= to_unsigned(BAT_MIN, 12);
                    elsif cv_y > BAT_MAX then s_y(cv_sl) <= to_unsigned(BAT_MAX, 12);
                    else s_y(cv_sl) <= unsigned(cv_y(11 downto 0));
                    end if;
                    cv <= CV_IDLE;
            end case;

            -- ---- for the picture side: with one motor it plays left, whichever it is ----------
            x_bus(39) <= game_en;
            if s_active = "11" then
                x_bus(38) <= '1';
                x_bus(37 downto 26) <= std_logic_vector(s_y(0)); x_bus(25 downto 14) <= std_logic_vector(s_y(1));
                x_bus(13 downto 7)  <= s_node(0);                x_bus(6 downto 0)   <= s_node(1);
            elsif s_active(1) = '1' then
                x_bus(38) <= '0';
                x_bus(37 downto 26) <= std_logic_vector(s_y(1)); x_bus(13 downto 7) <= s_node(1);
            else
                x_bus(38) <= '0';
                x_bus(37 downto 26) <= std_logic_vector(s_y(0)); x_bus(13 downto 7) <= s_node(0);
            end if;
        end if;
    end process;

    -- =================================================================================
    -- picture side: the game, once per frame
    -- =================================================================================
    process (pclk)
    begin
        if rising_edge(pclk) then
            -- take the bus side's values when they have been the same twice
            x1 <= x_bus; x2 <= x1;
            if x1 = x2 then xs <= x2; end if;
            -- ... and the bats use them from the next frame on: a bat that moved while the
            -- picture was being drawn would come out in two pieces
            on_s <= xs(39);
            if px_frame = '1' then
                two_s <= xs(38);
                ly_s  <= unsigned(xs(37 downto 26));
                ry_s  <= unsigned(xs(25 downto 14));
                ln_s  <= xs(13 downto 7);
                rn_s  <= xs(6 downto 0);
            end if;
            if two_s = '1' then rbat_y <= ry_s; else rbat_y <= cpu_y; end if;

            lfsr <= lfsr(6 downto 0) & (lfsr(7) xor lfsr(5) xor lfsr(4) xor lfsr(3));
            on_d <= on_s;

            -- Everything the steps below decide on, worked out a clock or more ahead from the
            -- ball and the bats (each line is one register after the ones it reads). The steps
            -- leave enough clocks for them to settle.
            if vx < 0 then bat_h <= ly_s; else bat_h <= rbat_y; end if;
            byp_h <= by(16 downto 4);
            off_h <= byp_h - signed('0' & bat_h);
            if off_h >= -(BAT_HH + BALL_R) and off_h <= BAT_HH + BALL_R then hit_h <= '1'; else hit_h <= '0'; end if;
            if vx < 0 and bx <= X_L * 16 then atl_h <= '1'; else atl_h <= '0'; end if;
            if vx > 0 and bx >= X_R * 16 then atr_h <= '1'; else atr_h <= '0'; end if;
            if bx < BALL_R * 16 then outl_h <= '1'; else outl_h <= '0'; end if;
            if bx > (H_ACT - 1 - BALL_R) * 16 then outr_h <= '1'; else outr_h <= '0'; end if;
            -- back off a bat: a little faster ...
            if -vx >= VX_MAX then vxl_h <= -vx; else vxl_h <= -vx + VX_INC; end if;
            if vx >= VX_MAX then vxr_h <= -vx; else vxr_h <= -vx - VX_INC; end if;
            -- ... and steeper the further from the middle of the bat it was hit
            nvy_h <= resize(vy, 14) + resize(shift_left(resize(off_h, 14), 1), 14);
            if nvy_h > VY_MAX then vyc_h <= to_signed(VY_MAX, 13);
            elsif nvy_h < -VY_MAX then vyc_h <= to_signed(-VY_MAX, 13);
            else vyc_h <= resize(nvy_h, 13);
            end if;
            -- the machine follows the ball coming its way, else drifts back to the middle
            if vx > 0 then aim_h <= unsigned(byp_h(11 downto 0)); else aim_h <= to_unsigned(V_ACT / 2, 12); end if;
            cpu_hi <= cpu_y + CPU_V;
            cpu_lo <= cpu_y - CPU_V;
            if aim_h > cpu_hi and cpu_y < BAT_MAX - CPU_V then up_h <= '1'; else up_h <= '0'; end if;
            if aim_h < cpu_lo and cpu_y > BAT_MIN + CPU_V then dn_h <= '1'; else dn_h <= '0'; end if;

            if on_s = '0' or on_d = '0' then
                -- not playing: everything ready for the first serve
                sc_l <= (others => '0'); sc_r <= (others => '0');
                bx <= to_signed((H_ACT / 2) * 16, 18); by <= to_signed((V_ACT / 2) * 16, 18);
                vx <= (others => '0'); vy <= (others => '0');
                wait_f <= PAUSE; missed <= '0'; step <= 0;
                cpu_y <= to_unsigned(V_ACT / 2, 12);
            elsif px_frame = '1' then
                step <= 1;
            else
                case step is
                    when 0 => null;
                    when 1 =>                       -- serve, or move
                        if wait_f /= 0 then
                            wait_f <= wait_f - 1;
                            if wait_f = 1 then
                                if sc_l = 9 or sc_r = 9 then
                                    sc_l <= (others => '0'); sc_r <= (others => '0');
                                end if;
                                if serve_l = '1' then vx <= to_signed(-VX0, 13); else vx <= to_signed(VX0, 13); end if;
                                vy <= resize(signed('0' & lfsr(6 downto 0)), 13) - 64;
                            end if;
                            step <= 9;
                        else
                            bx <= bx + vx;
                            by <= by + vy;
                            step <= 2;
                        end if;
                    when 2 =>                       -- the rails
                        if by < Y_MIN * 16 then
                            by <= to_signed(Y_MIN * 16, 18); vy <= -vy;
                        elsif by > Y_MAX * 16 then
                            by <= to_signed(Y_MAX * 16, 18); vy <= -vy;
                        end if;
                        step <= 3;
                    when 8 =>                       -- the bats and the ends
                        if missed = '0' and (atl_h = '1' or atr_h = '1') then
                            if hit_h = '1' then
                                if atl_h = '1' then
                                    bx <= to_signed(X_L * 16, 18); vx <= vxl_h;
                                else
                                    bx <= to_signed(X_R * 16, 18); vx <= vxr_h;
                                end if;
                                vy <= vyc_h;
                            else
                                missed <= '1';
                            end if;
                        end if;
                        if outl_h = '1' or outr_h = '1' then
                            -- out at an end: a point, and the next serve goes to the one who lost it
                            if outl_h = '1' then
                                sc_r <= sc_r + 1; serve_l <= '1';
                            else
                                sc_l <= sc_l + 1; serve_l <= '0';
                            end if;
                            bx <= to_signed((H_ACT / 2) * 16, 18); by <= to_signed((V_ACT / 2) * 16, 18);
                            vx <= (others => '0'); vy <= (others => '0');
                            missed <= '0';
                            wait_f <= PAUSE;
                        end if;
                        step <= 9;
                    when 14 =>                      -- the machine's bat
                        if up_h = '1' then cpu_y <= cpu_y + CPU_V;
                        elsif dn_h = '1' then cpu_y <= cpu_y - CPU_V;
                        end if;
                        step <= 0;
                    when others =>                  -- clocks in between, for the helpers above
                        step <= step + 1;
                end case;
            end if;
        end if;
    end process;

    -- =================================================================================
    -- picture side: the pixel
    -- =================================================================================
    process (pclk)
        variable x, y   : natural range 0 to 4095;
        variable bxp, byp : unsigned(11 downto 0);
        variable ry     : integer range -4096 to 4095;
        variable c      : t_char;
        variable p      : t_rgb;
    begin
        if rising_edge(pclk) then
            x := to_integer(px_x); y := to_integer(px_y);
            bxp := unsigned(bx(15 downto 4)); byp := unsigned(by(15 downto 4));

            -- per line: which text boxes this line crosses, and at which row of dots (px_y only
            -- changes in the blanking, so these are settled long before the line is drawn)
            for b in 0 to N_BOX - 1 loop
                ry := y - BOXES(b).y0;
                if ry >= 0 and ry < 7 * 2**BOXES(b).sh then
                    yin(b) <= '1'; yfr(b) <= (ry / 2**BOXES(b).sh) mod 8;
                else
                    yin(b) <= '0';
                end if;
            end loop;

            -- stage 1: which things this pixel is in
            if px_x >= bxp then dx_1 <= px_x - bxp; else dx_1 <= bxp - px_x; end if;
            if px_y >= byp then dy_1 <= px_y - byp; else dy_1 <= byp - px_y; end if;
            if y < RAIL or y >= V_ACT - RAIL then rail_1 <= '1'; else rail_1 <= '0'; end if;
            if x >= H_ACT / 2 - 1 and x <= H_ACT / 2 then net_1 <= '1'; else net_1 <= '0'; end if;
            if x >= BAT_X and x < BAT_X + BAT_W and px_y + BAT_HH >= ly_s and px_y <= ly_s + BAT_HH then
                lbat_1 <= '1';
            else
                lbat_1 <= '0';
            end if;
            if x >= H_ACT - BAT_X - BAT_W and x < H_ACT - BAT_X and px_y + BAT_HH >= rbat_y and px_y <= rbat_y + BAT_HH then
                rbat_1 <= '1';
            else
                rbat_1 <= '0';
            end if;
            for b in 0 to N_BOX - 1 loop
                if yin(b) = '1' and x >= BOXES(b).x0 and x < BOXES(b).x0 + BOXES(b).n * 8 * 2**BOXES(b).sh then
                    xin_1(b) <= '1';
                else
                    xin_1(b) <= '0';
                end if;
                fx_1(b) <= ((x - BOXES(b).x0) / 2**BOXES(b).sh) mod 128;       -- font pixel along the box
            end loop;

            -- stage 2: the ball; the text box
            if ('0' & dx_1) + ('0' & dy_1) <= BALL_R then ball_2 <= '1'; else ball_2 <= '0'; end if;
            rail_2 <= rail_1; net_2 <= net_1; lbat_2 <= lbat_1; rbat_2 <= rbat_1;
            tin_2 <= '0';
            for b in 0 to N_BOX - 1 loop
                if xin_1(b) = '1' then
                    tin_2 <= '1'; tbox_2 <= b;
                    tci_2 <= (fx_1(b) / 8) mod 16; tfc_2 <= fx_1(b) mod 8; tfr_2 <= yfr(b);
                end if;
            end loop;

            -- stage 3: the character
            c := ch(' ');
            case tbox_2 is
                when 0 => c := T_TITLE(tci_2);
                when 1 => c := to_integer(sc_l);
                when 2 => c := to_integer(sc_r);
                when 3 =>
                    c := T_NODE(tci_2);
                    if tci_2 = 5 then c := to_integer(unsigned(ln_s(6 downto 4))); end if;
                    if tci_2 = 6 then c := to_integer(unsigned(ln_s(3 downto 0))); end if;
                when others =>
                    if two_s = '1' then
                        c := T_NODE(tci_2);
                        if tci_2 = 5 then c := to_integer(unsigned(rn_s(6 downto 4))); end if;
                        if tci_2 = 6 then c := to_integer(unsigned(rn_s(3 downto 0))); end if;
                    else
                        c := T_CPU(tci_2);
                    end if;
            end case;
            char_3 <= c;
            tin_3 <= tin_2; tbox_3 <= tbox_2; tfc_3 <= tfc_2; tfr_3 <= tfr_2;
            rail_3 <= rail_2; net_3 <= net_2; lbat_3 <= lbat_2; rbat_3 <= rbat_2; ball_3 <= ball_2;

            -- stage 4: the row of dots
            if tfr_3 < 7 then glyph_4 <= FONT(char_3)(tfr_3); else glyph_4 <= (others => '0'); end if;
            tin_4 <= tin_3; tbox_4 <= tbox_3; tfc_4 <= tfc_3;
            rail_4 <= rail_3; net_4 <= net_3; lbat_4 <= lbat_3; rbat_4 <= rbat_3; ball_4 <= ball_3;

            -- stage 5: the colour. The ball is on top, the score is painted on the court.
            p := RGB_COURT;
            if net_4 = '1' then p := RGB_NET; end if;
            if tin_4 = '1' and tfc_4 < 5 and glyph_4(4 - tfc_4) = '1' then
                if tbox_4 = 1 or tbox_4 = 2 then p := RGB_SCORE; else p := RGB_TEXT; end if;
            end if;
            if rail_4 = '1' then p := RGB_RAIL; end if;
            if lbat_4 = '1' then p := RGB_LEFT; end if;
            if rbat_4 = '1' then
                if two_s = '1' then p := RGB_RIGHT; else p := RGB_CPU; end if;
            end if;
            if ball_4 = '1' then p := RGB_BALL; end if;
            rgb  <= p;
            on_o <= on_s;
        end if;
    end process;
end architecture rtl;
