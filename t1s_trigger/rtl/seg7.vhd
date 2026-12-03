-- Four-digit multiplexed seven-segment display (Basys 3: common anode,
-- anodes and segments active low). Shows a 16-bit binary value in decimal;
-- dp lights the decimal point of the selected digits.
--
--   pair = '0': one number, 0..9999 (larger values show 9999), leading zeros blank
--   pair = '1': two numbers, value(15..8) on the left and value(7..0) on the
--               right, 0..99 each (larger values show 99), zeros kept
--
-- The conversion is a shift-and-add-3 loop that runs all the time, one result
-- every 17 clocks; a pair is converted as left * 100 + right.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity seg7 is
    generic (
        REFRESH_BITS : positive := 18              -- each digit is lit for 2**(REFRESH_BITS-2) clocks
    );
    port (
        clk   : in  std_logic;
        value : in  std_logic_vector(15 downto 0);
        pair  : in  std_logic := '0';
        dp    : in  std_logic_vector(3 downto 0);  -- '1' = point on, bit 0 = rightmost digit
        seg   : out std_logic_vector(6 downto 0);  -- a..g, active low
        dp_o  : out std_logic;                     -- active low
        an    : out std_logic_vector(3 downto 0)   -- active low
    );
end entity seg7;

architecture rtl of seg7 is
    signal refresh : unsigned(REFRESH_BITS - 1 downto 0) := (others => '0');
    signal nib     : std_logic_vector(3 downto 0);
    signal digit   : integer range 0 to 3;

    signal v_in    : unsigned(13 downto 0);                        -- 0..9999
    signal sh_bin  : unsigned(13 downto 0) := (others => '0');
    signal sh_bcd  : unsigned(15 downto 0) := (others => '0');
    signal step    : unsigned(3 downto 0) := (others => '0');
    signal sh_pair : std_logic := '0';
    signal bcd     : std_logic_vector(15 downto 0) := (others => '0');   -- four digits, nibble 0 = rightmost
    signal blank   : std_logic_vector(3 downto 0) := (others => '0');
begin
    -- ---- what to convert -----------------------------------------------------
    process (all)
        variable hi, lo : unsigned(6 downto 0);
    begin
        if pair = '1' then
            if unsigned(value(15 downto 8)) > 99 then hi := to_unsigned(99, 7); else hi := unsigned(value(14 downto 8)); end if;
            if unsigned(value(7 downto 0))  > 99 then lo := to_unsigned(99, 7); else lo := unsigned(value(6 downto 0));  end if;
            -- hi * 100 = hi * (64 + 32 + 4)
            v_in <= resize(hi & "000000", 14) + resize(hi & "00000", 14) + resize(hi & "00", 14) + lo;
        elsif unsigned(value) > 9999 then
            v_in <= to_unsigned(9999, 14);
        else
            v_in <= unsigned(value(13 downto 0));
        end if;
    end process;

    -- ---- binary to decimal ---------------------------------------------------
    process (clk)
        variable d : unsigned(15 downto 0);
    begin
        if rising_edge(clk) then
            if step = 14 then
                bcd      <= std_logic_vector(sh_bcd);
                blank(0) <= '0';
                if sh_pair = '0' and sh_bcd(15 downto 4) = 0 then blank(1) <= '1'; else blank(1) <= '0'; end if;
                if sh_pair = '0' and sh_bcd(15 downto 8) = 0 then blank(2) <= '1'; else blank(2) <= '0'; end if;
                if sh_pair = '0' and sh_bcd(15 downto 12) = 0 then blank(3) <= '1'; else blank(3) <= '0'; end if;
                sh_bin  <= v_in;
                sh_pair <= pair;
                sh_bcd  <= (others => '0');
                step    <= (others => '0');
            else
                d := sh_bcd;
                for i in 0 to 3 loop                        -- a digit of 5 or more carries when doubled
                    if d(4 * i + 3 downto 4 * i) >= 5 then
                        d(4 * i + 3 downto 4 * i) := d(4 * i + 3 downto 4 * i) + 3;
                    end if;
                end loop;
                sh_bcd <= d(14 downto 0) & sh_bin(13);
                sh_bin <= sh_bin(12 downto 0) & '0';
                step   <= step + 1;
            end if;
        end if;
    end process;

    -- ---- digit multiplexing --------------------------------------------------
    process (clk)
    begin
        if rising_edge(clk) then
            refresh <= refresh + 1;
        end if;
    end process;

    digit <= to_integer(refresh(REFRESH_BITS - 1 downto REFRESH_BITS - 2));
    with digit select nib <=
        bcd(3 downto 0)   when 0,
        bcd(7 downto 4)   when 1,
        bcd(11 downto 8)  when 2,
        bcd(15 downto 12) when others;

    an   <= "1110" when digit = 0 else
            "1101" when digit = 1 else
            "1011" when digit = 2 else
            "0111";
    dp_o <= not dp(digit);

    seg <= "1111111" when blank(digit) = '1' else
           "1000000" when nib = x"0" else
           "1111001" when nib = x"1" else
           "0100100" when nib = x"2" else
           "0110000" when nib = x"3" else
           "0011001" when nib = x"4" else
           "0010010" when nib = x"5" else
           "0000010" when nib = x"6" else
           "1111000" when nib = x"7" else
           "0000000" when nib = x"8" else
           "0010000";
end architecture rtl;
