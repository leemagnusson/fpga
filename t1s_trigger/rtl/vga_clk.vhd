-- Pixel clock for the VGA status screen: one MMCM from the board's 100 MHz,
-- set up for the chosen video mode (see vga_pkg).
-- Simulation (G_SIM): a clock of the same frequency that runs while clk_in
-- does, so a testbench that stops its clock to end the run still ends.
library ieee;
use ieee.std_logic_1164.all;
library unisim;
use unisim.vcomponents.all;   -- real primitives in Vivado, ci/unisim_stub.vhd elsewhere
use work.vga_pkg.all;

entity vga_clk is
    generic (
        G_SIM : boolean := false;
        MODE  : natural := 2
    );
    port (
        clk_in : in  std_logic;          -- 100 MHz
        pclk   : out std_logic;
        locked : out std_logic
    );
end entity vga_clk;

architecture rtl of vga_clk is
    constant M : t_vmode := VMODES(MODE);
    signal fb, fb_b, c0 : std_logic;
    signal sim_clk : std_logic := '0';
    signal alive   : boolean := false;
begin
    gen_sim : if G_SIM generate
        process
        begin
            wait on clk_in for 1 us;
            alive <= clk_in'event;
        end process;
        sim_clk <= not sim_clk after (5.0 * real(M.div) * M.odiv / M.mult) * 1 ns when alive else '0';
        pclk    <= sim_clk;
        locked  <= '1';
    end generate;

    gen_syn : if not G_SIM generate
        u_mmcm : MMCME2_BASE
            generic map (
                CLKIN1_PERIOD => 10.0, CLKFBOUT_MULT_F => M.mult, DIVCLK_DIVIDE => M.div,
                CLKOUT0_DIVIDE_F => M.odiv)
            port map (
                CLKIN1 => clk_in, CLKFBIN => fb_b, CLKFBOUT => fb, CLKFBOUTB => open,
                CLKOUT0 => c0, CLKOUT0B => open, CLKOUT1 => open, CLKOUT1B => open,
                CLKOUT2 => open, CLKOUT2B => open, CLKOUT3 => open, CLKOUT3B => open,
                CLKOUT4 => open, CLKOUT5 => open, CLKOUT6 => open,
                LOCKED => locked, PWRDWN => '0', RST => '0');
        u_bfb : BUFG port map (O => fb_b, I => fb);
        u_b0  : BUFG port map (O => pclk, I => c0);
    end generate;
end architecture rtl;
