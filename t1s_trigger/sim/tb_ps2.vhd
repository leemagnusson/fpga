-- Testbench for the keyboard receiver: PS/2 frames in, characters out, in
-- both layouts, with shift, caps lock, control, key releases, the cursor
-- keys and a frame with bad parity.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.env.finish;

entity tb_ps2 is
end entity tb_ps2;

architecture sim of tb_ps2 is
    signal clk      : std_logic := '0';
    signal pclk, pdat : std_logic := '1';
    signal dvorak   : std_logic := '0';
    signal key      : std_logic_vector(7 downto 0);
    signal key_stb  : std_logic;
    signal got      : string(1 to 64) := (others => ' ');
    signal n        : natural := 0;
    signal clear    : std_logic := '0';
begin
    clk <= not clk after 5 ns;

    dut : entity work.ps2_kbd
        port map (clk => clk, ps2_clk => pclk, ps2_data => pdat, dvorak => dvorak, key => key, key_stb => key_stb, raw => open);

    process (clk)
    begin
        if rising_edge(clk) then
            if clear = '1' then
                n <= 0;
            elsif key_stb = '1' then
                got(n + 1) <= character'val(to_integer(unsigned(key)));
                n <= n + 1;
            end if;
        end if;
    end process;

    process
        variable errors : natural := 0;

        procedure code(c : natural; bad_parity : boolean := false) is
            variable v : std_logic_vector(7 downto 0) := std_logic_vector(to_unsigned(c, 8));
            variable p : std_logic := '1';
            procedure bit_out(b : std_logic) is
            begin
                pdat <= b; wait for 20 us;
                pclk <= '0'; wait for 40 us;
                pclk <= '1'; wait for 20 us;
            end procedure;
        begin
            bit_out('0');
            for i in 0 to 7 loop
                bit_out(v(i)); p := p xor v(i);
            end loop;
            if bad_parity then p := not p; end if;
            bit_out(p);
            bit_out('1');
            wait for 100 us;
        end procedure;
        procedure press(c : natural) is
        begin
            code(c); code(16#F0#); code(c);
        end procedure;
        procedure ext(c : natural) is
        begin
            code(16#E0#); code(c); code(16#E0#); code(16#F0#); code(c);
        end procedure;

        procedure expect(name : string; s : string) is
        begin
            wait for 200 us;
            if n /= s'length or got(1 to n) /= s then
                report name & ": got '" & got(1 to n) & "' (" & integer'image(n) & "), expected '" & s & "'" severity error;
                errors := errors + 1;
            else
                report name & ": ok";
            end if;
            clear <= '1'; wait for 100 ns; clear <= '0'; wait for 100 ns;
        end procedure;
    begin
        wait for 1 ms;
        -- QWERTY: a, shift-a, 1, shift-1, ;, shift-/, Enter
        press(16#1C#);
        code(16#12#); press(16#1C#); press(16#16#); press(16#4A#); code(16#F0#); code(16#12#);
        press(16#16#); press(16#4C#); press(16#5A#);
        expect("qwerty", "aA!?1;" & character'val(13));

        -- caps lock on: letters only; control-c
        press(16#58#); press(16#1C#); press(16#16#); press(16#58#);
        code(16#14#); press(16#21#); code(16#F0#); code(16#14#);
        expect("caps and control", "A1" & character'val(3));

        -- cursor keys, delete, keypad enter; a frame with bad parity is dropped
        ext(16#75#); ext(16#72#); ext(16#6B#); ext(16#74#); ext(16#6C#); ext(16#69#); ext(16#71#); ext(16#5A#);
        code(16#1C#, true); code(16#F0#); code(16#1C#);
        expect("cursor keys", character'val(16#80#) & character'val(16#81#) & character'val(16#82#) & character'val(16#83#)
               & character'val(16#84#) & character'val(16#85#) & character'val(16#86#) & character'val(13));

        -- Dvorak: the keys marked / n space 5 on a QWERTY board, then s d f, shift-z, the - key, keypad -
        dvorak <= '1';
        press(16#54#); press(16#4B#); press(16#29#); press(16#2E#);          -- [ l space 5  ->  / n space 5
        press(16#1B#); press(16#23#); press(16#2B#);                          -- s d f        ->  o e u
        code(16#12#); press(16#1A#); code(16#F0#); code(16#12#);              -- shift-z      ->  :
        press(16#4E#); press(16#7B#);                                         -- -, keypad -  ->  [ -
        expect("dvorak", "/n 5oeu:[-");

        if errors = 0 then
            report "TB PASSED";
        else
            report "TB FAILED: " & integer'image(errors) & " errors" severity failure;
        end if;
        finish;
    end process;
end architecture sim;
