<!--
SPDX-License-Identifier: MIT
-->
# Libre Computer Wiring Tool

Utilities for Libre Computer OS images: header GPIO (`lgpio`) and device-tree
overlays (`ldto`). Board pinout tables and overlay sources live under
`libre-computer/<board>/`.

## Prerequisites

- Libre Computer board (DMI `board_vendor` / `board_name`)
- Best on a Libre Computer OS image (see [libre.computer](https://libre.computer)); another Linux
  distribution works too, with the limits under Install
- Android, Armbian, CoreELEC, LibreELEC, Lakka are not supported

Host-side `ldto list` / `info` / `conflicts` / `enable --dry-run` work with:

```bash
export VENDOR=libre-computer BOARD=aml-s905x-cc
```

## Install

Libre Computer images have both tools installed. If one is missing, install its package with the
image's own package manager (`apt`, `dnf`, `zypper` or `pacman`):

| Package | Holds |
|---|---|
| `libre-computer-gpio` | `lgpio` and the pinout tables |
| `libre-computer-dtoverlay` | `ldto` and the overlays |

On any other system, install `git`, `make`, `gcc`, `python3`, the device tree compiler (`dtc`) and the
libgpiod tools (`gpioset`), then:

```bash
git clone https://github.com/libre-computer-project/libretech-wiring-tool.git
cd libretech-wiring-tool
sudo make install               # → /opt/librecomputer/libretech-wiring-tool/
sudo ln -s /opt/librecomputer/libretech-wiring-tool/ldto /usr/local/bin/ldto
sudo ln -s /opt/librecomputer/libretech-wiring-tool/lgpio /usr/local/bin/lgpio
```

`ldto enable` and `disable` need a kernel with the device-tree configfs interface
(`/sys/kernel/config/device-tree/overlays`). Libre Computer kernels have it; mainline kernels do not.
Without it, use `sudo ldto merge <overlay>` and reboot; `sudo ldto reset` and a reboot remove what was
merged.

> **Tritium H5: do not use `ldto merge` for now.** The board may not start again. Use
> `sudo ldto enable <overlay>` after each start, which needs a Libre Computer kernel. If a merge has
> stopped the board, delete the `.dtb` file under `dtb/allwinner/` on the system's boot (FAT)
> partition, from another computer.

To work on this tree:

```bash
make BOARD_NAME=aml-s905x-cc    # build overlays for one board
make check                      # maps/headers + fdtoverlay smoke (warnings)
# The apply checks need base DTBs: make base-dtbs LINUX=<kernel source tree>
```

## Documentation

| Need | Tool | Doc |
|------|------|-----|
| Header pin → chip/line, pad, mux | `lgpio` | [docs/lgpio.md](docs/lgpio.md) |
| Enable SPI/I2C/display overlays | `ldto` | [docs/ldto.md](docs/ldto.md) |
| Pinout table format / accuracy | `gpio.map` | [docs/gpio-map.md](docs/gpio-map.md) |
| Overlay naming, deps, headers | sources | [docs/overlays.md](docs/overlays.md) |
| Debian packages, install paths | packaging | [docs/packaging.md](docs/packaging.md) |

## Quick start

```bash
# Pinout
lgpio headers
lgpio pinmux 7J1 19          # MOSI pad + alt functions
lgpio info 24 name           # CE0 / SPI_SS0 on many boards
lgpio bcm check              # BCM (RPi) coverage vs gpio.map

# Overlays (runtime — needs configfs)
ldto list
ldto info spi-cc-1cs
ldto enable --dry-run spi-cc-1cs-ili9341
sudo ldto enable spi-cc-1cs-ili9341    # auto-applies bus deps
sudo ldto disable spi-cc-1cs-ili9341   # the bus stays until you name it too
ldto conflicts spi-cc-1cs-enc28j60 spi-cc-1cs-ili9341
sudo ldto merge spi-cc-1cs-ili9341     # keep it: applies from the next boot
```

## Support

- [Libre Computer Hub](https://hub.libre.computer/t/libre-computer-wiring-tool/40)
- [Libera Chat IRC #librecomputer](https://web.libera.chat/#librecomputer)
- Guides: [GPIO](https://youtu.be/MDji4Yn_i8Q?t=720), [overlays](https://youtu.be/MDji4Yn_i8Q?t=600)

## License / SBOM

This project follows the [REUSE Specification](https://reuse.software/):

- Per-file `SPDX-License-Identifier` (or `REUSE.toml` annotations)
- Full texts under `LICENSES/`
- Debian: `debian/copyright` (DEP-5)

```bash
make reuse-lint          # requires: pipx install reuse
make sbom                # writes sbom.spdx
```
