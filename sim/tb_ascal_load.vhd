-- SPDX-License-Identifier: GPL-2.0-or-later
--
-- MiSTerStation menu core: DDR load of the Template's scaler (ascal) in
-- framebuffer mode at a 1080p60 output, the way Main shows its Linux
-- framebuffer on the official menu. Counts the bytes ascal reads per output
-- frame for a framebuffer of FB_W x FB_H at 32 bpp.
--
--   ghdl -r tb_ascal_load -gFB_W=1920 -gFB_H=1080
--
-- Copyright (C) 2026 MiSTerStation contributors

LIBRARY ieee;
USE ieee.std_logic_1164.ALL;
USE ieee.numeric_std.ALL;

ENTITY tb_ascal_load IS
	GENERIC (
		FB_W   : natural := 1920;
		FB_H   : natural := 1080;
		NFRAMES : natural := 3   -- blocks of 64 output lines
	);
END ENTITY;

ARCHITECTURE sim OF tb_ascal_load IS
	SIGNAL o_clk   : std_logic := '0';   -- 148.5 MHz
	SIGNAL avl_clk : std_logic := '0';   -- 100 MHz
	SIGNAL i_clk   : std_logic := '0';
	SIGNAL reset_na : std_logic := '0';

	SIGNAL o_r, o_g, o_b : unsigned(7 DOWNTO 0);
	SIGNAL o_hs, o_vs, o_de, o_vbl, o_brd : std_logic;
	SIGNAL o_lltune : unsigned(15 DOWNTO 0);

	SIGNAL avl_waitrequest   : std_logic := '0';
	SIGNAL avl_readdata      : std_logic_vector(127 DOWNTO 0) := (OTHERS => '0');
	SIGNAL avl_readdatavalid : std_logic := '0';
	SIGNAL avl_burstcount    : std_logic_vector(7 DOWNTO 0);
	SIGNAL avl_writedata     : std_logic_vector(127 DOWNTO 0);
	SIGNAL avl_address       : std_logic_vector(27 DOWNTO 0);
	SIGNAL avl_write, avl_read : std_logic;
	SIGNAL avl_byteenable    : std_logic_vector(15 DOWNTO 0);

	SIGNAL done : boolean := false;
	SIGNAL beats_total : natural := 0;
BEGIN
	o_clk   <= NOT o_clk   AFTER 3367 ps WHEN NOT done;
	avl_clk <= NOT avl_clk AFTER 5000 ps WHEN NOT done;
	i_clk   <= NOT i_clk   AFTER 5000 ps WHEN NOT done;

	dut : ENTITY work.ascal
	GENERIC MAP (
		RAMBASE  => x"20000000",
		RAMSIZE  => x"00800000",
		PALETTE2 => false,
		FRAC     => 8,
		N_BURST  => 2048,
		N_DW     => 128,
		N_AW     => 28
	)
	PORT MAP (
		i_r => x"00", i_g => x"00", i_b => x"00",
		i_hs => '0', i_vs => '0', i_fl => '0', i_de => '0', i_ce => '1', i_clk => i_clk,
		o_r => o_r, o_g => o_g, o_b => o_b, o_hs => o_hs, o_vs => o_vs, o_de => o_de,
		o_vbl => o_vbl, o_brd => o_brd, o_ce => '1', o_clk => o_clk,
		o_fb_ena => '1', o_fb_hsize => FB_W, o_fb_vsize => FB_H,
		o_fb_format => "010110",                        -- 32 bpp, RxB, as Main
		o_fb_base => x"22001000",
		o_fb_stride => to_unsigned(FB_W * 4, 14),
		o_lltune => o_lltune,
		iauto => '1', himin => 0, himax => 0, vimin => 0, vimax => 0,
		run => '1', freeze => '0', mode => "01000",     -- nearest, as LFB_FLT = 0
		htotal => 2200, hsstart => 2008, hsend => 2052, hdisp => 1920, hmin => 0, hmax => 1919,
		vtotal => 1125, vsstart => 1084, vsend => 1089, vdisp => 1080, vmin => 0, vmax => 1079,
		poly_clk => i_clk, poly_dw => (OTHERS => '0'), poly_a => (OTHERS => '0'), poly_wr => '0',
		avl_clk => avl_clk, avl_waitrequest => avl_waitrequest, avl_readdata => avl_readdata,
		avl_readdatavalid => avl_readdatavalid, avl_burstcount => avl_burstcount,
		avl_writedata => avl_writedata, avl_address => avl_address, avl_write => avl_write,
		avl_read => avl_read, avl_byteenable => avl_byteenable,
		reset_na => reset_na
	);

	reset_na <= '1' AFTER 100 ns;

	-- Avalon slave: accepts every command, returns read bursts after 20
	-- clocks, one beat per clock; counts the beats read
	slave : PROCESS (avl_clk)
		TYPE q_t IS ARRAY (0 TO 63) OF natural;
		VARIABLE q_beats : q_t;
		VARIABLE q_time  : q_t;
		VARIABLE qr, qw  : natural := 0;
		VARIABLE cyc     : natural := 0;
		VARIABLE left    : natural := 0;
	BEGIN
		IF rising_edge(avl_clk) THEN
			cyc := cyc + 1;
			avl_readdatavalid <= '0';
			IF avl_read = '1' THEN
				q_beats(qw MOD 64) := to_integer(unsigned(avl_burstcount));
				q_time(qw MOD 64) := cyc + 20;
				qw := qw + 1;
			END IF;
			IF left = 0 AND qr /= qw AND q_time(qr MOD 64) <= cyc THEN
				left := q_beats(qr MOD 64);
				qr := qr + 1;
			END IF;
			IF left > 0 THEN
				avl_readdatavalid <= '1';
				left := left - 1;
			END IF;
		END IF;
	END PROCESS;

	-- bytes read per block of 64 output lines (a whole frame takes about
	-- half an hour of GHDL time): the per-frame load is 1080 / 64 times that
	count : PROCESS (o_clk)
		VARIABLE lines  : natural := 0;
		VARIABLE blocks : natural := 0;
		VARIABLE old_de : std_logic := '0';
		VARIABLE mark   : natural := 0;
	BEGIN
		IF rising_edge(o_clk) THEN
			IF old_de = '1' AND o_de = '0' THEN
				lines := lines + 1;
				IF lines MOD 64 = 0 THEN
					REPORT "fb " & integer'image(FB_W) & "x" & integer'image(FB_H) &
					       ": output lines " & integer'image(lines - 64) & "-" & integer'image(lines - 1) & ": " &
					       integer'image((beats_total - mark) * 16) & " bytes read, " &
					       integer'image((beats_total - mark) * 16 / 64 * 1080 * 60 / 1000000) & " MB/s at 1080p60";
					mark := beats_total;
					blocks := blocks + 1;
					IF blocks >= NFRAMES THEN
						done <= true;
					END IF;
				END IF;
			END IF;
			old_de := o_de;
		END IF;
	END PROCESS;

	beats_cnt : PROCESS (avl_clk)
	BEGIN
		IF rising_edge(avl_clk) THEN
			IF avl_readdatavalid = '1' THEN
				beats_total <= beats_total + 1;
			END IF;
		END IF;
	END PROCESS;
END ARCHITECTURE;
