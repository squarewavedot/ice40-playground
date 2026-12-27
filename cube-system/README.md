# pixelcube: everything changed on the cube

Snapshot of 2026-12-28, to rebuild the setup on a new SD card (Raspberry Pi 4,
kernel 6.18.65+rpt-rpi-v8). Apps live in git.the-led-cube.de:dot/cube-apps.

## Display (60 fps)

1. Driver: install the `cube-fpga-rpispi-dkms` package, then copy `driver/*` over
   `/usr/src/cube-fpga-rpispi-1.1.1/` and rebuild:
   `sudo dkms build cube-fpga-rpispi/1.1.1 --force && sudo dkms install cube-fpga-rpispi/1.1.1 --force`
2. `config/cube-fpga-rpispi.conf` and `cube-fpga-blacklist.conf` go to `/etc/modprobe.d/`
   (panel layout, rotations, single_xfer=1).
3. `config/cube-fpga.dtbo` goes to `/boot/firmware/overlays/` (SPI request 60 MHz).
4. `sudo update-initramfs -u -k all`
5. FPGA: build [iceprog-rpispi](https://github.com/squarewavedot/iceprog-rpispi), set its
   path in `bitstreams/flash.sh`, then `sudo ./flash.sh logic24-stream.bin`.
   The sources are in `projects/rgb_panel` of this branch.

Fallbacks: `singlebuf-dim-12mhz.bin` (needs `single_xfer=0` and SPI 35000000),
`original-flash-256k.bin` (flash contents before any change).

## Other

- IMU: apply `libcube/imu-mount-matrix.patch` to libcube (git am), build and install;
  `config/imu-calibration.conf` goes to `/etc/systemd/system/cube-app@.service.d/`.
- `config/system.toml` goes to `/etc/cube/`, `motd` to `/etc/`.
  `config.txt` is for reference.
- `linktest/`: display test app (`measure.sh` prints transfer time and frame rate).
- Extra packages installed: libcube-dev cube98 libimlib2-dev libsdl2-dev iverilog.
