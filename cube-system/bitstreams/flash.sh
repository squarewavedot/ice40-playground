#!/bin/bash
# Usage: sudo ./flash.sh image.bin
# Backs up the first 256 kB of the FPGA flash, then writes and verifies image.bin.
set -eu
cd "$(dirname "$(readlink -f "$0")")"
IMG=$(readlink -f "$1")
PROG=/home/empire/iceprog-rpispi/build/iceprog-rpispi
DEV=spi0.0
restore() {
    echo "== restoring display driver"
    echo $DEV > /sys/bus/spi/drivers/spidev/unbind 2>/dev/null || true
    echo > /sys/bus/spi/devices/$DEV/driver_override
    pinctrl set 9,10,11 a0
    echo $DEV > /sys/bus/spi/drivers/cube-fpga-rpispi/bind || echo "driver rebind failed: reboot"
    sleep 2
    systemctl start cubed
}
trap restore EXIT
systemctl stop cubed
echo $DEV > /sys/bus/spi/drivers/cube-fpga-rpispi/unbind
modprobe spidev
echo spidev > /sys/bus/spi/devices/$DEV/driver_override
echo $DEV > /sys/bus/spi/drivers/spidev/bind
sleep 1
stamp=$(date +%Y%m%d-%H%M%S)
$PROG -r backup-$stamp.bin
$PROG -r backup-$stamp.check
cmp backup-$stamp.bin backup-$stamp.check
rm backup-$stamp.check
# An iCE40 bitstream carries the sync word 7E AA 99 7E near its start.
head -c 64 backup-$stamp.bin | od -An -tx1 | tr -d ' \n' | grep -q 7eaa997e
echo "== backup ok: backup-$stamp.bin"
$PROG "$IMG"
