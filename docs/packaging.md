<!--
SPDX-License-Identifier: MIT
-->
# Packaging and install layout

## Debian packages

| Package | Contents |
|---------|----------|
| **libre-computer-gpio** | `lgpio`, per-board `gpio.map` and `gpio.config`, `vendor/*/*/gpio_debug` (`lgpio debug`) |
| **libre-computer-dtoverlay** | `ldto`, `scripts/overlay-deps.py`, `dt/*.dtbo` + their `dt/*.dts` sources, `dt.map`, `dt.deps`, `dt.config`, `boot.config` |

The `.dts` sources ship beside the `.dtbo`: `ldto list`, `info`, `conflicts`
and the `enable` preflight read `Summary:`, `Pins:` and `Resource-*` from them.

Source package: `libretech-wiring-tool` (`debian/control`).

Build: `./build.sh` (stamps a dated `debian/changelog` entry, then runs
`dpkg-buildpackage -uc -us --build=all`). Build-Depends include `python3`
(`dt.deps` generation and the build-time checks).

Depends:

- `libre-computer-gpio` → `gpiod`  
- `libre-computer-dtoverlay` → `device-tree-compiler`, `libre-computer-gpio` (ldto reads `gpio.map`)  

## Install prefix

Default: `/opt/librecomputer/libretech-wiring-tool/`

```text
/opt/librecomputer/libretech-wiring-tool/
  lgpio
  ldto
  scripts/overlay-deps.py
  libre-computer/<board>/
    gpio.map
    gpio.config          # GXL boards only (lgpio debug)
    dt.map
    dt.deps
    dt.config
    boot.config
    dt/*.dtbo
    dt/*.dts
  vendor/aml/gxl/gpio_debug
```

## Commands on the path

The packages register `/usr/bin/lgpio` and `/usr/bin/ldto` with
`update-alternatives`; `sudo ./install.sh` in a git checkout (Debian and
Ubuntu: it installs missing build tools with `apt`) registers
`/usr/local/bin/lgpio` and `/usr/local/bin/ldto` instead, pointing into the
checkout.

`make install` copies the files under the install prefix and registers no
command; the `ln -s` lines do that:

```bash
sudo make install              # install-lgpio + install-ldto (builds first)
sudo make install-lgpio
sudo make install-ldto
sudo ln -s /opt/librecomputer/libretech-wiring-tool/ldto /usr/local/bin/ldto
sudo ln -s /opt/librecomputer/libretech-wiring-tool/lgpio /usr/local/bin/lgpio
# PREFIX=/opt/... DESTDIR=... optional
```

`lgpio debug` sources `gpio.config` and the `GPIO_DEBUG_PATH` it names,
relative to the install root.

## boot.config

`boot.config` (in `libre-computer-dtoverlay`) says what the board's BootROM boots
from and which storage media the board has, for flashing tools; nothing in LWT
itself reads it. `make check` validates every board's file.

| Key | Value | Meaning |
|---|---|---|
| `EMMC_BOOT_PARTITIONS` | `yes` | the bootloader can live in the eMMC `boot0` / `boot1` hardware partitions |
| | `no` | the BootROM reads the eMMC user area only, so the bootloader sits at the vendor boot sector before the first partition |
| | `unknown` | not shown; treated as `no` |
| `EMMC_BOOT_SELECT` | `switch` | the BootROM switches to `boot0` / `boot1` itself, so nothing sets the eMMC's `PARTITION_CONFIG` |
| | `boot-operation` | the BootROM runs the eMMC boot operation, which the card serves only from the partition `BOOT_PARTITION_ENABLE` (EXT_CSD 179) enables. The board's own U-Boot sets that field after writing the bootloader there; a flashing tool does not, and cannot over USB mass storage |
| | `none` | goes with `EMMC_BOOT_PARTITIONS=no` |
| | `unknown` | not read from the ROM or measured; a tool then writes no bootloader to a boot partition |
| `SPI_NOR` | `yes` | the board has SPI NOR, which holds its bootloader |
| | `no` | none is fitted |
| | `strap` | fitted per unit, a boot strap choosing what the BootROM boots (a unit may have SPI NOR, an eMMC, or both): a tool offers what the board may have and asks each unit what it has |
| | `unknown` | not shown; treated as `no` |
| `SD_SLOT` | `yes` | the board has a microSD slot |
| | `no` | it has none |
| | `unknown` | not shown (on a compute module the slot is the carrier's): a tool still offers an SD card, and says that the slot is not documented, or that it is the carrier's |
| `EMMC` | `socket` | an eMMC module socket: the eMMC can be taken off. On Renegade (`roc-rk3328-cc*`) and Tritium (`all-h3-cc-*`) it can be written in a USB reader; on Renegade Elite (`roc-rk3399-pc`) and the Amlogic boards (`aml-*`) it is written through the board |
| | `soldered` | an eMMC soldered on the board (on a compute module, on the module) |
| | `none` | no eMMC |
| | `strap` | an eMMC soldered per unit, as `SPI_NOR=strap` |
| | `unknown` | not shown |

- A tool never offers a `strap` or `unknown` eMMC, or one of a board whose module
  is written through the board, as a module to write in a USB reader.
- **Whole OS images with no bootloader in them:** on a board with no SPI NOR, a
  tool that writes one to an SD card, or to an eMMC whose boot partitions the
  BootROM does not boot, checks that the bootloader fits before the first
  partition and writes it there, or warns that the board will not boot. An SD
  card has no boot partitions, so there the bootloader is always in the user
  area.
- **A board with no `boot.config`:** each key is `unknown`, under the same rules,
  unless the tool has another source for that board, which it names. The Libre
  Computer app has two. The board's storage keywords on libre.computer give
  `SD_SLOT` and `EMMC`: `yes` / `socket` for a keyword naming the medium, `no` /
  `none` where the keywords name the board's storage without it, `unknown` where
  they name no storage (`shared/core/catalogue/images.go` `sdSlotFact`,
  `emmcFact`). Its board profile's `nor` flag gives `SPI_NOR`, `yes` or `no`
  (`shared/core/catalogue/bootfacts.go` `NorFact`, `UserAreaBootloader`).

## Runtime board paths

`lgpio` / `ldto` `cd` to the install (or repo) root and open:

```text
$VENDOR/$BOARD/gpio.map
$VENDOR/$BOARD/dt/
$VENDOR/$BOARD/dt.map
$VENDOR/$BOARD/dt.deps
$VENDOR/$BOARD/dt.config
```

`$VENDOR` / `$BOARD` from DMI, or set in the environment.

## LBS / SPI NOR

Libre Computer U-Boot SPI builds package LWT overlays into a FIT image
(`LBS_LWT_PATH`, `make BOARD_NAME=…`). Boot-time `overlays=` uses the FIT
copy — rebuild LBS after renaming overlays so NOR matches the tree.

## Related

- [README.md](../README.md)  
- [ldto.md](ldto.md)  
- [lgpio.md](lgpio.md)  
