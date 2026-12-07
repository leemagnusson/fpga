-- Video modes for the VGA status screen. All are made from the board's
-- 100 MHz with one MMCM: pixel clock = 100 MHz * mult / div / odiv.
--
--   0   640 x 480  @ 60 Hz   25.0 MHz   (25.175 nominal; every monitor takes it)
--   1  1280 x 720  @ 60 Hz   74.25 MHz
--   2  1920 x 1080 @ 60 Hz  148.5 MHz
--   3  1920 x 2160 @ 30 Hz  148.5 MHz   not a standard mode: 1080p with twice
--                                       the lines, for a monitor showing two
--                                       inputs side by side. May not be accepted.
--   4  1280 x 1024 @ 60 Hz  108.0 MHz
--
-- scale is the size of one font pixel: the 5 x 7 font sits in a cell of
-- 6 x 8 font pixels.
package vga_pkg is
    type t_vmode is record
        h_act, h_fp, h_sync, h_bp : natural;
        v_act, v_fp, v_sync, v_bp : natural;
        sync_pos : boolean;                 -- both sync pulses positive
        mult     : real;
        div      : natural;
        odiv     : real;
        scale    : natural;
        fps      : natural;                 -- frames per second (sets the scroll speeds)
    end record;
    type t_vmodes is array (natural range <>) of t_vmode;
    constant VMODES : t_vmodes(0 to 4) := (
        0 => ( 640,  16,  96,  48,  480, 10, 2, 33, false, 10.0,   1, 40.0, 2, 60),
        1 => (1280, 110,  40, 220,  720,  5, 5, 20, true,  37.125, 5, 10.0, 3, 60),
        2 => (1920,  88,  44, 148, 1080,  4, 5, 36, true,  37.125, 5,  5.0, 4, 60),
        3 => (1920,  88,  44, 148, 2160,  8, 10, 72, true, 37.125, 5,  5.0, 4, 30),
        4 => (1280,  48, 112, 248, 1024,  1, 3, 38, true,  54.0,   5, 10.0, 3, 60));

    -- The bus view (vga_scope) below the graphs: bus waveform, bit ticks, a band of decoder
    -- states and a band of data bytes. Labels in the bands are always at font scale 2.
    constant SC_LS : natural := 2;                       -- label scale
    constant SC_BH : natural := 8 * SC_LS + 4;           -- height of a band
    function sc_wave_h(scale : natural) return natural;  -- height of the waveform row
    function sc_tick_h(scale : natural) return natural;
    function sc_body_h(scale : natural) return natural;  -- all rows and the gaps between them
end package vga_pkg;

package body vga_pkg is
    function sc_wave_h(scale : natural) return natural is
    begin
        return 12 * scale;
    end function;
    function sc_tick_h(scale : natural) return natural is
    begin
        return 3 * scale;
    end function;
    function sc_body_h(scale : natural) return natural is
    begin
        return sc_wave_h(scale) + sc_tick_h(scale) + 2 + SC_BH + 2 + SC_BH + 2;
    end function;
end package body vga_pkg;
