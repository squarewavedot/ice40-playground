#!/usr/bin/env python3
#
# mkbootimg.py
#
# Converts a group of 3 tiles (one hub75 chain / connector) of
# data/spritesheet_6x14.png (384x64, 6 tiles of 64x64) into a 1bpp ROM
# for the bootimg boot-splash module. Group 0 = tiles 0,1,2 (connector
# P1/J13), group 1 = tiles 3,4,5 (connector P2/J14) - matches the 3
# panels chained per connector, 2 connectors = 6 cube faces layout.
#
# Each tile is reduced to its own 2-color (fg/bg) palette via a simple
# 2-means clustering on RGB, then Floyd-Steinberg dithered to that
# palette. This keeps ROM usage to 2 ICESTORM_RAM (EBR) blocks per
# group instead of the 24 that a full BGR565 bitmap of the same 3
# tiles would need.
#
# Note: this project's 16-bit pixel format is BGR565 (B in the top 5
# bits), not the more common RGB565 - verified against pgen.v's actual
# fbw_data packing. to_bgr565() below matches that, not the display's
# nominal "RGB565" name.
#
# Usage:
#   mkbootimg.py --group 0         -> prints $readmemh hex data (768 x 16b words)
#   mkbootimg.py --group 0 --params -> prints the fg/bg BGR565 Verilog localparams
#

import os
import struct
import sys
import zlib

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(SCRIPT_DIR, '..', 'data', 'spritesheet_6x14.png')

N_TILES = 6
TILES_PER_GROUP = 3	# 3 panels chained per connector
TILE_W = 64
TILE_H = 64
GROUP_W = TILES_PER_GROUP * TILE_W


def read_png_rgb8(path):
	with open(path, 'rb') as f:
		data = f.read()
	assert data[:8] == b'\x89PNG\r\n\x1a\n'
	pos = 8
	width = height = bitdepth = colortype = None
	idat = b''
	while pos < len(data):
		length = struct.unpack('>I', data[pos:pos + 4])[0]
		ctype = data[pos + 4:pos + 8]
		chunk = data[pos + 8:pos + 8 + length]
		pos += 8 + length + 4
		if ctype == b'IHDR':
			width, height, bitdepth, colortype = struct.unpack('>IIBB', chunk[:10])
		elif ctype == b'IDAT':
			idat += chunk
		elif ctype == b'IEND':
			break
	assert bitdepth == 8 and colortype == 2, \
		f"expected 8-bit RGB (no alpha/palette) PNG, got bitdepth={bitdepth} colortype={colortype}"
	raw = zlib.decompress(idat)
	bpp = 3
	stride = width * bpp
	out = bytearray(width * height * bpp)
	prev = bytearray(stride)
	p = 0
	for y in range(height):
		ftype = raw[p]
		p += 1
		line = bytearray(raw[p:p + stride])
		p += stride
		for x in range(stride):
			a = line[x - bpp] if x >= bpp else 0
			b = prev[x]
			c = prev[x - bpp] if x >= bpp else 0
			if ftype == 0:
				pass
			elif ftype == 1:
				line[x] = (line[x] + a) & 0xff
			elif ftype == 2:
				line[x] = (line[x] + b) & 0xff
			elif ftype == 3:
				line[x] = (line[x] + (a + b) // 2) & 0xff
			elif ftype == 4:
				pp = a + b - c
				pa, pb, pc = abs(pp - a), abs(pp - b), abs(pp - c)
				pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
				line[x] = (line[x] + pr) & 0xff
			else:
				raise ValueError('unsupported PNG filter type %d' % ftype)
		out[y * stride:(y + 1) * stride] = line
		prev = line
	return width, height, out


def two_means(pixels, iters=12):
	def lum(p):
		return 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]
	c0 = min(pixels, key=lum)
	c1 = max(pixels, key=lum)
	for _ in range(iters):
		s0 = [0, 0, 0]; n0 = 0
		s1 = [0, 0, 0]; n1 = 0
		for p in pixels:
			d0 = sum((p[i] - c0[i]) ** 2 for i in range(3))
			d1 = sum((p[i] - c1[i]) ** 2 for i in range(3))
			if d0 <= d1:
				s0[0] += p[0]; s0[1] += p[1]; s0[2] += p[2]; n0 += 1
			else:
				s1[0] += p[0]; s1[1] += p[1]; s1[2] += p[2]; n1 += 1
		nc0 = tuple(s0[i] // n0 for i in range(3)) if n0 else c0
		nc1 = tuple(s1[i] // n1 for i in range(3)) if n1 else c1
		if nc0 == c0 and nc1 == c1:
			break
		c0, c1 = nc0, nc1
	if lum(c0) > lum(c1):
		c0, c1 = c1, c0
	return c0, c1  # (bg, fg) = (darker, lighter)


def to_bgr565(c):
	r, g, b = c
	r5 = (r * 31 + 127) // 255
	g6 = (g * 63 + 127) // 255
	b5 = (b * 31 + 127) // 255
	return (b5 << 11) | (g6 << 5) | r5


def dither_tile(pixels, w, h, bg, fg):
	buf = [[list(pixels[y * w + x]) for x in range(w)] for y in range(h)]
	bits = [[0] * w for _ in range(h)]

	def dist(a, b):
		return sum((a[i] - b[i]) ** 2 for i in range(3))

	for y in range(h):
		for x in range(w):
			old = buf[y][x]
			use_fg = dist(old, fg) < dist(old, bg)
			bits[y][x] = 1 if use_fg else 0
			new = fg if use_fg else bg
			err = [old[i] - new[i] for i in range(3)]

			def add(yy, xx, k):
				if 0 <= yy < h and 0 <= xx < w:
					for i in range(3):
						buf[yy][xx][i] += err[i] * k / 16

			add(y, x + 1, 7)
			add(y + 1, x - 1, 3)
			add(y + 1, x, 5)
			add(y + 1, x + 1, 1)
	return bits


def convert(group):
	W, H, raw = read_png_rgb8(SRC)
	assert W == N_TILES * TILE_W and H == TILE_H, \
		f"expected {N_TILES * TILE_W}x{TILE_H} spritesheet, got {W}x{H}"

	tile0 = group * TILES_PER_GROUP

	fg_bg = []
	all_bits = [[0] * GROUP_W for _ in range(H)]
	for t in range(TILES_PER_GROUP):
		x0 = (tile0 + t) * TILE_W
		pix = [
			(raw[(y * W + x0 + x) * 3], raw[(y * W + x0 + x) * 3 + 1], raw[(y * W + x0 + x) * 3 + 2])
			for y in range(H) for x in range(TILE_W)
		]
		bg, fg = two_means(pix)
		bits = dither_tile(pix, TILE_W, H, bg, fg)
		for y in range(H):
			for x in range(TILE_W):
				all_bits[y][t * TILE_W + x] = bits[y][x]
		fg_bg.append((bg, fg))

	words = []
	cur = 0
	nbits = 0
	for y in range(H):
		for x in range(GROUP_W):
			cur |= (all_bits[y][x] & 1) << nbits
			nbits += 1
			if nbits == 16:
				words.append(cur)
				cur = 0
				nbits = 0

	return words, fg_bg


def main():
	if '--group' not in sys.argv:
		sys.exit("usage: mkbootimg.py --group {0,1} [--params]")
	group = int(sys.argv[sys.argv.index('--group') + 1])
	assert group in (0, 1), "group must be 0 (tiles 0-2, P1) or 1 (tiles 3-5, P2)"

	words, fg_bg = convert(group)
	if '--params' in sys.argv:
		for t, (bg, fg) in enumerate(fg_bg):
			print(f"\tlocalparam [15:0] TILE{t}_BG = 16'h{to_bgr565(bg):04x};")
			print(f"\tlocalparam [15:0] TILE{t}_FG = 16'h{to_bgr565(fg):04x};")
	else:
		for w in words:
			print("%04x" % w)


if __name__ == '__main__':
	main()
