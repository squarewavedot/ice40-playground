/*
 * hub75_blanking.v
 *
 * vim: ts=4 sw=4
 *
 * Copyright (C) 2019  Sylvain Munaut <tnt@246tNt.com>
 * All rights reserved.
 *
 * LGPL v3+, see LICENSE.lgpl3
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 3 of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public License
 * along with this program; if not, write to the Free Software Foundation,
 * Inc., 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301, USA.
 */

`default_nettype none

module hub75_blanking #(
	parameter integer N_PLANES = 8
)(
	// PHY
	output wire phy_blank,

	// Control
	input  wire [N_PLANES-1:0] ctrl_plane,
	input  wire ctrl_go,
	output wire ctrl_rdy,

	// Config
	input  wire [7:0] cfg_bcm_bit_len,
	input  wire [7:0] cfg_brightness,	// 255 = full, 0 = off

	// Clock / Reset
	input  wire clk,
	input  wire rst
);

	// Signals
	// -------

	wire active;
	wire plane_cnt_ce;
	reg [N_PLANES:0] plane_cnt;
	reg [7:0] bit_cnt;
	wire bit_cnt_trig;


	// Control
	// -------

	// Active
	assign active = plane_cnt[N_PLANES];

	// Plane length counter
	always @(posedge clk or posedge rst)
		if (rst)
			plane_cnt <= 0;
		else if (plane_cnt_ce)
			plane_cnt <= (ctrl_go ? { 1'b1, ctrl_plane } : plane_cnt) - 1;

	assign plane_cnt_ce = (bit_cnt_trig & active) | ctrl_go;

	// Base len bit counter
	always @(posedge clk)
		if (~active | bit_cnt_trig)
			bit_cnt <= cfg_bcm_bit_len;
		else
			bit_cnt <= bit_cnt - 1;

	assign bit_cnt_trig = bit_cnt[7];

	// Ready
	assign ctrl_rdy = ~active;


	// PHY
	// ---

	// Dimming: the plane period stays the same (so does the refresh rate),
	// the LEDs are only lit for the first part of it. 'ctrl_plane' is
	// one-hot, so plane * (brightness + 1) is just a shifted copy.
	wire [8:0] level = (cfg_brightness == 8'h00) ? 9'd0 : ({ 1'b0, cfg_brightness } + 9'd1);
	reg  [N_PLANES+8:0] on_len;
	reg  [N_PLANES+2:0] on_cnt;
	integer i;

	always @(*)
	begin
		on_len = 0;
		for (i=0; i<N_PLANES; i=i+1)
			if (ctrl_plane[i])
				on_len = on_len | ({ {N_PLANES{1'b0}}, level } << i);
	end

	always @(posedge clk or posedge rst)
		if (rst)
			on_cnt <= 0;
		else if (ctrl_go)
			on_cnt <= on_len >> 5;	// 8 cycles per plane unit
		else if (on_cnt != 0)
			on_cnt <= on_cnt - 1;

	assign phy_blank = ~(active & (on_cnt != 0));

endmodule // hub75_blanking
