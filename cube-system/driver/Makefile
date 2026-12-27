obj-m += cube-fpga-rpispi.o

# KDIR should point to your kernel source directory
KDIR ?= ../linux

all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean

# Example for cross-compilation:
# make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- KERNELRELEASE=6.12.75+rpt-rpi-v8
