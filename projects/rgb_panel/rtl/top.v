/*
 * top.v
 *
 * Copyright (C) 2019  Sylvain Munaut <tnt@246tNt.com>
 * All rights reserved.
 *
 * BSD 3-clause, see LICENSE.bsd
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *     * Redistributions of source code must retain the above copyright
 *       notice, this list of conditions and the following disclaimer.
 *     * Redistributions in binary form must reproduce the above copyright
 *       notice, this list of conditions and the following disclaimer in the
 *       documentation and/or other materials provided with the distribution.
 *     * Neither the name of the <organization> nor the
 *       names of its contributors may be used to endorse or promote products
 *       derived from this software without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
 * WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 * DISCLAIMED. IN NO EVENT SHALL <COPYRIGHT HOLDER> BE LIABLE FOR ANY
 * DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
 * (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
 * LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
 * ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
 * SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 *
 * vim: ts=4 sw=4
 */

`default_nettype none

`define STREAM
//`define PATTERN
//`define VIDEO
`define NO_PLL	// SB_PLL40_PAD requires an external package-pin clock; internal SB_HFOSC can't feed it

module top (
	// RGB panel PMOD - connector P1 (J13)
	output wire [4:0] hub75_addr,
	output wire [5:0] hub75_data,
	output wire hub75_clk,
	output wire hub75_le,
	output wire hub75_blank,

	// RGB panel PMOD - connector P2 (J14), data only. addr/clk/le/blank
	// are hardware-shared with P1 above (the board fans the same FPGA
	// pins out to both connectors via its level shifters), so only a
	// second data bus is needed here.
	output wire [5:0] hub75_data2,

	// SPI Flash interface
`ifdef VIDEO
	output wire flash_mosi,
	input  wire flash_miso,
	output wire flash_cs_n,
	output wire flash_clk,
`endif

	// SPI Slave interface
`ifdef STREAM
	input  wire slave_mosi,
	output wire slave_miso,
	input  wire slave_cs_n,
	input  wire slave_clk,
`endif

	// PMOD2 buttons
	input  wire [2:0] pmod_btn
);

	// Params
	localparam integer N_BANKS  = 2;
	localparam integer N_ROWS   = 32;
	localparam integer N_COLS   = 192;	// 3 panels chained per connector
	localparam integer N_CHANS  = 3;
	localparam integer N_PLANES = 10;
	localparam integer BITDEPTH = 16;

	localparam integer LOG_N_BANKS = $clog2(N_BANKS);
	localparam integer LOG_N_ROWS  = $clog2(N_ROWS);
	localparam integer LOG_N_COLS  = $clog2(N_COLS);


	// Signals
	// -------

	// Clock / Reset logic
`ifdef NO_PLL
	reg [7:0] rst_cnt = 8'h00;
`endif

	wire clk;
	wire rst;
	wire clk_12m;

	// Frame buffer write port - P1
	wire [LOG_N_BANKS-1:0] fbw_bank_addr;
	wire [LOG_N_ROWS-1:0]  fbw_row_addr;
	wire fbw_row_store;
	wire fbw_row_rdy;
	wire fbw_row_swap;

	wire [BITDEPTH-1:0] fbw_data;
	wire [LOG_N_COLS-1:0] fbw_col_addr;
	wire fbw_wren;

	wire frame_swap;
	wire frame_rdy;

	// Frame buffer write port - P2
	wire [LOG_N_BANKS-1:0] fbw2_bank_addr;
	wire [LOG_N_ROWS-1:0]  fbw2_row_addr;
	wire fbw2_row_store;
	wire fbw2_row_rdy;
	wire fbw2_row_swap;

	wire [BITDEPTH-1:0] fbw2_data;
	wire [LOG_N_COLS-1:0] fbw2_col_addr;
	wire fbw2_wren;

	wire frame2_swap;
	wire frame2_rdy;


	// Hub75 driver
	// ------------
	// Two independent instances, one per connector. Both run off the
	// same clk/rst with identical config, so hub75_bcm's addr/clk/le/
	// blank timing (a pure function of clk/rst - no other inputs feed
	// it) comes out bit-for-bit identical on both. P1's copy drives the
	// real (hardware-shared) pins; P2's copy of those same signals is
	// therefore redundant and left unconnected - only its independent
	// data output is used.

	// Global brightness, set by the host through vstream
	wire [7:0] brightness;
`ifndef STREAM
	assign brightness = 8'hff;
`endif

	hub75_top #(
		.N_BANKS(N_BANKS),
		.N_ROWS(N_ROWS),
		.N_COLS(N_COLS),
		.N_CHANS(N_CHANS),
		.N_PLANES(N_PLANES),
		.BITDEPTH(BITDEPTH)
	) hub75_P1_I (
		.hub75_addr(hub75_addr),
		.hub75_data(hub75_data),
		.hub75_clk(hub75_clk),
		.hub75_le(hub75_le),
		.hub75_blank(hub75_blank),
		.fbw_bank_addr(fbw_bank_addr),
		.fbw_row_addr(fbw_row_addr),
		.fbw_row_store(fbw_row_store),
		.fbw_row_rdy(fbw_row_rdy),
		.fbw_row_swap(fbw_row_swap),
		.fbw_data(fbw_data),
		.fbw_col_addr(fbw_col_addr),
		.fbw_wren(fbw_wren),
		.frame_swap(frame_swap),
		.frame_rdy(frame_rdy),
		.cfg_pre_latch_len(8'h80),
		.cfg_latch_len(8'h80),
		.cfg_post_latch_len(8'h80),
		//.cfg_bcm_bit_len(8'h06),
		.cfg_bcm_bit_len(8'h02), //for faster refresh rate, 24mhz panel
		.cfg_brightness(brightness),
		.clk(clk),
		.rst(rst)
	);

	wire [4:0] hub75_addr2_unused;
	wire hub75_clk2_unused, hub75_le2_unused, hub75_blank2_unused;

	hub75_top #(
		.N_BANKS(N_BANKS),
		.N_ROWS(N_ROWS),
		.N_COLS(N_COLS),
		.N_CHANS(N_CHANS),
		.N_PLANES(N_PLANES),
		.BITDEPTH(BITDEPTH)
	) hub75_P2_I (
		.hub75_addr(hub75_addr2_unused),
		.hub75_data(hub75_data2),
		.hub75_clk(hub75_clk2_unused),
		.hub75_le(hub75_le2_unused),
		.hub75_blank(hub75_blank2_unused),
		.fbw_bank_addr(fbw2_bank_addr),
		.fbw_row_addr(fbw2_row_addr),
		.fbw_row_store(fbw2_row_store),
		.fbw_row_rdy(fbw2_row_rdy),
		.fbw_row_swap(fbw2_row_swap),
		.fbw_data(fbw2_data),
		.fbw_col_addr(fbw2_col_addr),
		.fbw_wren(fbw2_wren),
		.frame_swap(frame2_swap),
		.frame_rdy(frame2_rdy),
		.cfg_pre_latch_len(8'h80),
		.cfg_latch_len(8'h80),
		.cfg_post_latch_len(8'h80),
		.cfg_bcm_bit_len(8'h02),
		.cfg_brightness(brightness),
		.clk(clk),
		.rst(rst)
	);


	// Host Streaming
	// --------------
	// Single vstream core addressing 128 logical rows (0..63 -> P1/J13,
	// 64..127 -> P2/J14), matching the cube_fpga_rpispi kernel driver's
	// wire protocol (see cube-fpga-rpispi.c: FPGA_LOGICAL_HEIGHT=128,
	// FPGA_LOGICAL_WIDTH=192). Every "line data" transfer is always
	// 192 columns for a single physical connector - only the row index
	// sent in the following "line flush" command says which connector
	// and which physical row it's for. The column-write phase lands in
	// a row-agnostic staging buffer inside each hub75_top instance
	// (see hub75_fb_writein), so it's safe - and necessary, since the
	// row index isn't known yet when the pixel bytes arrive - to
	// broadcast column writes to both instances' write ports
	// identically. Only the row_store/row_swap pulse that actually
	// commits the staged line is gated to the addressed instance, by
	// row-index bit 6 (row<64 -> P1, row>=64 -> P2; the low 6 bits are
	// the local {bank,row} address on whichever side is addressed).
	// frame_swap is a single command covering the whole cube, so it's
	// broadcast to both.
`ifdef STREAM
	localparam integer N_ROWS_TOTAL     = (N_BANKS * N_ROWS) * 2;
	localparam integer LOG_N_ROWS_TOTAL = $clog2(N_ROWS_TOTAL);

	wire [LOG_N_BANKS-1:0] boot_fbw_bank_addr;
	wire [LOG_N_ROWS-1:0]  boot_fbw_row_addr;
	wire boot_fbw_row_store, boot_fbw_row_swap, boot_fbw_wren, boot_frame_swap;
	wire [BITDEPTH-1:0] boot_fbw_data;
	wire [LOG_N_COLS-1:0] boot_fbw_col_addr;

	wire [LOG_N_BANKS-1:0] boot_fbw2_bank_addr;
	wire [LOG_N_ROWS-1:0]  boot_fbw2_row_addr;
	wire boot_fbw2_row_store, boot_fbw2_row_swap, boot_fbw2_wren, boot_frame2_swap;
	wire [BITDEPTH-1:0] boot_fbw2_data;
	wire [LOG_N_COLS-1:0] boot_fbw2_col_addr;

	wire [LOG_N_ROWS_TOTAL-1:0] vs_row_raw;
	wire vs_fbw_row_store, vs_fbw_row_swap, vs_fbw_wren, vs_frame_swap;
	wire [23:0] vs_fbw_data;
	wire [LOG_N_COLS-1:0] vs_fbw_col_addr;

	wire vs_row_is_p2 = vs_row_raw[LOG_N_ROWS_TOTAL-1];
	wire [LOG_N_BANKS+LOG_N_ROWS-1:0] vs_row_local = vs_row_raw[LOG_N_BANKS+LOG_N_ROWS-1:0];

	// Both frame buffers must be ready before vstream is allowed to proceed
	wire vs_fbw_row_rdy_both = fbw_row_rdy & fbw2_row_rdy;
	wire vs_frame_rdy_both   = frame_rdy & frame2_rdy;

	// Sticky: once the host sends anything real, stay on the live
	// stream forever, never fall back to the boot splash.
	reg stream_active;
	always @(posedge clk or posedge rst)
		if (rst)
			stream_active <= 1'b0;
		else if (vs_fbw_wren | vs_fbw_row_store | vs_frame_swap)
			stream_active <= 1'b1;

	bootimg #(
		.N_ROWS(N_BANKS * N_ROWS),
		.N_COLS(N_COLS),
		.BITDEPTH(BITDEPTH),
		.ROM_FILE("bootimg_rom_p1.hex"),
		// Palette from sw/mkbootimg.py --group 0 --params - regenerate
		// if data/spritesheet_6x14.png changes.
		.TILE0_BG(16'h0000), .TILE0_FG(16'hff00),
		.TILE1_BG(16'h0000), .TILE1_FG(16'hff00),
		.TILE2_BG(16'h0000), .TILE2_FG(16'h0000)
	) bootimg_I (
		.fbw_row_addr({boot_fbw_bank_addr, boot_fbw_row_addr}),
		.fbw_row_store(boot_fbw_row_store),
		.fbw_row_rdy(fbw_row_rdy),
		.fbw_row_swap(boot_fbw_row_swap),
		.fbw_data(boot_fbw_data),
		.fbw_col_addr(boot_fbw_col_addr),
		.fbw_wren(boot_fbw_wren),
		.frame_swap(boot_frame_swap),
		.frame_rdy(frame_rdy),
		.active(~stream_active),
		.clk(clk),
		.rst(rst)
	);

	vstream #(
		.N_ROWS(N_ROWS_TOTAL),
		.N_COLS(N_COLS),
		.BITDEPTH(BITDEPTH)
	) stream_I (
		.spi_mosi(slave_mosi),
		.spi_miso(slave_miso),
		.spi_cs_n(slave_cs_n),
		.spi_clk(slave_clk),
		.fbw_row_addr(vs_row_raw),
		.fbw_row_store(vs_fbw_row_store),
		.fbw_row_rdy(vs_fbw_row_rdy_both),
		.fbw_row_swap(vs_fbw_row_swap),
		.fbw_data(vs_fbw_data),
		.fbw_col_addr(vs_fbw_col_addr),
		.fbw_wren(vs_fbw_wren),
		.frame_swap(vs_frame_swap),
		.brightness(brightness),
		.frame_rdy(vs_frame_rdy_both),
		.clk(clk),
		.rst(rst)
	);

	assign {fbw_bank_addr, fbw_row_addr} = stream_active ? vs_row_local : {boot_fbw_bank_addr, boot_fbw_row_addr};
	assign fbw_row_store = stream_active ? (vs_fbw_row_store & ~vs_row_is_p2) : boot_fbw_row_store;
	assign fbw_row_swap  = stream_active ? (vs_fbw_row_swap  & ~vs_row_is_p2) : boot_fbw_row_swap;
	assign fbw_data      = stream_active ? vs_fbw_data[BITDEPTH-1:0] : boot_fbw_data;
	assign fbw_col_addr  = stream_active ? vs_fbw_col_addr  : boot_fbw_col_addr;
	assign fbw_wren      = stream_active ? vs_fbw_wren      : boot_fbw_wren;
	assign frame_swap    = stream_active ? vs_frame_swap    : boot_frame_swap;

	bootimg #(
		.N_ROWS(N_BANKS * N_ROWS),
		.N_COLS(N_COLS),
		.BITDEPTH(BITDEPTH),
		.ROM_FILE("bootimg_rom_p2.hex"),
		// Palette from sw/mkbootimg.py --group 1 --params - regenerate
		// if data/spritesheet_6x14.png changes.
		.TILE0_BG(16'h0000), .TILE0_FG(16'hff00),
		.TILE1_BG(16'h0000), .TILE1_FG(16'hff00),
		.TILE2_BG(16'h0000), .TILE2_FG(16'hff00)
	) bootimg_p2_I (
		.fbw_row_addr({boot_fbw2_bank_addr, boot_fbw2_row_addr}),
		.fbw_row_store(boot_fbw2_row_store),
		.fbw_row_rdy(fbw2_row_rdy),
		.fbw_row_swap(boot_fbw2_row_swap),
		.fbw_data(boot_fbw2_data),
		.fbw_col_addr(boot_fbw2_col_addr),
		.fbw_wren(boot_fbw2_wren),
		.frame_swap(boot_frame2_swap),
		.frame_rdy(frame2_rdy),
		.active(~stream_active),
		.clk(clk),
		.rst(rst)
	);

	assign {fbw2_bank_addr, fbw2_row_addr} = stream_active ? vs_row_local : {boot_fbw2_bank_addr, boot_fbw2_row_addr};
	assign fbw2_row_store = stream_active ? (vs_fbw_row_store &  vs_row_is_p2) : boot_fbw2_row_store;
	assign fbw2_row_swap  = stream_active ? (vs_fbw_row_swap  &  vs_row_is_p2) : boot_fbw2_row_swap;
	assign fbw2_data      = stream_active ? vs_fbw_data[BITDEPTH-1:0] : boot_fbw2_data;
	assign fbw2_col_addr  = stream_active ? vs_fbw_col_addr  : boot_fbw2_col_addr;
	assign fbw2_wren      = stream_active ? vs_fbw_wren      : boot_fbw2_wren;
	assign frame2_swap    = stream_active ? vs_frame_swap    : boot_frame2_swap;
`endif


	// Pattern generator
	// -----------------

`ifdef PATTERN
	pgen #(
		.N_ROWS(N_BANKS * N_ROWS),
		.N_COLS(N_COLS),
		.BITDEPTH(BITDEPTH)
	) pgen_I (
		.fbw_row_addr({fbw_bank_addr, fbw_row_addr}),
		.fbw_row_store(fbw_row_store),
		.fbw_row_rdy(fbw_row_rdy),
		.fbw_row_swap(fbw_row_swap),
		.fbw_data(fbw_data),
		.fbw_col_addr(fbw_col_addr),
		.fbw_wren(fbw_wren),
		.frame_swap(frame_swap),
		.frame_rdy(frame_rdy),
		.clk(clk),
		.rst(rst)
	);
`endif


	// Video generator (from SPI flash)
	// ---------------

`ifdef VIDEO
	// Signals
		// SPI reader interface
	wire [23:0] sr_addr;
	wire [15:0] sr_len;
	wire sr_go;
	wire sr_rdy;

	wire [7:0] sr_data;
	wire sr_valid;

		// UI
	wire btn_up;
	wire btn_mode;
	wire btn_down;

	// Main video generator / controller
	vgen #(
		.ADDR_BASE(24'h040000),
		.N_FRAMES(30),
		.N_ROWS(N_BANKS * N_ROWS),
		.N_COLS(N_COLS),
		.BITDEPTH(BITDEPTH)
	) vgen_I (
		.sr_addr(sr_addr),
		.sr_len(sr_len),
		.sr_go(sr_go),
		.sr_rdy(sr_rdy),
		.sr_data(sr_data),
		.sr_valid(sr_valid),
		.fbw_row_addr({fbw_bank_addr, fbw_row_addr}),
		.fbw_row_store(fbw_row_store),
		.fbw_row_rdy(fbw_row_rdy),
		.fbw_row_swap(fbw_row_swap),
		.fbw_data(fbw_data),
		.fbw_col_addr(fbw_col_addr),
		.fbw_wren(fbw_wren),
		.frame_swap(frame_swap),
		.frame_rdy(frame_rdy),
		.ui_up(btn_up),
		.ui_mode(btn_mode),
		.ui_down(btn_down),
		.clk(clk),
		.rst(rst)
	);

	// SPI reader to fetch frames from flash
	spi_flash_reader spi_reader_I (
		.spi_mosi(flash_mosi),
		.spi_miso(flash_miso),
		.spi_cs_n(flash_cs_n),
		.spi_clk(flash_clk),
		.addr(sr_addr),
		.len(sr_len),
		.go(sr_go),
		.rdy(sr_rdy),
		.data(sr_data),
		.valid(sr_valid),
		.clk(clk),
		.rst(rst)
	);

	// UI
	glitch_filter #( .L(8) ) gf_down_I (
		.pin_iob_reg(pmod_btn[0]),
		.cond(1'b1),
		.rise(btn_down),
		.clk(clk),
		.rst(rst)
	);

	glitch_filter #( .L(8) ) gf_mode_I (
		.pin_iob_reg(pmod_btn[1]),
		.cond(1'b1),
		.rise(btn_mode),
		.clk(clk),
		.rst(rst)
	);

	glitch_filter #( .L(8) ) gf_up_I (
		.pin_iob_reg(pmod_btn[2]),
		.cond(1'b1),
		.rise(btn_up),
		.clk(clk),
		.rst(rst)
	);
`endif


	// Clock / Reset
	// -------------

	// Internal oscillator, replaces external crystal U17 (dead / bad rework joint on the board)
	SB_HFOSC #(
		.CLKHF_DIV("0b10")	// 48MHz / 4 = 12MHz reference for the PLL below
	) hfosc_I (
		.CLKHFPU(1'b1),
		.CLKHFEN(1'b1),
		.CLKHF(clk_12m)
	);

`ifdef NO_PLL
	// SB_PLL40_PAD (used by sysmgr.v below) requires an external package-pin
	// clock, which the internal SB_HFOSC can't provide - use the CORE variant
	// instead, which takes its reference from fabric. 12MHz -> 12MHz (VCO 768 MHz / 64)
	// (DIVR/DIVF/DIVQ from `icepll -i 12 -o 12`).
	wire pll_lock;
	wire clk_pll;

	SB_PLL40_CORE #(
		.DIVR(4'b0000),
		.DIVF(7'b0111111),	// 12 MHz panel clock (with DIVQ /64)
		.DIVQ(3'b110),
		.FILTER_RANGE(3'b001),
		.FEEDBACK_PATH("SIMPLE"),
		.DELAY_ADJUSTMENT_MODE_FEEDBACK("FIXED"),
		.FDA_FEEDBACK(4'b0000),
		.SHIFTREG_DIV_MODE(1'b0),
		.PLLOUT_SELECT("GENCLK"),
		.ENABLE_ICEGATE(1'b0)
	) pll_I (
		.REFERENCECLK(clk_12m),
		.PLLOUTCORE(),
		.PLLOUTGLOBAL(clk_pll),
		.EXTFEEDBACK(1'b0),
		.DYNAMICDELAY(8'h00),
		.RESETB(1'b1),
		.BYPASS(1'b0),
		.LATCHINPUTVALUE(1'b0),
		.LOCK(pll_lock),
		.SDI(1'b0),
		.SDO(),
		.SCLK(1'b0)
	);

	assign clk = clk_pll;

	// Hold reset until the PLL locks, then release after a short settle delay
	always @(posedge clk or negedge pll_lock)
		if (~pll_lock)
			rst_cnt <= 8'h00;
		else if (~rst_cnt[7])
			rst_cnt <= rst_cnt + 1;

	wire rst_i = ~rst_cnt[7];

	SB_GB rst_gbuf_I (
		.USER_SIGNAL_TO_GLOBAL_BUFFER(rst_i),
		.GLOBAL_BUFFER_OUTPUT(rst)
	);
`else
	sysmgr sys_mgr_I (
		.clk_in(clk_12m),
		.rst_in(1'b0),
		.clk_out(clk),
		.rst_out(rst)
	);
`endif

endmodule // top
