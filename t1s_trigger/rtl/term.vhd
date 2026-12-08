-- Terminal for talking to obot motor controllers on the bus, without a CPU.
--
-- Keys come from the keyboard or the serial port; output goes to a text
-- screen (vga_term) and is mirrored to the serial port (lines end in CR LF
-- there).
--
--   a line of text      sent to the selected node's text API; the answer is printed
--   Enter on an empty line   the last line of text again
--   /n 5                select node 5 (0 to 127)
--   /e                  ask all nodes to report (enumerate), list the ones that answer
--   /s                  ask for one MotorStatus and print it
--   /w                  watch: MotorStatus five times a second, on one line, until a key
--   /o  /d              MotorCommand, mode open / damped
--   /c 1.5              MotorCommand, mode current,  current_desired  = 1.5 (A)
--   /p -0.25            MotorCommand, mode position, position_desired = -0.25 (rad)
--   /v 2                MotorCommand, mode velocity, velocity_desired = 2 (rad/s)
--   /t 0.1              MotorCommand, mode torque,   torque_desired   = 0.1 (Nm)
--   /a                  acknowledge frames on the bus, on / off (off: the monitor stays passive
--                       except for what it sends)
--   /g                  graph: joint position, current, velocity and torque of the node as scrolling
--                       plots over the upper part of the screen, one sample per column; again to stop
--   /g 20               the same at 20 samples a second (1, 2, 5, 10 ... 1000; 100 to begin with)
--   /f                  the graph as spectra: the last 1024 samples of each strip on log-log axes
--                       (sample rate / 1024 to half the sample rate, 96 dB); again for time
--   /k                  keyboard layout: Dvorak (the default) / QWERTY
--   /b                  bus counts: frame starts, good, errors, no acknowledge, acknowledges given,
--                       and why the last send failed
--   /h                  this list
--   Esc                 back to the status screen (any key brings the terminal back)
--   Up / Down           earlier lines again (the last eight)
--   Left / Right, Home, End, Backspace, Delete    edit the line
--
-- Key codes: ASCII, and 80 to 86 hex for Up, Down, Left, Right, Home, End,
-- Delete (ps2_kbd and ansi_keys make them).
--
-- On the wire (obot motorlib, communication/can_communication.h and
-- motor_messages.h; CAN FD, 11-bit identifier = message << 7 | node):
--
--   1  0x080  MotorCommand to the node, 48 bytes
--   3  0x180  MotorStatus: empty frame = request, 64 bytes = the node's status
--   4  0x200  text to the node, zero terminated
--   5  0x280  text from the node (or a control packet: first byte 0; a "long
--             packet", type 2, carries text from byte 8)
--   15 0x7FF  enumerate request; a node answers with an empty frame 0x780 | node
--
-- Numbers. A typed value is decimal with up to three places; it is turned into
-- a fixed-point number with 12 fraction bits and then into a float. Floats in
-- a MotorStatus go the other way and print with three places; beyond
-- +-524287 they print as "ovf".
--
-- Received frames: the decoder's data bytes are written into one of sixteen
-- slots of a small memory while the frame runs. If the frame ends good and is
-- one the terminal wants, the slot joins a queue and the next frame goes into
-- the next slot; the terminal prints from the other end of the queue. So a
-- long answer (frames 0.1 ms apart) survives the terminal being busy with
-- something else for a while; with fifteen waiting, further frames are dropped.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity term is
    generic (
        CLK_HZ : positive := 100_000_000;
        ROWS   : positive := 22;                -- text rows on screen, at most 32
        COLS   : positive := 80
    );
    port (
        clk      : in  std_logic;
        -- keys
        key      : in  std_logic_vector(7 downto 0);
        key_stb  : in  std_logic;
        -- screen: characters into the text memory, and where things are
        scr_we   : out std_logic := '0';
        scr_addr : out std_logic_vector(11 downto 0) := (others => '0');   -- memory row & column
        scr_data : out std_logic_vector(7 downto 0) := (others => '0');
        top_row  : out std_logic_vector(4 downto 0);     -- memory row shown at the top
        cur_row  : out std_logic_vector(4 downto 0);     -- cursor: screen row, column
        cur_col  : out std_logic_vector(6 downto 0);
        on_o     : out std_logic := '0';                 -- show the terminal
        -- the same characters for the serial port
        out_ch   : out std_logic_vector(7 downto 0) := (others => '0');
        out_stb  : out std_logic := '0';
        -- bus, receive side (canfd_rx)
        mode_can : in  std_logic;
        rx_byte  : in  std_logic_vector(7 downto 0);
        rx_byte_stb : in std_logic;
        rx_sof   : in  std_logic;
        rx_ok    : in  std_logic;
        rx_id    : in  std_logic_vector(10 downto 0);
        rx_ide   : in  std_logic;
        -- bus, transmit side (canfd_tx)
        tx_go    : out std_logic := '0';
        tx_id    : out std_logic_vector(10 downto 0) := (others => '0');
        tx_dlc   : out std_logic_vector(3 downto 0) := (others => '0');
        tx_addr  : in  std_logic_vector(5 downto 0);
        tx_data  : out std_logic_vector(7 downto 0);
        tx_done  : in  std_logic;
        tx_ok    : in  std_logic;
        ack_en   : out std_logic := '0';
        dvorak   : out std_logic;                        -- keyboard layout (ps2_kbd)
        -- plot (vga_plot): samples from the selected node's MotorStatus, and the text over each strip
        plot_on  : out std_logic;
        plot_clr : out std_logic := '0';
        smp      : out std_logic_vector(127 downto 0);   -- joint_position, iq, motor_velocity, torque
        smp_stb  : out std_logic := '0';
        lab_we   : out std_logic := '0';
        lab_addr : out std_logic_vector(7 downto 0) := (others => '0');
        lab_data : out std_logic_vector(7 downto 0) := (others => '0');
        pstats   : in  std_logic_vector(383 downto 0) := (others => '0');   -- per strip: last, lowest, highest
        spec     : out std_logic;                        -- the plot shows spectra
        kdec     : out unsigned(15 downto 0);            -- lowest decade of frequency in bins, 6 fraction bits
        peaks    : in  std_logic_vector(39 downto 0) := (others => '0');    -- per strip: the strongest bin
        -- eight numbers for /b, printed in hex
        stats    : in  std_logic_vector(255 downto 0) := (others => '0');
        keylog   : out std_logic_vector(63 downto 0)     -- the last eight keys taken, newest in the low byte
    );
end entity term;

architecture rtl of term is
    constant NUL : character := character'val(0);
    constant LF  : character := character'val(10);

    -- ---- texts ---------------------------------------------------------------------
    constant T_BANNER : string := "obot terminal. /h for help" & LF & NUL;
    constant T_HELP   : string :=
        "text        sent to the node's text API (empty line: again)" & LF &
        "/n 5        select node 5" & LF &
        "/e          enumerate nodes" & LF &
        "/s  /w      MotorStatus once / watch (any key stops)" & LF &
        "/o  /d      MotorCommand open / damped" & LF &
        "/c /p /v /t x   current A / position rad / velocity rad/s / torque Nm" & LF &
        "/a          acknowledge frames on/off" & LF &
        "/g  /g 20   graph of jpos, iq, vel, tq on/off; at 20 samples/s (1..1000)" & LF &
        "/f          graph: time / frequency (log-log spectrum)" & LF &
        "/k          keyboard Dvorak / QWERTY" & LF &
        "/b          bus counts: starts, good, errors, no ack, acks given, last send failure;" & LF &
        "            then the last eight keyboard scan codes, and the last eight keys taken" & LF &
        "arrows      earlier lines, edit the line" & LF &
        "Esc         status screen" & LF & NUL;
    constant T_CAN    : string := "can " & NUL;
    constant T_T1S    : string := "t1s " & NUL;
    constant T_PROMPT : string := "> " & NUL;
    constant T_NODE   : string := "node " & NUL;
    constant T_NOSEND : string := "not sent: no acknowledge, or not a CAN bus" & LF & NUL;
    constant T_WHAT   : string := "? /h for help" & LF & NUL;
    constant T_RANGE  : string := "number out of range" & LF & NUL;
    constant T_ACKON  : string := "acknowledge on" & LF & NUL;
    constant T_ACKOFF : string := "acknowledge off" & LF & NUL;
    constant T_SENT   : string := "sent" & LF & NUL;
    constant T_OVF    : string := "ovf" & NUL;
    constant T_NAN    : string := "nan" & NUL;
    constant T_L0     : string := "pos " & NUL;
    constant T_L1     : string := "  jpos " & NUL;
    constant T_L2     : string := "  iq " & NUL;
    constant T_L3     : string := "  tq " & NUL;
    constant T_L4     : string := "  vel " & NUL;
    constant T_L5     : string := "  mode " & NUL;
    constant T_L6     : string := "  err " & NUL;
    constant T_PAD    : string := "    " & NUL;
    constant T_WAITK  : string := "(watching, any key stops)" & LF & NUL;
    constant T_DVORAK : string := "keyboard: Dvorak" & LF & NUL;
    constant T_QWERTY : string := "keyboard: QWERTY" & LF & NUL;
    constant T_G0     : string := "jpos " & NUL;
    constant T_G1     : string := "iq   " & NUL;
    constant T_G2     : string := "vel  " & NUL;
    constant T_G3     : string := "tq   " & NUL;
    constant T_GLO    : string := "   [" & NUL;
    constant T_GTO    : string := " .. " & NUL;
    constant T_GHI    : string := "]                        " & NUL;
    constant T_SPK    : string := "peak " & NUL;
    constant T_SHZ    : string := " Hz  [" & NUL;
    constant T_SEND   : string := " Hz]  lines " & NUL;
    constant T_D0     : string := "0.001" & NUL;
    constant T_D1     : string := "0.01" & NUL;
    constant T_D2     : string := "0.1" & NUL;
    constant T_D3     : string := "1" & NUL;
    constant T_SX     : string := " Hz x10    " & NUL;

    constant ROM_TXT : string := T_BANNER & T_HELP & T_CAN & T_T1S & T_PROMPT & T_NODE & T_NOSEND & T_WHAT & T_RANGE
                                 & T_ACKON & T_ACKOFF & T_SENT & T_OVF & T_NAN
                                 & T_L0 & T_L1 & T_L2 & T_L3 & T_L4 & T_L5 & T_L6 & T_PAD & T_WAITK & T_DVORAK & T_QWERTY
                                 & T_G0 & T_G1 & T_G2 & T_G3 & T_GLO & T_GTO & T_GHI
                                 & T_SPK & T_SHZ & T_SEND & T_D0 & T_D1 & T_D2 & T_D3 & T_SX;
    constant A_BANNER : natural := 0;
    constant A_HELP   : natural := A_BANNER + T_BANNER'length;
    constant A_CAN    : natural := A_HELP + T_HELP'length;
    constant A_T1S    : natural := A_CAN + T_CAN'length;
    constant A_PROMPT : natural := A_T1S + T_T1S'length;
    constant A_NODE   : natural := A_PROMPT + T_PROMPT'length;
    constant A_NOSEND : natural := A_NODE + T_NODE'length;
    constant A_WHAT   : natural := A_NOSEND + T_NOSEND'length;
    constant A_RANGE  : natural := A_WHAT + T_WHAT'length;
    constant A_ACKON  : natural := A_RANGE + T_RANGE'length;
    constant A_ACKOFF : natural := A_ACKON + T_ACKON'length;
    constant A_SENT   : natural := A_ACKOFF + T_ACKOFF'length;
    constant A_OVF    : natural := A_SENT + T_SENT'length;
    constant A_NAN    : natural := A_OVF + T_OVF'length;
    constant A_L0     : natural := A_NAN + T_NAN'length;
    constant A_L1     : natural := A_L0 + T_L0'length;
    constant A_L2     : natural := A_L1 + T_L1'length;
    constant A_L3     : natural := A_L2 + T_L2'length;
    constant A_L4     : natural := A_L3 + T_L3'length;
    constant A_L5     : natural := A_L4 + T_L4'length;
    constant A_L6     : natural := A_L5 + T_L5'length;
    constant A_PAD    : natural := A_L6 + T_L6'length;
    constant A_WAITK  : natural := A_PAD + T_PAD'length;
    constant A_DVORAK : natural := A_WAITK + T_WAITK'length;
    constant A_QWERTY : natural := A_DVORAK + T_DVORAK'length;
    constant A_G0     : natural := A_QWERTY + T_QWERTY'length;       -- (the four names are the same length)
    constant A_GLO    : natural := A_G0 + 4 * T_G0'length;
    constant A_GTO    : natural := A_GLO + T_GLO'length;
    constant A_GHI    : natural := A_GTO + T_GTO'length;
    constant A_SPK    : natural := A_GHI + T_GHI'length;
    constant A_SHZ    : natural := A_SPK + T_SPK'length;
    constant A_SEND   : natural := A_SHZ + T_SHZ'length;
    constant A_D0     : natural := A_SEND + T_SEND'length;
    constant A_D1     : natural := A_D0 + T_D0'length;
    constant A_D2     : natural := A_D1 + T_D1'length;
    constant A_D3     : natural := A_D2 + T_D2'length;
    constant A_SX     : natural := A_D3 + T_D3'length;
    constant ROM_N    : natural := ROM_TXT'length;
    type t_rom is array (0 to 2047) of std_logic_vector(7 downto 0);
    function make_rom return t_rom is
        variable r : t_rom := (others => (others => '0'));
    begin
        for i in 0 to ROM_N - 1 loop
            r(i) := std_logic_vector(to_unsigned(character'pos(ROM_TXT(ROM_TXT'low + i)), 8));
        end loop;
        return r;
    end function;
    constant ROM : t_rom := make_rom;

    -- the fields of a MotorStatus line: label, byte offset, how to print
    type t_kind is (K_FLOAT, K_HEX2, K_HEX8);
    type t_fld is record
        lab  : natural;
        ofs  : natural;
        kind : t_kind;
    end record;
    type t_flds is array (0 to 6) of t_fld;
    constant FLDS : t_flds := (
        (A_L0, 8,  K_FLOAT),        -- motor_position
        (A_L1, 12, K_FLOAT),        -- joint_position
        (A_L2, 16, K_FLOAT),        -- iq
        (A_L3, 20, K_FLOAT),        -- torque
        (A_L4, 48, K_FLOAT),        -- motor_velocity
        (A_L5, 24, K_HEX2),         -- flags.mode
        (A_L6, 28, K_HEX8));        -- flags.error

    -- ---- small memories ---------------------------------------------------------
    type t_m64  is array (0 to 63) of std_logic_vector(7 downto 0);
    type t_m1k is array (0 to 1023) of std_logic_vector(7 downto 0);
    signal lin  : t_m64 := (others => (others => '0'));     -- the line being typed
    signal txb  : t_m64 := (others => (others => '0'));     -- the frame to send
    signal cap  : t_m1k := (others => (others => '0'));     -- received frames, sixteen slots
    signal txb_we : std_logic := '0';
    signal txb_wa : unsigned(5 downto 0) := (others => '0');
    signal txb_wd : std_logic_vector(7 downto 0) := (others => '0');
    signal lin_we : std_logic := '0';
    signal lin_wa : unsigned(5 downto 0) := (others => '0');
    signal lin_wd : std_logic_vector(7 downto 0) := (others => '0');
    signal lin_ra : unsigned(5 downto 0) := (others => '0');
    signal lin_q  : std_logic_vector(7 downto 0);
    signal cap_ra : unsigned(5 downto 0) := (others => '0');
    signal cap_q  : std_logic_vector(7 downto 0);

    -- ---- receive side ---------------------------------------------------------------
    type t_msg is (M_TEXT, M_STATUS, M_ENUM);
    signal bi        : unsigned(6 downto 0) := (others => '0');
    signal cw, cr_q  : unsigned(3 downto 0) := (others => '0');  -- the slot being written, the slot being printed
    signal msg_pend  : std_logic;
    type t_meta is array (0 to 15) of std_logic_vector(15 downto 0);   -- type, length, node
    signal meta      : t_meta := (others => (others => '0'));
    signal meta_q    : std_logic_vector(15 downto 0);
    signal msg_done  : std_logic := '0';
    signal msg_type  : t_msg;
    signal msg_len   : unsigned(6 downto 0);
    signal msg_node  : std_logic_vector(6 downto 0);
    signal st_want   : std_logic := '0';                    -- the next MotorStatus is to be printed
    signal st_take   : std_logic := '0';
    signal enum_t    : natural range 0 to CLK_HZ / 2 := 0;  -- listening for enumerate answers

    -- ---- the terminal ---------------------------------------------------------------
    type t_st is (
        S_BOOT, S_PROMPT, S_PROMPT2, S_PROMPT3, S_ECHO, S_ECHO2, S_EOL, S_EOL2, S_EOL3, S_EOL4, S_BACK, S_IDLE, S_EXEC, S_CMD, S_WAIT,
        S_REDRAW, S_RIGHT, S_INS1, S_INS2, S_DEL1, S_DEL2, S_HS1, S_HS2, S_HL1, S_HL2, S_HL3,
        S_NUM, S_NUM1, S_NUM2, S_NUM3, S_NUMX, S_MUL, S_MUL1, S_MUL2, S_NORM,
        S_FILL, S_FILL2, S_PUTF, S_SEND, S_SENDW, S_FAIL,
        S_MSG, S_TEXT, S_TEXT1, S_TEXT2, S_TEXT3, S_STAT, S_STAT1, S_STAT2, S_ENUM, S_ENUM2,
        S_MSGE, S_MSGX, S_MSGY, S_BUS, S_BUS2, S_GON, S_LAB, S_LAB1, S_LAB2, S_LAB3, S_LAB4, S_LAB5, S_LAB6, S_LPAD,
        S_SP1, S_SP2, S_SP3, S_SP4, S_SP5, S_SP6, S_SP7, S_SP8, S_SP9,
        -- subroutines
        R_STR, R_STR2, R_HEX, R_FLT, R_FLT1, R_FIX, R_FIX1, R_FIX1B, R_FIX2, R_FIX3, R_BCD, R_BCD1, R_DIG,
        C_PUT, C_NL1, C_NL2, C_CLR);
    signal st       : t_st := S_BOOT;
    signal ret      : t_st := S_IDLE;       -- return from R_STR
    signal cret     : t_st := S_IDLE;       -- C_PUT
    signal bret     : t_st := S_IDLE;       -- R_BCD
    signal fret     : t_st := S_IDLE;       -- R_FLT / R_FIX
    signal hret     : t_st := S_IDLE;       -- R_HEX
    signal mret     : t_st := S_IDLE;       -- after a printed frame
    signal after_tx : t_st := S_IDLE;       -- after a frame was sent

    signal node     : unsigned(6 downto 0) := to_unsigned(1, 7);
    signal len      : unsigned(5 downto 0) := (others => '0');
    signal keep     : std_logic := '0';                                  -- the prompt is redrawn with the line typed so far
    signal watch    : std_logic := '0';
    signal wtimer   : natural range 0 to CLK_HZ / 5 - 1 := 0;
    signal wtick    : std_logic := '0';
    signal wait_t   : natural range 0 to CLK_HZ / 2 := 0;
    signal term_on  : std_logic := '0';
    signal ack_r    : std_logic := '0';
    signal dvorak_r : std_logic := '1';
    signal keylog_r : std_logic_vector(63 downto 0) := (others => '0');
    -- plot
    signal plot_r   : std_logic := '0';
    signal spec_r   : std_logic := '0';
    signal prate    : unsigned(9 downto 0) := to_unsigned(100, 10);     -- samples a second
    signal pidx     : natural range 0 to 9 := 6;                         -- which of the ten rates
    signal ptimer   : natural range 0 to CLK_HZ - 1 := 0;
    signal pper     : natural range 0 to CLK_HZ - 1 := CLK_HZ / 100 - 1;   -- clocks per sample, less one
    signal smp_due  : std_logic := '0';                                  -- the next MotorStatus is a sample
    signal smp_i    : std_logic := '0';
    signal pgr      : std_logic := '0';                                  -- the number being read is a plot speed
    signal ptick, ltick : std_logic := '0';                             -- time to ask for a status / to redo the labels
    signal st_rx    : std_logic := '0';                                  -- a MotorStatus of the node went by
    signal st_seen  : std_logic := '0';                                  -- ... since the last time one was due
    signal lab_mode : std_logic := '0';                                  -- C_PUT writes a strip's label, not the screen
    signal lab_a    : unsigned(7 downto 0) := (others => '0');
    signal li       : natural range 0 to 4 := 0;
    signal lj       : natural range 0 to 2 := 0;
    type t_f4 is array (0 to 3) of std_logic_vector(31 downto 0);
    signal fcap     : t_f4 := (others => (others => '0'));
    signal seq      : unsigned(15 downto 0) := (others => '0');
    signal say_sent : std_logic := '0';
    signal longp    : std_logic := '0';                                  -- printing a piece of a long packet
    -- line editing and the lines typed before
    signal cpos     : unsigned(5 downto 0) := (others => '0');           -- cursor in the line, 0 .. len
    signal kch      : std_logic_vector(7 downto 0) := (others => '0');
    signal ei       : unsigned(6 downto 0) := (others => '0');
    signal backn    : unsigned(5 downto 0) := (others => '0');
    type t_hist is array (0 to 511) of std_logic_vector(7 downto 0);
    signal hist     : t_hist := (others => (others => '0'));
    type t_hlen is array (0 to 7) of unsigned(5 downto 0);
    signal hlen     : t_hlen := (others => (others => '0'));
    signal hist_we  : std_logic := '0';
    signal hist_wa, hist_ra : unsigned(8 downto 0) := (others => '0');
    signal hist_wd, hist_q : std_logic_vector(7 downto 0) := (others => '0');
    signal hw       : unsigned(2 downto 0) := (others => '0');           -- where the next line goes
    signal hcount   : natural range 0 to 8 := 0;
    signal hsel     : natural range 0 to 8 := 0;                         -- how far back the line shown is
    signal hslot    : unsigned(2 downto 0) := (others => '0');
    signal ltxt     : unsigned(2 downto 0) := (others => '0');           -- where the last line of text is
    signal ltxt_v   : std_logic := '0';
    signal rep      : std_logic := '0';                                  -- an empty line: that one again
    -- keys wait here while a command runs
    signal kf       : t_m64 := (others => (others => '0'));
    signal kf_wp, kf_rp : unsigned(5 downto 0) := (others => '0');

    -- screen
    signal top      : unsigned(4 downto 0) := (others => '0');
    signal cr       : unsigned(4 downto 0) := (others => '0');
    signal cc       : unsigned(6 downto 0) := (others => '0');
    signal ch       : std_logic_vector(7 downto 0) := (others => '0');   -- for C_PUT
    signal clr_n    : unsigned(6 downto 0) := (others => '0');
    signal scroll   : std_logic := '0';

    -- subroutine registers
    signal sp       : unsigned(10 downto 0) := (others => '0');          -- text pointer
    signal rom_q    : std_logic_vector(7 downto 0) := (others => '0');
    signal hv       : std_logic_vector(31 downto 0) := (others => '0');  -- value for R_HEX / R_FLT
    signal hn       : natural range 0 to 8 := 0;
    signal neg      : std_logic := '0';
    signal mag      : unsigned(31 downto 0) := (others => '0');          -- fixed point, 12 fraction bits
    signal shn      : unsigned(5 downto 0) := (others => '0');
    signal shl      : std_logic := '0';
    signal bin      : unsigned(19 downto 0) := (others => '0');
    signal bcd      : unsigned(23 downto 0) := (others => '0');
    signal bn       : natural range 0 to 20 := 0;
    signal dn       : natural range 0 to 5 := 0;
    signal dfin     : std_logic := '0';
    signal lead     : std_logic := '0';
    signal frac     : std_logic := '0';

    -- command
    signal fi       : unsigned(6 downto 0) := (others => '0');
    signal fill_txt : std_logic := '0';
    signal c_mode   : unsigned(7 downto 0) := (others => '0');
    signal c_ofs    : unsigned(5 downto 0) := (others => '0');
    signal c_val    : std_logic_vector(31 downto 0) := (others => '0');
    signal pi       : unsigned(6 downto 0) := (others => '0');           -- parse position in the line
    signal pv       : unsigned(31 downto 0) := (others => '0');
    signal pnd      : natural range 0 to 3 := 0;
    signal pdot, pany, pint : std_logic := '0';
    signal prod     : unsigned(56 downto 0) := (others => '0');
    signal fldi     : natural range 0 to 10 := 0;
    signal bytei    : natural range 0 to 4 := 0;
    signal ti       : unsigned(6 downto 0) := (others => '0');
    signal tend     : unsigned(6 downto 0) := (others => '0');

    function is_digit(c : std_logic_vector(7 downto 0)) return boolean is
    begin
        return unsigned(c) >= 16#30# and unsigned(c) <= 16#39#;
    end function;
    function len_dlc(n : unsigned(6 downto 0)) return std_logic_vector is
    begin
        if n <= 8 then return std_logic_vector(n(3 downto 0));
        elsif n <= 12 then return x"9";
        elsif n <= 16 then return x"A";
        elsif n <= 20 then return x"B";
        elsif n <= 24 then return x"C";
        elsif n <= 32 then return x"D";
        elsif n <= 48 then return x"E";
        else return x"F";
        end if;
    end function;
begin
    assert ROWS <= 32 and COLS <= 128 report "term: screen too large" severity failure;
    assert ROM_N <= 2048 report "term: texts do not fit" severity failure;

    top_row <= std_logic_vector(top);
    cur_row <= std_logic_vector(cr);
    cur_col <= std_logic_vector(cc);
    on_o    <= term_on;
    ack_en  <= ack_r;
    dvorak  <= dvorak_r;
    keylog  <= keylog_r;
    plot_on <= plot_r;
    spec    <= spec_r;
    -- 0.001, 0.01 ... Hz in bins of (rate / 1024): 1.024, 5.12 or 2.048 bins, times 64
    kdec    <= to_unsigned(66, 16) when pidx mod 3 = 0 else to_unsigned(328, 16) when pidx mod 3 = 1 else to_unsigned(131, 16);
    smp_stb <= smp_i;
    smp     <= fcap(3) & fcap(2) & fcap(1) & fcap(0);
    tx_data <= txb(to_integer(unsigned(tx_addr)));
    lin_q   <= lin(to_integer(lin_ra));
    cap_q   <= cap(to_integer(cr_q & cap_ra));
    -- the frame at the head of the queue
    msg_pend <= '1' when cr_q /= cw else '0';
    meta_q   <= meta(to_integer(cr_q));
    msg_type <= M_STATUS when meta_q(15 downto 14) = "01" else M_ENUM when meta_q(15 downto 14) = "10" else M_TEXT;
    msg_len  <= unsigned(meta_q(13 downto 7));
    msg_node <= meta_q(6 downto 0);

    process (clk)
    begin
        if rising_edge(clk) then
            if txb_we = '1' then txb(to_integer(txb_wa)) <= txb_wd; end if;
            if lin_we = '1' then lin(to_integer(lin_wa)) <= lin_wd; end if;
            if rx_byte_stb = '1' and bi(6) = '0' then
                cap(to_integer(cw & bi(5 downto 0))) <= rx_byte;
            end if;
            rom_q <= ROM(to_integer(sp));
            if hist_we = '1' then hist(to_integer(hist_wa)) <= hist_wd; end if;
            hist_q <= hist(to_integer(hist_ra));
        end if;
    end process;

    -- ---- frames from the bus ----------------------------------------------------------
    process (clk)
        variable mid : std_logic_vector(3 downto 0);
        variable adr : std_logic_vector(6 downto 0);
        variable take : boolean;
        variable mt   : std_logic_vector(1 downto 0);
    begin
        if rising_edge(clk) then
            if rx_sof = '1' then
                bi <= (others => '0');
            elsif rx_byte_stb = '1' and bi(6) = '0' then
                bi <= bi + 1;
            end if;
            if msg_done = '1' then cr_q <= cr_q + 1; end if;
            st_take <= '0';
            -- the four plotted floats of a MotorStatus, as they go by (low byte first)
            smp_i <= '0';
            if rx_byte_stb = '1' and bi(6) = '0' then
                case to_integer(bi(5 downto 2)) is
                    when 3  => fcap(0) <= rx_byte & fcap(0)(31 downto 8);      -- joint_position, bytes 12..15
                    when 4  => fcap(1) <= rx_byte & fcap(1)(31 downto 8);      -- iq, 16..19
                    when 12 => fcap(2) <= rx_byte & fcap(2)(31 downto 8);      -- motor_velocity, 48..51
                    when 5  => fcap(3) <= rx_byte & fcap(3)(31 downto 8);      -- torque, 20..23
                    when others => null;
                end case;
            end if;
            if rx_ok = '1' and rx_ide = '0' and mode_can = '1' and plot_r = '1' and smp_due = '1' and smp_i = '0'
               and rx_id(10 downto 7) = x"3" and rx_id(6 downto 0) = std_logic_vector(node) and bi = 64 then
                smp_i <= '1';
            end if;
            st_rx <= '0';
            if rx_ok = '1' and rx_ide = '0' and rx_id(10 downto 7) = x"3" and rx_id(6 downto 0) = std_logic_vector(node) and bi = 64 then
                st_rx <= '1';
            end if;
            if rx_ok = '1' and rx_ide = '0' and cw + 1 /= cr_q and mode_can = '1' then
                mid  := rx_id(10 downto 7);
                adr  := rx_id(6 downto 0);
                take := false;
                if mid = x"5" and adr = std_logic_vector(node) and bi /= 0 then
                    take := true; mt := "00";
                elsif mid = x"3" and adr = std_logic_vector(node) and bi = 64 and st_want = '1' and st_take = '0' then
                    take := true; mt := "01"; st_take <= '1';
                elsif mid = x"F" and adr /= "1111111" and bi = 0 and enum_t /= 0 then
                    take := true; mt := "10";
                end if;
                if take then
                    meta(to_integer(cw)) <= mt & std_logic_vector(bi) & adr;
                    cw <= cw + 1;
                end if;
            end if;
        end if;
    end process;

    -- ---- keys, commands, printing -----------------------------------------------------
    process (clk)
        variable k    : std_logic_vector(7 downto 0);
        variable e    : unsigned(7 downto 0);
        variable x10  : unsigned(31 downto 0);
        variable f    : unsigned(21 downto 0);
        variable fr   : unsigned(21 downto 0);
        variable b    : unsigned(23 downto 0);
        variable dg   : unsigned(3 downto 0);
        variable c8   : unsigned(7 downto 0);
        variable nl   : boolean;
        variable lv   : std_logic_vector(31 downto 0);
        variable pkv  : unsigned(9 downto 0);

        procedure put(c : std_logic_vector(7 downto 0); back : t_st) is
        begin
            ch <= c; cret <= back; st <= C_PUT;
        end procedure;
        procedure putc(c : character; back : t_st) is
        begin
            put(std_logic_vector(to_unsigned(character'pos(c), 8)), back);
        end procedure;
        procedure say(a : natural; back : t_st) is
        begin
            sp <= to_unsigned(a, sp'length); ret <= back; st <= R_STR;
        end procedure;
        procedure send(go_on : t_st) is
        begin
            after_tx <= go_on; st <= S_SEND;
        end procedure;
    begin
        if rising_edge(clk) then
            scr_we <= '0'; out_stb <= '0'; tx_go <= '0'; msg_done <= '0';
            txb_we <= '0'; lin_we <= '0'; hist_we <= '0';

            -- five times a second in watch mode: ask for a status and print the next one
            wtick <= '0';
            if wtimer = CLK_HZ / 5 - 1 then
                wtimer <= 0;
                wtick  <= watch;
            else
                wtimer <= wtimer + 1;
            end if;
            if st_take = '1' then st_want <= '0'; end if;
            if enum_t /= 0 then enum_t <= enum_t - 1; end if;
            -- plot: a status request every sample period, the labels five times a second
            plot_clr <= '0'; lab_we <= '0';
            -- (if somebody else is asking the node often enough, the terminal keeps quiet: two
            -- requests with the same identifier at the same moment would collide)
            if st_rx = '1' then st_seen <= '1'; end if;
            -- One status per period becomes a sample, however many go by
            if smp_i = '1' then smp_due <= '0'; end if;
            if ptimer >= pper then
                ptimer  <= 0;
                ptick   <= plot_r and not st_seen;
                st_seen <= '0';
                smp_due <= '1';
            else
                ptimer <= ptimer + 1;
            end if;
            if wtimer = CLK_HZ / 5 - 1 then ltick <= plot_r; end if;
            if key_stb = '1' and kf_wp + 1 /= kf_rp then
                kf(to_integer(kf_wp)) <= key;
                kf_wp <= kf_wp + 1;
            end if;

            case st is
                -- =========================================================================
                when S_BOOT =>
                    say(A_BANNER, S_PROMPT);

                when S_PROMPT =>                    -- "can 3> ", then what was typed so far if it is kept
                    if keep = '0' then len <= (others => '0'); cpos <= (others => '0'); end if;
                    if cc /= 0 then
                        putc(LF, S_PROMPT);
                    elsif mode_can = '1' then
                        say(A_CAN, S_PROMPT2);
                    else
                        say(A_T1S, S_PROMPT2);
                    end if;
                when S_PROMPT2 =>
                    bin <= resize(node, 20); frac <= '0'; bret <= S_PROMPT3; st <= R_BCD;
                when S_PROMPT3 =>
                    ti <= (others => '0');
                    say(A_PROMPT, S_ECHO);
                when S_ECHO =>
                    keep   <= '0';
                    lin_ra <= ti(5 downto 0);
                    if ti = len then st <= S_EOL; else st <= S_ECHO2; end if;
                when S_ECHO2 =>
                    ti <= ti + 1;
                    put(lin_q, S_ECHO);

                -- the rest of the row is cleared (on the serial side: ESC [ K), then the cursor goes
                -- back to where it is in the line
                when S_EOL =>
                    clr_n <= cc; cret <= S_EOL2;
                    if cc = COLS then st <= S_EOL2; else st <= C_CLR; end if;
                when S_EOL2 =>
                    out_ch <= x"1B"; out_stb <= '1'; st <= S_EOL3;
                when S_EOL3 =>
                    out_ch <= x"5B"; out_stb <= '1'; st <= S_EOL4;
                when S_EOL4 =>
                    out_ch <= x"4B"; out_stb <= '1';
                    backn <= len - cpos;
                    st <= S_BACK;
                when S_BACK =>
                    if backn = 0 then
                        if rep = '1' then
                            rep <= '0';
                            putc(LF, S_EXEC);           -- (not into the history again)
                        else
                            st <= S_IDLE;
                        end if;
                    else
                        backn <= backn - 1;
                        put(x"08", S_BACK);
                    end if;

                when S_REDRAW =>                    -- the prompt and the line again, on the same row
                    keep <= '1';
                    put(x"0D", S_PROMPT);
                when S_RIGHT =>                     -- cursor right: the character under it once more
                    put(lin_q, S_IDLE);

                -- a character into the middle of the line: the rest moves up
                when S_INS1 =>
                    lin_ra <= ei(5 downto 0) - 1;
                    if ei = cpos then
                        lin_we <= '1'; lin_wa <= cpos; lin_wd <= kch;
                        len <= len + 1; cpos <= cpos + 1;
                        st <= S_REDRAW;
                    else
                        st <= S_INS2;
                    end if;
                when S_INS2 =>
                    lin_we <= '1'; lin_wa <= ei(5 downto 0); lin_wd <= lin_q;
                    ei <= ei - 1;
                    st <= S_INS1;
                -- the character at ei out of the line: the rest moves down
                when S_DEL1 =>
                    lin_ra <= ei(5 downto 0) + 1;
                    if ei + 1 >= len then
                        len <= len - 1;
                        st <= S_REDRAW;
                    else
                        st <= S_DEL2;
                    end if;
                when S_DEL2 =>
                    lin_we <= '1'; lin_wa <= ei(5 downto 0); lin_wd <= lin_q;
                    ei <= ei + 1;
                    st <= S_DEL1;
                -- the line into the history, then run it
                when S_HS1 =>
                    lin_ra <= ei(5 downto 0);
                    if ei = len then
                        hlen(to_integer(hw)) <= len;
                        hw <= hw + 1;
                        if lin(0) /= x"2F" then
                            ltxt <= hw; ltxt_v <= '1';
                        elsif ltxt = hw then
                            ltxt_v <= '0';              -- (it is being written over)
                        end if;
                        if hcount /= 8 then hcount <= hcount + 1; end if;
                        st <= S_EXEC;
                    else
                        st <= S_HS2;
                    end if;
                when S_HS2 =>
                    hist_we <= '1'; hist_wa <= hw & ei(5 downto 0); hist_wd <= lin_q;
                    ei <= ei + 1;
                    st <= S_HS1;
                -- a line from the history (hslot) into the line
                when S_HL1 =>
                    hist_ra <= hslot & ei(5 downto 0);
                    if ei = len then
                        cpos <= len;
                        st <= S_REDRAW;
                    else
                        st <= S_HL2;
                    end if;
                when S_HL2 =>                       -- (a clock for the history memory)
                    st <= S_HL3;
                when S_HL3 =>
                    lin_we <= '1'; lin_wa <= ei(5 downto 0); lin_wd <= hist_q;
                    ei <= ei + 1;
                    st <= S_HL1;

                -- =========================================================================
                when S_IDLE =>
                    if kf_rp /= kf_wp then
                        k := kf(to_integer(kf_rp));
                        kf_rp <= kf_rp + 1;
                        keylog_r <= keylog_r(55 downto 0) & k;
                        if term_on = '0' then
                            term_on <= '1';                         -- the first key only brings the terminal up
                        elsif k = x"1B" then
                            term_on <= '0';
                        elsif watch = '1' then
                            watch <= '0'; st_want <= '0';
                            putc(LF, S_PROMPT);
                        elsif k = x"0D" or k = x"0A" then
                            hsel <= 0;
                            ei   <= (others => '0');
                            if len /= 0 then
                                putc(LF, S_HS1);
                            elsif ltxt_v = '1' then     -- an empty line: the last line of text again
                                rep   <= '1';
                                hslot <= ltxt;
                                len   <= hlen(to_integer(ltxt));
                                st    <= S_HL1;
                            else
                                putc(LF, S_EXEC);
                            end if;
                        elsif k = x"08" or k = x"7F" then          -- backspace: the character before the cursor
                            if cpos /= 0 then
                                cpos <= cpos - 1;
                                ei   <= resize(cpos, 7) - 1;
                                st   <= S_DEL1;
                            end if;
                        elsif k = x"86" then                        -- delete: the one under it
                            if cpos /= len then
                                ei <= resize(cpos, 7);
                                st <= S_DEL1;
                            end if;
                        elsif k = x"82" then                        -- left
                            if cpos /= 0 then
                                cpos <= cpos - 1;
                                put(x"08", S_IDLE);
                            end if;
                        elsif k = x"83" then                        -- right
                            if cpos /= len then
                                lin_ra <= cpos;
                                cpos   <= cpos + 1;
                                st     <= S_RIGHT;
                            end if;
                        elsif k = x"84" then                        -- home
                            cpos <= (others => '0');
                            st   <= S_REDRAW;
                        elsif k = x"85" then                        -- end
                            cpos <= len;
                            st   <= S_REDRAW;
                        elsif k = x"80" then                        -- up: an earlier line
                            if hsel < hcount then
                                hsel  <= hsel + 1;
                                hslot <= hw - to_unsigned(hsel + 1, 3);
                                len   <= hlen(to_integer(hw - to_unsigned(hsel + 1, 3)));
                                ei    <= (others => '0'); kch <= x"00";
                                st    <= S_HL1;
                            end if;
                        elsif k = x"81" then                        -- down: a later one, or an empty line
                            if hsel > 1 then
                                hsel  <= hsel - 1;
                                hslot <= hw - to_unsigned(hsel - 1, 3);
                                len   <= hlen(to_integer(hw - to_unsigned(hsel - 1, 3)));
                                ei    <= (others => '0'); kch <= x"00";
                                st    <= S_HL1;
                            elsif hsel = 1 then
                                hsel <= 0;
                                len  <= (others => '0'); cpos <= (others => '0');
                                st   <= S_REDRAW;
                            end if;
                        elsif unsigned(k) >= 32 and unsigned(k) < 127 and len /= 63 then
                            if cpos = len then
                                lin_we <= '1'; lin_wa <= len; lin_wd <= k;
                                len <= len + 1; cpos <= cpos + 1;
                                put(k, S_IDLE);
                            else
                                kch <= k;
                                ei  <= resize(len, 7);
                                st  <= S_INS1;
                            end if;
                        end if;
                    elsif msg_pend = '1' then
                        if msg_type = M_STATUS and watch = '1' then
                            mret <= S_IDLE;
                        else
                            mret <= S_PROMPT; keep <= '1';
                        end if;
                        st <= S_MSG;
                    elsif ptick = '1' then
                        ptick    <= '0';
                        tx_id    <= "0011" & std_logic_vector(node);
                        tx_dlc   <= x"0";
                        say_sent <= '0';
                        send(S_IDLE);
                    elsif ltick = '1' then
                        ltick <= '0';
                        li    <= 0;
                        st    <= S_LAB;
                    elsif wtick = '1' then
                        -- ask for the next status; it prints when it arrives
                        st_want  <= '1';
                        tx_id    <= "0011" & std_logic_vector(node);
                        tx_dlc   <= x"0";
                        say_sent <= '0';
                        send(S_IDLE);
                    end if;

                when S_EXEC =>
                    lin_ra   <= to_unsigned(1, 6);
                    say_sent <= '0';
                    if len = 0 then
                        st <= S_PROMPT;
                    elsif lin(0) = x"2F" then           -- '/'
                        st <= S_CMD;
                    else
                        -- text for the node, zero terminated
                        fill_txt <= '1'; fi <= (others => '0');
                        tx_id    <= "0100" & std_logic_vector(node);
                        tx_dlc   <= len_dlc(resize(len, 7) + 1);
                        wait_t   <= CLK_HZ / 5;
                        after_tx <= S_WAIT;
                        st       <= S_FILL;
                    end if;

                when S_WAIT =>                          -- for the answer, before the next prompt
                    if msg_pend = '1' then
                        mret <= S_WAIT;
                        st   <= S_MSG;
                    elsif wait_t = 0 then
                        st <= S_PROMPT;
                    else
                        wait_t <= wait_t - 1;
                    end if;

                when S_CMD =>
                    pi   <= to_unsigned(2, 7);
                    pint <= '0';
                    pgr  <= '0';
                    fill_txt <= '0';
                    after_tx <= S_PROMPT;
                    if lin_q = x"6F" or lin_q = x"64" or lin_q = x"63" or lin_q = x"70" or lin_q = x"76" or lin_q = x"74" then
                        tx_id    <= "0001" & std_logic_vector(node);
                        tx_dlc   <= x"E";               -- 48 bytes
                        say_sent <= '1';
                    end if;
                    case lin_q is
                        when x"68" | x"3F" =>           -- h ?
                            say(A_HELP, S_PROMPT);
                        when x"6E" =>                   -- n
                            pint <= '1'; st <= S_NUM;
                        when x"65" =>                   -- e
                            enum_t <= CLK_HZ / 2;
                            wait_t <= CLK_HZ / 2;
                            tx_id  <= (others => '1'); tx_dlc <= x"0";
                            send(S_WAIT);
                        when x"73" =>                   -- s
                            st_want <= '1';
                            wait_t  <= CLK_HZ / 5;
                            tx_id   <= "0011" & std_logic_vector(node); tx_dlc <= x"0";
                            send(S_WAIT);
                        when x"77" =>                   -- w
                            watch <= '1';
                            say(A_WAITK, S_IDLE);
                        when x"67" =>                   -- g, or g with samples per second
                            if len > 2 then
                                pint <= '1'; pgr <= '1'; st <= S_NUM;
                            else
                                plot_r   <= not plot_r;
                                plot_clr <= '1';
                                if plot_r = '0' then st <= S_GON; else st <= S_PROMPT; end if;
                            end if;
                        when x"66" =>                   -- f: the graph in time or in frequency
                            spec_r <= not spec_r;
                            if plot_r = '0' then
                                plot_r <= '1'; plot_clr <= '1';
                                st <= S_GON;
                            else
                                st <= S_PROMPT;
                            end if;
                        when x"6B" =>                   -- k
                            dvorak_r <= not dvorak_r;
                            if dvorak_r = '0' then say(A_DVORAK, S_PROMPT); else say(A_QWERTY, S_PROMPT); end if;
                        when x"62" =>                   -- b
                            fldi <= 0;
                            st <= S_BUS;
                        when x"61" =>                   -- a
                            ack_r <= not ack_r;
                            if ack_r = '0' then say(A_ACKON, S_PROMPT); else say(A_ACKOFF, S_PROMPT); end if;
                        when x"6F" =>                   -- o
                            c_mode <= x"00"; c_val <= (others => '0'); c_ofs <= to_unsigned(8, 6);
                            fi <= (others => '0'); st <= S_FILL;
                        when x"64" =>                   -- d
                            c_mode <= x"01"; c_val <= (others => '0'); c_ofs <= to_unsigned(8, 6);
                            fi <= (others => '0'); st <= S_FILL;
                        when x"63" =>                   -- c
                            c_mode <= x"02"; c_ofs <= to_unsigned(8, 6);  st <= S_NUM;
                        when x"70" =>                   -- p
                            c_mode <= x"03"; c_ofs <= to_unsigned(12, 6); st <= S_NUM;
                        when x"76" =>                   -- v
                            c_mode <= x"06"; c_ofs <= to_unsigned(16, 6); st <= S_NUM;
                        when x"74" =>                   -- t
                            c_mode <= x"04"; c_ofs <= to_unsigned(20, 6); st <= S_NUM;
                        when others =>
                            say(A_WHAT, S_PROMPT);
                    end case;

                -- ---- a number from the line: [spaces] [-] digits [. digits] ------------------
                when S_NUM =>
                    lin_ra <= pi(5 downto 0);
                    pv <= (others => '0'); pnd <= 0; pdot <= '0'; pany <= '0'; neg <= '0';
                    st <= S_NUM1;
                when S_NUM1 =>                          -- leading spaces and the sign
                    if pi >= len then
                        st <= S_NUMX;
                    elsif lin_q = x"20" then
                        pi <= pi + 1; lin_ra <= pi(5 downto 0) + 1;
                    elsif lin_q = x"2D" then
                        neg <= '1'; pi <= pi + 1; lin_ra <= pi(5 downto 0) + 1; st <= S_NUM2;
                    else
                        st <= S_NUM2;
                    end if;
                when S_NUM2 =>
                    if pi < len and is_digit(lin_q) then
                        if not (pdot = '1' and pnd = 3) then
                            x10 := shift_left(pv, 3) + shift_left(pv, 1);
                            if pv >= 100_000_000 then
                                pv <= (others => '1');                  -- too long: refused below
                            else
                                pv <= x10 + unsigned(lin_q(3 downto 0));
                            end if;
                            if pdot = '1' then pnd <= pnd + 1; end if;
                        end if;
                        pany <= '1';
                        pi <= pi + 1; lin_ra <= pi(5 downto 0) + 1;
                    elsif pi < len and lin_q = x"2E" and pdot = '0' and pint = '0' then
                        pdot <= '1';
                        pi <= pi + 1; lin_ra <= pi(5 downto 0) + 1;
                    else
                        st <= S_NUM3;
                    end if;
                when S_NUM3 =>                          -- spaces after it are fine, anything else is not
                    if pi < len and lin_q = x"20" then
                        pi <= pi + 1; lin_ra <= pi(5 downto 0) + 1;
                    else
                        st <= S_NUMX;
                    end if;
                when S_NUMX =>
                    if pany = '0' or pi < len then          -- no number, or something after it
                        say(A_WHAT, S_PROMPT);
                    elsif pint = '1' and pgr = '1' then
                        -- plot speed: the next step of 1, 2, 5 at or below what was asked
                        if    pv >= 1000 then pper <= CLK_HZ / 1000 - 1; prate <= to_unsigned(1000, 10); pidx <= 9;
                        elsif pv >= 500 then pper <= CLK_HZ / 500 - 1; prate <= to_unsigned(500, 10); pidx <= 8;
                        elsif pv >= 200 then pper <= CLK_HZ / 200 - 1; prate <= to_unsigned(200, 10); pidx <= 7;
                        elsif pv >= 100 then pper <= CLK_HZ / 100 - 1; prate <= to_unsigned(100, 10); pidx <= 6;
                        elsif pv >= 50 then pper <= CLK_HZ / 50 - 1; prate <= to_unsigned(50, 10); pidx <= 5;
                        elsif pv >= 20 then pper <= CLK_HZ / 20 - 1; prate <= to_unsigned(20, 10); pidx <= 4;
                        elsif pv >= 10 then pper <= CLK_HZ / 10 - 1; prate <= to_unsigned(10, 10); pidx <= 3;
                        elsif pv >= 5 then pper <= CLK_HZ / 5 - 1; prate <= to_unsigned(5, 10); pidx <= 2;
                        elsif pv >= 2 then pper <= CLK_HZ / 2 - 1; prate <= to_unsigned(2, 10); pidx <= 1;
                        else pper <= CLK_HZ - 1; prate <= to_unsigned(1, 10); pidx <= 0;
                        end if;
                        plot_r   <= '1';
                        plot_clr <= '1';
                        if plot_r = '0' then st <= S_GON; else st <= S_PROMPT; end if;
                    elsif pint = '1' then
                        if pv < 128 then
                            node <= pv(6 downto 0);
                            plot_clr <= '1';
                            st <= S_PROMPT;
                        else
                            say(A_RANGE, S_PROMPT);
                        end if;
                    elsif pnd /= 3 and pv < 52_428_700 then          -- make it thousandths
                        pv  <= shift_left(pv, 3) + shift_left(pv, 1);
                        pnd <= pnd + 1;
                    elsif pnd /= 3 or pv >= 524_287_000 then
                        say(A_RANGE, S_PROMPT);
                    else
                        st <= S_MUL;
                    end if;
                when S_MUL =>                           -- thousandths * 4096 / 1000 = * 68719477 / 2**24, rounded
                    prod <= pv(29 downto 0) * to_unsigned(68719477, 27);
                    st <= S_MUL1;
                when S_MUL1 =>
                    prod <= prod + 8388608;
                    st <= S_MUL2;
                when S_MUL2 =>
                    mag <= prod(55 downto 24);
                    shn <= (others => '0');
                    st  <= S_NORM;
                when S_NORM =>                          -- fixed point to float: shift the top bit up
                    fi <= (others => '0');
                    if mag = 0 then
                        c_val <= (others => '0');
                        st <= S_FILL;
                    elsif mag(31) = '0' then
                        mag <= shift_left(mag, 1);
                        shn <= shn + 1;
                    else
                        e := to_unsigned(146, 8) - resize(shn, 8);
                        c_val <= neg & std_logic_vector(e) & std_logic_vector(mag(30 downto 8));
                        st <= S_FILL;
                    end if;

                -- ---- fill the frame buffer, then send -------------------------------------------
                when S_FILL =>
                    lin_ra <= fi(5 downto 0);
                    if fi(6) = '1' then
                        fi <= (others => '0');
                        if fill_txt = '1' then st <= S_SEND; else st <= S_PUTF; end if;
                    else
                        st <= S_FILL2;
                    end if;
                when S_FILL2 =>                         -- (lin_q is the character at fi now)
                    txb_we <= '1'; txb_wa <= fi(5 downto 0);
                    if fill_txt = '1' and fi < len then txb_wd <= lin_q; else txb_wd <= (others => '0'); end if;
                    fi <= fi + 1;
                    st <= S_FILL;
                when S_PUTF =>                          -- a MotorCommand: a count as the time stamp, mode, one value
                    txb_we <= '1';
                    fi <= fi + 1;
                    case to_integer(fi) is
                        when 0 => txb_wa <= to_unsigned(0, 6); txb_wd <= std_logic_vector(seq(7 downto 0));
                        when 1 => txb_wa <= to_unsigned(1, 6); txb_wd <= std_logic_vector(seq(15 downto 8));
                        when 2 => txb_wa <= to_unsigned(4, 6); txb_wd <= std_logic_vector(c_mode);
                        when 3 => txb_wa <= c_ofs;     txb_wd <= c_val(7 downto 0);
                        when 4 => txb_wa <= c_ofs + 1; txb_wd <= c_val(15 downto 8);
                        when 5 => txb_wa <= c_ofs + 2; txb_wd <= c_val(23 downto 16);
                        when others =>
                            txb_wa <= c_ofs + 3; txb_wd <= c_val(31 downto 24);
                            seq <= seq + 1;
                            st <= S_SEND;
                    end case;

                when S_BUS =>                           -- /b: the eight numbers of stats
                    if fldi = 10 then
                        putc(LF, S_PROMPT);
                    else
                        if fldi < 8 then
                            hv <= stats(255 - 32 * fldi downto 224 - 32 * fldi);
                        elsif fldi = 8 then
                            hv <= keylog_r(63 downto 32);
                        else
                            hv <= keylog_r(31 downto 0);
                        end if;
                        putc(' ', S_BUS2);
                    end if;
                when S_BUS2 =>
                    fldi <= fldi + 1;
                    hn <= 8; hret <= S_BUS; st <= R_HEX;

                -- the graph covers the upper rows: move the prompt to the bottom of the screen
                when S_GON =>
                    if cr = ROWS - 1 then st <= S_PROMPT; else putc(LF, S_GON); end if;

                -- the text over each strip: name, last value, [lowest .. highest]
                when S_LAB =>
                    if li = 4 then
                        lab_mode <= '0';
                        st <= S_IDLE;
                    else
                        lab_mode <= '1';
                        lab_a <= to_unsigned(li * 64, 8);
                        lj    <= 0;
                        if spec_r = '1' then
                            say(A_G0 + li * T_G0'length, S_SP1);
                        else
                            say(A_G0 + li * T_G0'length, S_LAB1);
                        end if;
                    end if;
                when S_LAB1 =>                          -- one of the three numbers
                    lv := (others => '0');
                    for a in 0 to 3 loop
                        for b in 0 to 2 loop
                            if li = a and lj = b then
                                lv := pstats(96 * a + 32 * b + 31 downto 96 * a + 32 * b);
                            end if;
                        end loop;
                    end loop;
                    neg <= lv(31);
                    if lv(31) = '1' then mag <= unsigned(-signed(lv)); else mag <= unsigned(lv); end if;
                    case lj is
                        when 0 => fret <= S_LAB2;
                        when 1 => fret <= S_LAB4;
                        when others => fret <= S_LAB6;
                    end case;
                    st <= R_FIX;
                when S_LAB2 =>
                    lj <= 1; say(A_GLO, S_LAB1);
                when S_LAB4 =>
                    lj <= 2; say(A_GTO, S_LAB1);
                when S_LAB6 =>
                    say(A_GHI, S_LPAD);
                when S_LAB3 | S_LAB5 =>
                    st <= S_IDLE;
                when S_LPAD =>                          -- blanks to the end of the strip's 64 characters
                    if lab_a(5 downto 0) = 63 then
                        li <= li + 1;
                        putc(' ', S_LAB);
                    else
                        putc(' ', S_LPAD);
                    end if;
                -- in frequency: name, peak f Hz, [lowest .. highest Hz], what the dotted lines are
                when S_SP1 =>
                    say(A_SPK, S_SP2);
                when S_SP2 =>                           -- bin * rate / 1024, as 12-bit fixed point: * 4
                    pkv := (others => '0');
                    for a in 0 to 3 loop
                        if li = a then pkv := unsigned(peaks(10 * a + 9 downto 10 * a)); end if;
                    end loop;
                    neg <= '0';
                    mag <= resize(shift_left(resize(pkv * prate, 32), 2), 32);
                    fret <= S_SP3; st <= R_FIX;
                when S_SP3 =>
                    say(A_SHZ, S_SP4);
                when S_SP4 =>
                    neg <= '0'; mag <= shift_left(resize(prate, 32), 2);
                    fret <= S_SP5; st <= R_FIX;
                when S_SP5 =>
                    say(A_GTO, S_SP6);
                when S_SP6 =>
                    neg <= '0'; mag <= shift_left(resize(prate, 32), 11);
                    fret <= S_SP7; st <= R_FIX;
                when S_SP7 =>
                    say(A_SEND, S_SP8);
                when S_SP8 =>
                    case pidx is
                        when 0 => say(A_D0, S_SP9);
                        when 1 | 2 | 3 => say(A_D1, S_SP9);
                        when 4 | 5 | 6 => say(A_D2, S_SP9);
                        when others => say(A_D3, S_SP9);
                    end case;
                when S_SP9 =>
                    say(A_SX, S_LPAD);

                when S_SEND =>
                    tx_go <= '1';
                    st <= S_SENDW;
                when S_SENDW =>
                    if tx_done = '1' then
                        if tx_ok = '0' then
                            watch <= '0'; st_want <= '0'; plot_r <= '0';
                            if cc /= 0 then putc(LF, S_FAIL); else st <= S_FAIL; end if;
                        elsif say_sent = '1' then
                            say(A_SENT, after_tx);
                        else
                            st <= after_tx;
                        end if;
                    end if;
                when S_FAIL =>
                    say(A_NOSEND, S_PROMPT);

                -- =========================================================================
                -- a frame from the bus
                when S_MSG =>
                    cap_ra <= (others => '0');
                    ti     <= (others => '0');
                    tend   <= msg_len;
                    longp  <= '0';
                    fldi   <= 0;
                    case msg_type is
                        when M_TEXT   => st <= S_TEXT;
                        when M_STATUS => st <= S_STAT;
                        when M_ENUM   => st <= S_ENUM;
                    end case;
                    -- on a fresh line, unless it is the watch line being redrawn
                    if msg_type = M_STATUS and watch = '1' then
                        put(x"0D", S_STAT);
                    elsif cc /= 0 then
                        case msg_type is
                            when M_TEXT   => putc(LF, S_TEXT);
                            when M_STATUS => putc(LF, S_STAT);
                            when M_ENUM   => putc(LF, S_ENUM);
                        end case;
                    end if;

                -- text: as it is, or behind the 8-byte header of a "long packet"
                when S_TEXT =>
                    cap_ra <= to_unsigned(1, 6);
                    if cap_q = x"00" then st <= S_TEXT1; else st <= S_TEXT2; cap_ra <= (others => '0'); end if;
                when S_TEXT1 =>
                    if cap_q = x"02" then
                        ti <= to_unsigned(8, 7); cap_ra <= to_unsigned(8, 6);
                        longp <= '1';               -- the pieces follow each other without a line end
                        st <= S_TEXT2;
                    else
                        st <= S_MSGE;                   -- some other control packet: nothing to show
                    end if;
                when S_TEXT2 =>                         -- (one clock for cap_q)
                    if ti >= tend then st <= S_MSGE; else st <= S_TEXT3; end if;
                when S_TEXT3 =>
                    ti <= ti + 1;
                    cap_ra <= ti(5 downto 0) + 1;
                    c8 := unsigned(cap_q);
                    if c8 = 0 then
                        st <= S_MSGE;
                    elsif c8 = 10 or (c8 >= 32 and c8 < 127) then
                        put(cap_q, S_TEXT2);
                    elsif c8 = 9 then
                        putc(' ', S_TEXT2);
                    else
                        st <= S_TEXT2;
                    end if;

                -- MotorStatus: label, value, for each field in FLDS
                when S_STAT =>
                    if fldi = FLDS'length then
                        say(A_PAD, S_MSGE);
                    else
                        bytei <= 0;
                        cap_ra <= to_unsigned(FLDS(fldi).ofs, 6);
                        say(FLDS(fldi).lab, S_STAT1);
                    end if;
                when S_STAT1 =>                         -- four bytes, low one first
                    cap_ra <= cap_ra + 1;
                    hv <= cap_q & hv(31 downto 8);
                    if bytei = 3 then st <= S_STAT2; else bytei <= bytei + 1; end if;
                when S_STAT2 =>
                    fldi <= fldi + 1;
                    case FLDS(fldi).kind is
                        when K_FLOAT => fret <= S_STAT; st <= R_FLT;
                        when K_HEX2  => hn <= 2; hret <= S_STAT; st <= R_HEX;
                        when K_HEX8  => hn <= 8; hret <= S_STAT; st <= R_HEX;
                    end case;

                when S_ENUM =>
                    say(A_NODE, S_ENUM2);
                when S_ENUM2 =>
                    bin <= resize(unsigned(msg_node), 20); frac <= '0'; bret <= S_MSGE; st <= R_BCD;

                when S_MSGE =>                          -- end the line (the watch line stays open)
                    if msg_type = M_TEXT then wait_t <= CLK_HZ / 10; end if;
                    if msg_type = M_STATUS then wait_t <= 0; end if;
                    if cc /= 0 and not (msg_type = M_STATUS and watch = '1') and longp = '0' then
                        putc(LF, S_MSGX);
                    else
                        st <= S_MSGX;
                    end if;
                when S_MSGX =>
                    msg_done <= '1';
                    st <= S_MSGY;
                when S_MSGY =>                          -- (a clock for the queue to move on)
                    st <= mret;

                -- =========================================================================
                -- subroutines
                when R_STR =>                           -- the text at sp, to its zero
                    st <= R_STR2;
                when R_STR2 =>
                    if rom_q = x"00" then
                        st <= ret;
                    else
                        sp <= sp + 1;
                        put(rom_q, R_STR);
                    end if;

                when R_HEX =>                           -- the low hn digits of hv
                    if hn = 0 then
                        st <= hret;
                    else
                        dg := unsigned(hv(hn * 4 - 1 downto hn * 4 - 4));
                        hn <= hn - 1;
                        if dg < 10 then
                            put(std_logic_vector(x"30" + resize(dg, 8)), R_HEX);
                        else
                            put(std_logic_vector(x"57" + resize(dg, 8)), R_HEX);
                        end if;
                    end if;

                when R_FLT =>                           -- the float in hv, as [-]digits.ddd
                    e   := unsigned(hv(30 downto 23));
                    neg <= hv(31);
                    mag <= x"00" & '1' & unsigned(hv(22 downto 0));
                    if e = 255 then
                        say(A_NAN, fret);
                    elsif e > 145 then
                        say(A_OVF, fret);
                    elsif e < 114 then
                        mag <= (others => '0'); st <= R_FIX;
                    elsif e >= 138 then
                        shl <= '1'; shn <= resize(e - 138, 6); st <= R_FLT1;
                    else
                        shl <= '0'; shn <= resize(138 - e, 6); st <= R_FLT1;
                    end if;
                when R_FLT1 =>
                    if shn = 0 then
                        st <= R_FIX;
                    else
                        shn <= shn - 1;
                        if shl = '1' then mag <= shift_left(mag, 1); else mag <= shift_right(mag, 1); end if;
                    end if;

                when R_FIX =>                           -- neg, mag (12 fraction bits)
                    if neg = '1' and mag /= 0 then putc('-', R_FIX1); else st <= R_FIX1; end if;
                when R_FIX1 =>
                    mag <= mag + 2;                 -- half a thousandth, so that the last place is rounded
                    st  <= R_FIX1B;
                when R_FIX1B =>
                    bin <= mag(31 downto 12); frac <= '0'; bret <= R_FIX2; st <= R_BCD;
                when R_FIX2 =>
                    putc('.', R_FIX3);
                when R_FIX3 =>                          -- the fraction as thousandths: * 1000 / 4096
                    fr := resize(mag(11 downto 0), 22);
                    f  := shift_left(fr, 10) - shift_left(fr, 4) - shift_left(fr, 3);
                    bin <= resize(f(21 downto 12), 20); frac <= '1'; bret <= fret; st <= R_BCD;

                when R_BCD =>                           -- bin in decimal; frac: exactly three digits
                    bcd <= (others => '0');
                    bn  <= 20;
                    st  <= R_BCD1;
                when R_BCD1 =>
                    if bn = 0 then
                        if frac = '1' then dn <= 2; else dn <= 5; end if;
                        dfin <= '0'; lead <= '0';
                        st <= R_DIG;
                    else
                        b := bcd;
                        for i in 0 to 5 loop
                            if b(i * 4 + 3 downto i * 4) >= 5 then
                                b(i * 4 + 3 downto i * 4) := b(i * 4 + 3 downto i * 4) + 3;
                            end if;
                        end loop;
                        bcd <= b(22 downto 0) & bin(19);
                        bin <= bin(18 downto 0) & '0';
                        bn  <= bn - 1;
                    end if;
                when R_DIG =>
                    if dfin = '1' then
                        st <= bret;
                    else
                        dg := bcd(dn * 4 + 3 downto dn * 4);
                        if dn = 0 then dfin <= '1'; else dn <= dn - 1; end if;
                        if frac = '1' or lead = '1' or dg /= 0 or dn = 0 then
                            lead <= '1';
                            put(std_logic_vector(x"30" + resize(dg, 8)), R_DIG);
                        end if;
                    end if;

                -- one character to the screen and the serial port
                -- (a new line goes to the serial port as CR LF, also where the screen wraps)
                when C_PUT =>
                    out_ch <= ch; out_stb <= '1';
                    st <= cret;
                    nl := false;
                    if lab_mode = '1' then              -- into a strip's label: 64 characters each
                        out_stb <= '0';
                        lab_we <= '1'; lab_addr <= std_logic_vector(lab_a); lab_data <= ch;
                        if lab_a(5 downto 0) /= 63 then lab_a <= lab_a + 1; end if;
                    elsif ch = x"0A" then
                        nl := true;
                        out_stb <= '0';
                    elsif ch = x"0D" then
                        cc <= (others => '0');
                    elsif ch = x"08" then               -- cursor left
                        if cc /= 0 then cc <= cc - 1; end if;
                    else
                        scr_we <= '1'; scr_data <= ch;
                        scr_addr <= std_logic_vector(top + cr) & std_logic_vector(cc);
                        if cc = COLS - 1 then nl := true; else cc <= cc + 1; end if;
                    end if;
                    if nl then
                        cc <= (others => '0');
                        st <= C_NL1;
                        if cr = ROWS - 1 then
                            top    <= top + 1;          -- scroll: the row that comes in at the bottom is cleared
                            clr_n  <= (others => '0');
                            scroll <= '1';
                        else
                            cr <= cr + 1;
                            scroll <= '0';
                        end if;
                    end if;
                when C_NL1 =>
                    out_ch <= x"0D"; out_stb <= '1';
                    st <= C_NL2;
                when C_NL2 =>
                    out_ch <= x"0A"; out_stb <= '1';
                    if scroll = '1' then st <= C_CLR; else st <= cret; end if;
                when C_CLR =>
                    scr_we <= '1'; scr_data <= x"20";
                    scr_addr <= std_logic_vector(top + cr) & std_logic_vector(clr_n);
                    clr_n <= clr_n + 1;
                    if clr_n = COLS - 1 then st <= cret; end if;
            end case;
        end if;
    end process;
end architecture rtl;
