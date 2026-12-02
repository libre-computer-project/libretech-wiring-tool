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

`boot.config` (in `libre-computer-dtoverlay`) says what the board's BootROM boots
from and which storage media the board has, for flashing tools; nothing in LWT
itself reads it.
`EMMC_BOOT_PARTITIONS=yes` means the bootloader can live in the eMMC `boot0` /
`boot1` hardware partitions; `no` means the BootROM reads the eMMC user area
only, so the bootloader sits at the vendor boot sector before the first
partition; `unknown` means not shown and is treated as `no`.
`EMMC_BOOT_SELECT` says how the BootROM reaches a boot partition: `switch`
means it switches to `boot0` / `boot1` itself, so nothing sets the eMMC's
`PARTITION_CONFIG`; `boot-operation` means it runs the eMMC boot operation,
which the card serves only from the boot partition `BOOT_PARTITION_ENABLE`
(EXT_CSD 179) enables, so the board's own U-Boot sets that field after writing
the bootloader there (a flashing tool does not, and cannot over USB mass
storage); `none` goes with `EMMC_BOOT_PARTITIONS=no`; `unknown` means not read
from the ROM or measured, and a tool then writes no bootloader to a boot
partition. `SPI_NOR=yes`
means the board has SPI NOR, which holds its bootloader; `no` means none is
fitted; `strap` means the design fits it per unit, a boot strap choosing what
the BootROM boots (a unit may have SPI NOR, an eMMC, or both), so a tool offers
what the board may have and asks each unit what it has; `unknown` means not
shown, and is treated as `no`. On a board with no SPI NOR, a tool that writes a whole OS image with no
bootloader in it to an SD card, or to an eMMC whose boot partitions the BootROM
does not boot, checks that the bootloader fits before the first partition and
writes it there, or warns that the board will not boot. An SD card has no boot
partitions, so there the bootloader is always in the user area.
`SD_SLOT=yes` means the board has a microSD slot; `no` means it has none;
`unknown` means not shown (on a compute module the slot is the carrier's): a
tool still offers an SD card, and says that the slot is not documented (on a
compute module, that it is the carrier's). `EMMC=socket` means an eMMC module
socket, so the eMMC can be taken off and written in a USB reader; `soldered`
means an eMMC soldered on the board (on a compute module, on the module);
`none` means no eMMC; `strap` means an eMMC soldered per unit, as `SPI_NOR=strap`;
`unknown` means not shown. A tool never offers a `strap` or `unknown` eMMC as a
module to write in a USB reader. For a board with no
`boot.config`, each key is `unknown`, under the same rules, unless the tool has
another source for that board, which it names. The Libre Computer app has two:
the board's storage keywords on libre.computer give `SD_SLOT` and `EMMC` (`yes`
/ `socket` for a keyword naming the medium, `no` / `none` where the keywords
name the board's storage without it, `unknown` where they name no storage;
`shared/core/catalogue/images.go` `sdSlotFact`, `emmcFact`), and its board
profile's `nor` flag gives `SPI_NOR` (`yes` or `no`;
`shared/core/catalogue/bootfacts.go` `NorFact`, `UserAreaBootloader`).
`make check` validates every board's file.

The packages register `/usr/bin/lgpio` and `/usr/bin/ldto` with
`update-alternatives`; `install.sh` (git checkout) registers
`/usr/local/bin/lgpio` and `/usr/local/bin/ldto` instead.

From the git tree:

```bash
sudo make install              # install-lgpio + install-ldto (builds first)
sudo make install-lgpio
sudo make install-ldto
# PREFIX=/opt/... DESTDIR=... optional
```

`lgpio debug` sources `gpio.config` and the `GPIO_DEBUG_PATH` it names,
relative to the install root.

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
