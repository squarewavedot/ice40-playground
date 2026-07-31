# Project config
PROJ = rgb_panel

PROJ_DEPS := hub75 spi_flash spi_slave
PROJ_RTL_SRCS := $(addprefix rtl/, \
	bootimg.v \
	pgen.v \
	sysmgr.v \
	vgen.v \
	vstream.v \
)
PROJ_TESTBENCHES := \
	hub75_top_tb
PROJ_TOP_SRC := rtl/top.v
PROJ_TOP_MOD := top
PROJ_PREREQ = $(BUILD_TMP)/bootimg_rom_p1.hex $(BUILD_TMP)/bootimg_rom_p2.hex

# Target config
BOARD ?= icebreaker
DEVICE = up5k
PACKAGE = sg48

NEXTPNR_ARGS = --freq 35

# Include default rules
include ../../build/project-rules.mk

# Custom rules

	# Boot-splash image ROMs, one per connector (3 tiles/panels each)
$(BUILD_TMP)/bootimg_rom_p1.hex: sw/mkbootimg.py data/spritesheet_6x14.png
	sw/mkbootimg.py --group 0 > $@

$(BUILD_TMP)/bootimg_rom_p2.hex: sw/mkbootimg.py data/spritesheet_6x14.png
	sw/mkbootimg.py --group 1 > $@

	# SPI core selection
SPI ?= fast
ifeq ($(SPI),fast)
YOSYS_READ_ARGS += -DSPI_FAST=1
endif

	# Custom data program
$(BUILD_TMP)/$(PROJ)-video.bin: $(BUILD_TMP)/$(PROJ).bin data/nyan_glitch_64x64x16.raw
	cp $< $@
	dd if=data/nyan_glitch_64x64x16.raw of=$@ seek=256 bs=1024

data-prog: $(BUILD_TMP)/$(PROJ)-video.bin
	$(ICEPROG) $<

