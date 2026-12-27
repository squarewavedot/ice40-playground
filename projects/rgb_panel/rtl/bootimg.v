/*
 * bootimg.v
 *
 * Boot-time splash image generator for the rgb_panel STREAM-mode design.
 *
 * Drives the same fbw_* frame-buffer-write interface as pgen.v / vstream.v,
 * but instead of computing a pattern it replays a fixed bitmap - one
 * 64x64 tile per chained panel - out of a small on-chip ROM, each tile
 * reduced to its own 2-color (fg/bg) palette and dithered to 1bpp so
 * the whole thing fits in 2 ICESTORM_RAM blocks (see sw/mkbootimg.py,
 * which converts one group of 3 tiles of data/spritesheet_6x14.png
 * into a ROM_FILE + the TILEn_FG/BG params below).
 *
 * Instantiate once per connector (3 panels chained = N_COLS=192), with
 * ROM_FILE and the TILE0-2 params overridden per instance so each
 * connector shows its own 3 faces of the cube.
 *
 * vim: ts=4 sw=4
 */

`default_nettype none

module bootimg #(
	parameter integer N_ROWS   = 64,	// total rows (N_BANKS * N_ROWS from top)
	parameter integer N_COLS   = 192,	// 3 chained 64-wide panels
	parameter integer BITDEPTH = 16,	// BGR565
	parameter ROM_FILE = "bootimg_rom_p1.hex",

	// Palette, derived by sw/mkbootimg.py --group {0,1} --params
	parameter [15:0] TILE0_BG = 16'h0000,
	parameter [15:0] TILE0_FG = 16'hff00,
	parameter [15:0] TILE1_BG = 16'h0000,
	parameter [15:0] TILE1_FG = 16'hff00,
	parameter [15:0] TILE2_BG = 16'h0000,
	parameter [15:0] TILE2_FG = 16'hff00,

	// Auto-set
	parameter integer LOG_N_ROWS  = $clog2(N_ROWS),
	parameter integer LOG_N_COLS  = $clog2(N_COLS)
)(
	// Frame Buffer write interface
	output wire [LOG_N_ROWS-1:0] fbw_row_addr,
	output wire fbw_row_store,
	input  wire fbw_row_rdy,
	output wire fbw_row_swap,

	output wire [BITDEPTH-1:0] fbw_data,
	output wire [LOG_N_COLS-1:0] fbw_col_addr,
	output wire fbw_wren,

	output wire frame_swap,
	input  wire frame_rdy,

	// Runs a new frame only while asserted; a frame already in flight
	// always completes (so the display never shows a torn frame), it
	// just won't start another one once this drops.
	input  wire active,

	// Clock / Reset
	input  wire clk,
	input  wire rst
);

	localparam integer WORDS_PER_ROW = N_COLS / 16;
	localparam integer N_WORDS = (N_ROWS * N_COLS) / 16;

	// Signals
	// -------

	// FSM
	localparam
		ST_WAIT_FRAME	= 0,
		ST_GEN_ROW		= 1,
		ST_FLUSH		= 2,	// let the 1-cycle ROM read latency drain
		ST_WRITE_ROW	= 3,
		ST_WAIT_ROW		= 4;

	reg  [2:0] fsm_state;
	reg  [2:0] fsm_state_next;

	// Counters
	reg [LOG_N_ROWS-1:0] cnt_row;
	reg cnt_row_last;
	reg [LOG_N_COLS-1:0] cnt_col;
	reg cnt_col_last;

	// ROM + 1-cycle read pipeline
	reg [15:0] boot_rom [0:N_WORDS-1];
	wire [LOG_N_COLS-5:0] cnt_colword;
	wire [$clog2(N_WORDS)-1:0] rom_addr;
	reg  [15:0] rom_dout;

	reg  gen_d;
	reg  [LOG_N_COLS-1:0] cnt_col_d;

	wire pixel_bit;
	wire [1:0] tile_idx;
	reg  [15:0] tile_bg, tile_fg;

	initial
		$readmemh(ROM_FILE, boot_rom);


	// FSM
	// ---

	// State register
	always @(posedge clk or posedge rst)
		if (rst)
			fsm_state <= ST_WAIT_FRAME;
		else
			fsm_state <= fsm_state_next;

	// Next-State logic
	always @(*)
	begin
		fsm_state_next = fsm_state;

		case (fsm_state)
			ST_WAIT_FRAME:
				if (frame_rdy && active)
					fsm_state_next = ST_GEN_ROW;

			ST_GEN_ROW:
				if (cnt_col_last)
					fsm_state_next = ST_FLUSH;

			ST_FLUSH:
				fsm_state_next = ST_WRITE_ROW;

			ST_WRITE_ROW:
				if (fbw_row_rdy)
					fsm_state_next = cnt_row_last ? ST_WAIT_ROW : ST_GEN_ROW;

			ST_WAIT_ROW:
				if (fbw_row_rdy)
					fsm_state_next = ST_WAIT_FRAME;
		endcase
	end


	// Counters
	// --------

	// Row counter
	always @(posedge clk)
		if (fsm_state == ST_WAIT_FRAME) begin
			cnt_row <= 0;
			cnt_row_last <= 1'b0;
		end else if ((fsm_state == ST_WRITE_ROW) && fbw_row_rdy) begin
			cnt_row <= cnt_row + 1;
			cnt_row_last <= cnt_row == (N_ROWS - 2);
		end

	// Column counter
	always @(posedge clk)
		if (fsm_state != ST_GEN_ROW) begin
			cnt_col <= 0;
			cnt_col_last <= 1'b0;
		end else begin
			cnt_col <= cnt_col + 1;
			cnt_col_last <= cnt_col == (N_COLS - 2);
		end


	// ROM read pipeline
	// -----------------

	assign cnt_colword = cnt_col[LOG_N_COLS-1:4];
	assign rom_addr = (cnt_row * WORDS_PER_ROW) + cnt_colword;

	always @(posedge clk)
		rom_dout <= boot_rom[rom_addr];

	// Delay control/address by the 1 cycle of ROM read latency
	always @(posedge clk) begin
		gen_d     <= (fsm_state == ST_GEN_ROW);
		cnt_col_d <= cnt_col;
	end

	assign pixel_bit = rom_dout[cnt_col_d[3:0]];
	assign tile_idx  = cnt_col_d[LOG_N_COLS-1:6];

	always @(*)
		case (tile_idx)
			2'd0: begin tile_bg = TILE0_BG; tile_fg = TILE0_FG; end
			2'd1: begin tile_bg = TILE1_BG; tile_fg = TILE1_FG; end
			default: begin tile_bg = TILE2_BG; tile_fg = TILE2_FG; end
		endcase


	// Front-Buffer write
	// ------------------

	assign fbw_wren = gen_d;
	assign fbw_col_addr = cnt_col_d;
	assign fbw_data = pixel_bit ? tile_fg : tile_bg;


	// Back-Buffer store
	// -----------------

	assign fbw_row_addr  = cnt_row;
	assign fbw_row_store = (fsm_state == ST_WRITE_ROW) && fbw_row_rdy;
	assign fbw_row_swap  = (fsm_state == ST_WRITE_ROW) && fbw_row_rdy;


	// Next frame
	// ----------

	assign frame_swap = (fsm_state == ST_WAIT_ROW) && fbw_row_rdy;

endmodule // bootimg
