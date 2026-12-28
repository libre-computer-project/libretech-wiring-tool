<!--
SPDX-License-Identifier: MIT
-->
# ldto — device-tree overlay tool

Apply Libre Computer device-tree overlays at runtime (configfs) or merge
them into the EFI/boot DTB for the next boot. Resolves `dt.map` aliases
and auto-applies providers from `dt.deps`.

Package: `libre-computer-dtoverlay` (depends on `device-tree-compiler`).  
Data: `libre-computer/<board>/dt/*.dtbo`, `dt.map`, `dt.deps`, `dt.config`.

## Board detection

Same DMI / `VENDOR` / `BOARD` as [lgpio](lgpio.md). Host-side (no configfs):

```bash
export VENDOR=libre-computer BOARD=aml-s905x-cc
./ldto list
./ldto info spi-cc-1cs
./ldto enable --dry-run spi-cc-1cs-ili9341
./ldto conflicts spi-cc-1cs-enc28j60 spi-cc-1cs-ili9341
```

### What each command needs

| Needs | Commands |
|---|---|
| nothing: any host | `help`, `list`, `info`, `conflicts`, `enable --dry-run`, `merge --dry-run` |
| the device-tree configfs interface, on the board (Libre Computer kernels have it, mainline kernels do not; use `merge` there) | `enable`, `disable`, `active` |
| the firmware's or ESP's DTB, on the board | `merge`, `show`, `diff`, `edit`, `reset`, `current`, `status` (which also lists the runtime overlays when configfs is present) |

On a host without `/sys/firmware/fdt` both dry-runs print the plan and run the
pin/resource conflict check, then report the `fdtoverlay` chain check as
`SKIPPED`.

Testing: `LDTO_SYSROOT` prefixes every system path and `LDTO_EFI_DTB` names
the ESP `dtb/` directory; `make check-ldto` runs the merge lifecycle in a
scratch root.

## Commands

```text
ldto list [--all|-a]
ldto status
ldto active [OVERLAY]
ldto enable [--dry-run|-n] [--no-preflight] OVERLAY [pin=N|bcm=N|addr=0xHH] [OVERLAY...]
ldto disable OVERLAY...
ldto info OVERLAY|ALIAS...
ldto conflicts [OVERLAY|ALIAS [pin=N|bcm=N|addr=0xHH]]...
ldto hat-probe [--bus /dev/i2c-N | --file FILE]
ldto current
ldto merge [--dry-run|-n] [--force] [--no-check] OVERLAY [pin=N|bcm=N|addr=0xHH] [OVERLAY...]
ldto show [OVERLAY|ALIAS]
ldto diff
ldto edit
ldto reset
```

### list

Prints canonical overlays (`.dtbo`, or `.dts` if not built). Same-dir legacy
symlink aliases (e.g. `spicc` → `spi-cc-1cs`) are hidden by default and still
accepted by every command; pass `--all` (`-a`) to include them:

```text
OVERLAY                        ALIAS                    SUMMARY
spi-cc-1cs                     H40P_SPI_0_1CS           SPICC on Header 7J1
i2c-ao                         H40P_I2C_0               I2C_AO on Header 7J1
```

`SUMMARY` comes from the overlay DTS header (`Summary:` field).

### info

Description, requires / required-by (`dt.deps`), map aliases, GPIO
connections (DTS pads × `gpio.map`), and header pin notes.

```bash
ldto info spi-cc-1cs-enc28j60
ldto info H40P_SPI_0_1CS
```

### enable / disable

```bash
# Temporary (until reboot) via configfs
sudo ldto enable spi-cc-1cs-ili9341
# Providers from dt.deps applied first (e.g. spi-cc-1cs)

ldto enable --dry-run spi-cc-1cs-ili9341   # plan + pins + optional fdtoverlay chain check
ldto enable -n H40P_SPI_0_2CS_LCD_35
sudo ldto enable --no-preflight …          # skip conflict gate AND chain check (not recommended)

sudo ldto disable spi-cc-1cs-ili9341 spi-cc-1cs   # name the provider too to remove it
```

**Autoload + clean apply:** `enable` expands `dt.deps`, then runs two gates
before touching configfs:

1. **Conflicts** — the same check as `ldto conflicts` over the plan plus the
   currently applied overlays.
2. **Chain preflight** — `fdtoverlay` of the new steps onto a live base:
   `/sys/firmware/fdt` with the currently applied overlays re-applied in the
   order they went in (providers first). It also refuses an overlay that
   defines a label the tree already has: `fdtoverlay` and U-Boot accept that,
   the running kernel does not. `ldto merge` and a reboot can apply it.

If either gate fails it prints a `WARNING` (for the chain: `apply not clean
at overlay '…'`, the plan, and the steps that would have succeeded) and
**applies nothing**. An unreadable `/sys/firmware/fdt` is a failed preflight
too. `--no-preflight` skips **both** gates. If configfs fails mid-chain after
preflight, overlays applied in *this* command are rolled back. After each
step `ldto` checks that the kernel really took the overlay, because the
configfs `status` can read `applied` after a refusal.

A device overlay whose bus is off applies cleanly and does nothing. `enable`
and `merge` warn (`... is under ..., which is disabled`). The overlays here
bring their bus in through `dt.deps`; with one of your own, name the bus
first: `ldto enable i2c-ao my-rtc`.

### Removing overlays: newest first

`disable` removes only what you name. A bus that `enable` brought in for a
device stays until you name it.

The kernel undoes overlapping overlays newest first. Two overlays overlap when
both change the same node, or one changes a node above or below the other's.
`/aliases` and the label list count, so overlays that share no pin can still
overlap: `uart-a` and `i2c-ao` both add an alias.

- Name several overlays in any order; `disable` removes the newest first.
- If one you did not name is in the way, `disable` names it and removes
  nothing. Disable that one first, or name both.
- Do not `rmdir` the configfs directory by hand. When the kernel refuses, the
  directory still goes, and the overlay stays in the live tree until reboot
  with no name to remove it by. `ldto status` reports such an overlay.

Hardware overlays can wedge the system if removed while in use — disable
carefully.

#### GPIO interrupts on older kernels

GPIO interrupts come from a small pool of SoC channels (8 on Amlogic GXL).
On a kernel without the Libre Computer fix (`6e51d0c3f6005` /
`f4db5b4c75fb0` in `linux-6.18.y-lc`; `linux-7.4.y-lc` has it), a removed overlay's interrupt keeps its
channel, so applying and removing many overlays that use a GPIO interrupt
(touch controllers, `gpio-key-*`, `pps-gpio`, CAN/Ethernet chips) in one boot
can use the pool up: the next one fails to probe (`irq_meson_gpio: No channel
available`, `-22`) until a reboot. Kernels with the fix give the channel back on
removal, and show the pool in
`/sys/kernel/debug/meson-gpio-intc/<controller>` (free / mapped /
requested per channel).

### Parameterized overlays (`pin=`, `bcm=`, `addr=`)

`enable`, `merge`, and `conflicts` accept per-overlay parameters either
space-separated (`ldto enable w1-gpio-7j1-7 pin=11`) or colon-separated
(`w1-gpio-7j1-7:pin=11`):

- `pin=<N>` / `pin=<HEADER>.<N>` — retarget a `gpios` overlay (`w1-gpio`,
  `pps-gpio`) to another header pin; rewrites both the `gpios` cells (2-cell
  Amlogic/Rockchip, 3-cell Allwinner) and `/__fixups__` across GPIO banks,
  renames the node (`onewire-p11`), and refuses electrical hazards (`TEST_N`,
  PMIC I2C, console UART). Overlays using SoC `interrupts-extended` are
  refused.
- `bcm=<N>` — Raspberry Pi BCM GPIO number (`0..27`), normalized to the
  corresponding `pin=<P>` on `#rpi-header`.
- `addr=<0xHH>` — retarget an I2C device overlay's 7-bit address (`0x03..0x77`),
  renaming both the unit address (`rtc@69`) and `reg = <0x69>`.

Parameterized merges are recorded as `overlay:key=val` in
`/chosen/libretech,ldto-merged` and run through the full conflict gate and
after-check.

### hat-probe

```bash
ldto hat-probe [--bus /dev/i2c-N | --file FILE]
```

Read-only probe of a Raspberry Pi HAT EEPROM (24C32 at `0x50`). Reads
`/sys/bus/i2c/devices/<bus>-0050/eeprom` first (when `at24` is bound), else
performs a read-only 16-bit big-endian `I2C_RDWR` read via `i2ctransfer` or
`python3`. Verifies the `R-Pi` v1 header and per-atom CRC16, prints vendor /
product / PID / UUID, and suggests a matching `H40P_*` overlay without ever
writing to EEPROM or applying an overlay.

### conflicts

Pin occupancy for the named overlays (deps expanded) plus any **active**
overlays (configfs `status` = `applied`; leftover unapplied directories are
ignored) when configfs is present.

```bash
ldto conflicts spi-cc-1cs-enc28j60 spi-cc-1cs-ili9341
```

- **Occupancy** — every resolved header pin and which overlays claim it  
- **Conflicts** — the same pin, or the same resource token, claimed by
  overlays that are **not** in a provider→consumer relationship (shared SPI
  bus pins between a bus overlay and its device are OK; two independent
  devices on the same pins are not)

Resource tokens cover what is not a pin: a controller only one overlay may
configure (`bus:pwm_AO_ab`), an I2C address, a label, an `/aliases` name. They
come from the `Resource-*` header lines and from the overlay body
([overlays.md](overlays.md#resource-tokens)).

**One provider per controller.** Two overlays that each set up the same
controller do not add up: the second is ignored at run time, or replaces the
first after a merge. For both outputs of a PWM controller use the combined
overlay (`pwm-ao-6`, `pwm-ef`), not the two single ones.

A legacy name (a symlink, such as `spicc` for `spi-cc-1cs`) is the same overlay
as its target in every command.

Exit status `2` if conflicts are reported.

### merge / show / diff / edit / reset / current

Permanent path: merge overlays into the EFI DTB override (see board
`dt.config` for `DT_OVERRIDE` path). Effective after reboot.

> **Tritium H5: do not use `ldto merge` for now.** The board may not start again. Use
> `sudo ldto enable <overlay>` after each start, which needs a Libre Computer kernel. If a merge has
> stopped the board, delete the `.dtb` file under `dtb/allwinner/` on the system's boot (FAT)
> partition, from another computer.

```bash
sudo ldto merge spi-cc-1cs-ili9341
ldto merge --dry-run spi-cc-1cs-ili9341   # conflicts + chain preflight (no ESP write)
ldto show          # next-boot DTB as DTS
ldto show OVERLAY  # one overlay's .dtbo as DTS
sudo ldto diff     # running vs next-boot
sudo ldto edit     # hand-edit the next-boot DTB in $EDITOR (default vim)
sudo ldto reset    # remove override DTB (reboot before the next merge)
ldto status        # configfs actives, merged set, next-boot state
sudo ldto current  # running firmware DTB as DTS
```

`edit` decompiles the existing override to DTS, opens it in `$EDITOR`, and
recompiles it. If the decompile, the editor, or the recompile fails, the
override is left unchanged; otherwise the recompiled DTB replaces it, with its
merge record kept and marked edited (advisory). Saving with no change writes
nothing; if the file changed while the editor was open, the edit is not
installed (it is kept in `/tmp`). `$EDITOR` may carry arguments and must wait
until the file is closed (`gvim -f`, `code -w`). It needs an override to
exist (run `merge` first).

#### Which DT boots

U-Boot loads the override DTB if it exists, else its own
built-in DT. The override is a self-contained copy; it does not follow later
changes to the built-in DT (or to the overlays U-Boot applies to it).

#### Overlays U-Boot applies

Overlays named in `overlays=` in the board configuration skip the
gates described here. U-Boot adds missing providers, but it does **not** check
for conflicts, and an overlay it cannot find is skipped with a console message
only. Check the list first with `ldto conflicts A B C`. With an override in
place these overlays do not reach Linux at all.

#### Merge record

Every override ldto writes carries `/chosen` properties:
`libretech,ldto-merged` (the overlays merged, in order),
`libretech,ldto-u-boot` (the U-Boot version whose built-in DT the override
started from, carried across later merges),
`libretech,ldto-base` (`builtin:<u-boot version>`, `override:<id>`,
`override-unstamped` when it was merged onto an override with no record --
then the list holds only what ldto added -- `override-modified` when that
override was changed outside ldto, or `running-forced` for `merge --force`
onto a removed override that is still running), `libretech,ldto-edited` after
`edit`, `libretech,ldto-boot-id` (the boot that wrote it), and
`libretech,ldto-id`, a hash of the DTB that changes with every
write. U-Boot and the EFI stub keep them, so the running system shows the
record of the DT it booted under `/proc/device-tree/chosen`.

#### How a merge is applied

`merge` expands `dt.deps` (providers first). Overlays
already in the override's record are skipped (`already merged`; nothing new =
nothing to do). The new steps are conflict-checked against each other **and
against the overlays already merged** (runtime-only overlays are reported as
"gone after reboot", not gated), then applied to a **temp** copy of the
existing override -- or, with none, of this boot's DT with its per-boot
`/chosen` values removed (`kaslr-seed`, `rng-seed`, `u-boot,version`, the EFI
`linux,uefi-*` and kexec entries) and U-Boot's own DT fix-ups undone from the
record U-Boot leaves of them (without that record, `merge` warns that this
boot's values are frozen in). Only if **every** step succeeds is the
stamped result installed to the ESP; otherwise `WARNING: merge aborted — ESP
override not modified`.

#### After-check

Before installing, merge replays the new steps one at a
time and refuses (`WARNING: after-check: …`) if

- an overlay writes a node **below** its fragment target that the tree
  already has and changes its properties -- it meant to add a node and
  rewrote a live one (properties set on the target node itself are the
  normal way to adjust a node and are allowed);
- a pinctrl group (of a node's live state: the first `default`, then
  `init`) or a GPIO line (controller + cells, flags ignored) ends up held by
  two **enabled** nodes when it was not shared before -- this also catches
  clashes with the board's own devices (an LED, the console UART), which the
  header-pin gate cannot see;
- with debugfs mounted (`/sys/kernel/debug/pinctrl`, read as root), a **pad**
  ends up muxed by two enabled nodes through *different* groups or a GPIO --
  e.g. a second UART group on the console's pads. The pads behind each group
  and GPIO line come from the running kernel's `pingroups` / `pins`; without
  debugfs this level is skipped silently.

`--no-check` skips it. Runtime `enable` and `edit` do not run it.

When U-Boot now reports a different `u-boot,version` than the one recorded
in `libretech,ldto-u-boot`, `status` and `merge` warn that the override
still shadows the newer built-in DT.

#### Next boot and this boot

`status`, `merge` and `enable` compare the booted
DT's `libretech,ldto-id` with the override file:

| State | Meaning |
|---|---|
| `builtin` | no override; this boot used the built-in DT too |
| `sync` | the next boot loads the override this boot used |
| `pending-merge` / `changed` | the override was written or edited after this boot -- reboot to apply |
| `ignored` | this boot ran no override, and the file was written by ldto in an earlier boot: either it was copied here during this boot (a reboot loads it) or the bootloader does not read it (boot path, `fdtfile`). Advisory -- ldto never reads the wall clock, which a board without an RTC does not have before NTP, so it cannot tell the two apart |
| `removed` | this boot runs an override that has since been removed (`reset`, deleted) -- reboot to apply |
| `replaced` | the override was overwritten by another tool (e.g. a kernel deploy); the overlays merged in this boot's DT are not in it |
| `tampered` | the override changed outside ldto; its record is advisory |
| `legacy` | an override with no ldto record: cannot compare |

`merge` **refuses** in state `removed`: with no override file its base would be
this boot's DT, which still holds the removed overlays. Reboot first, or
`--force`. When this boot ran no recorded override, `reset` leaves a marker
in `/run/ldto` with the same effect until the next boot -- unless every
write of the removed file happened in this boot, by ldto, starting from this
boot's DT as the built-in base, which shows this boot's DT is the built-in
one. A file that ran
in this boot is therefore never mistaken for the built-in DT, at the price
of a refused merge (until reboot) after resetting a DTB another tool dropped
on the ESP during a built-in boot.

A kernel package or deploy that writes the ESP DTB path replaces the override
(state `replaced`); merge the overlays again afterwards.

#### Runtime and merged overlays together

`enable` / `disable` act on this boot's
tree, which already holds the overlays merged into the DT it booted
(`/proc/device-tree/chosen/libretech,ldto-merged`). `enable` does not apply
those again and checks new overlays for conflicts against them; `disable`
cannot remove them (reset, reboot, merge the rest again, reboot). `disable` refuses
to remove a provider (a bus) while an active overlay that needs it stays.
Runtime overlays are gone after a reboot; `merge` names the ones it does not
include.

#### Failures and recovery

One changing command runs at a time (lock in `/run/ldto`; a
second waits `LDTO_LOCK_WAIT` seconds, default 10, then gives up having
changed nothing; without a writable `/run/ldto` it refuses). The override is
never written in place: the new DTB is staged in the same directory, flushed
and compared, renamed over the old one, and the directory flushed, so a
power cut leaves the old file or the new one (FAT may then want an `fsck`;
the comparisons read through the page cache, not the medium). `reset`
records itself in `/run/ldto` before removing the file and refuses if it
cannot. Ctrl-C during `enable` rolls back what that command applied. If a
merged DTB does not boot, remove `dtb/<path>` from the boot partition: the
board then boots U-Boot's built-in DT. Put the card or drive in another
computer to do it; for a system on eMMC, start the board from a card or USB
drive (Select Boot in the boot menu) and mount the eMMC's boot partition.

An override with no ldto record that is deleted by hand (not with
`ldto reset`) cannot be told apart from the built-in DT for the rest of that
boot; reboot before merging.

## Aliases (dt.map)

Board-agnostic names for common 40-pin functions (values are **canonical**
overlay basenames). A key names a **position**, not a SoC controller: it
means the same header pins on every board that has it, so a HAT that works
with `H40P_SPI_0_1CS` on one board works with it on all of them.

| Slot | Header pins (Raspberry Pi numbering) |
|---|---|
| `H40P_I2C_0` | 3 (SDA), 5 (SCL) -- Raspberry Pi calls this `i2c_arm` (`/dev/i2c-1`) |
| `H40P_I2C_1` | 27 (SDA), 28 (SCL) -- Raspberry Pi calls this `i2c_vc` / HAT ID (`/dev/i2c-0`) |
| `H40P_I2S_0` | 12 (BCLK), 35 (LRCK), 38 (DIN), 40 (DOUT) -- Raspberry Pi PCM/I2S audio |
| `H40P_SPI_0_1CS` | 19 (MOSI), 21 (MISO), 23 (SCLK), 24 (CS0) |
| `H40P_SPI_0_2CS` | as `_1CS`, plus 26 (CS1) |
| `H40P_SPI_1_1CS` | 38 (MOSI), 40 (MISO), 12 (SCLK), 35 (CS0) -- the Pi's SPI1 pins, but not its signal order (Pi: 35 MISO, 40 SCLK, 12 CE0); a Pi SPI1 HAT does not work here |
| `H40P_UART_0` | 8 (TX), 10 (RX) -- no flow control |
| `H40P_UART_P<tx>_P<rx>` | a UART on the two named pins |
| `H40P_PWM_P<n>` | PWM on pin n |

Grammar: `H40P_<SLOT>[_<DEVICE>]`, where `<SLOT>` is a row above and
`_<DEVICE>` names what sits on that slot (`_DEV` for spidev, a panel or
sensor). Naming rules enforced by `make check` (`check-lwt.py`) and
`make check-overlay-pins`:

- **Shared by at least two boards, at identical pins.** A key exists only
  when two or more boards (two `dt/` trees -- revisions sharing one `dt/`
  count once) map it, and every one of them muxes the same header pin
  positions. An overlay only one board has is enabled by its name.
- **Position, not controller.** A board whose controller cannot reach a
  slot's pins does not get that key. Its overlay is still there under its own
  name. For example, H3's SPI1 is on pins 22/32/36/37, so it has no
  `H40P_SPI_1_1CS`; `ldto enable spi-1-1cs` still works.
- **Device / sensor suffix.** `UPPER_SNAKE` (`A-Z0-9_`), lowercase `x` only in
  pixel dimensions (`128x64`, `240x240`). Prefer the IC/chip slug (`DS3231`,
  `BME280`, `MCP2515_CAN0`); use a product slug only for multi-chip or
  fixed-wiring HATs (`RPI_SENSE`, `PITFT22`, `LCD_35_WAVESHARE`). Role
  suffixes: `_DEV` = userspace `spidev`, `_AUTO` = thermal/auto-controlled
  variant.
- **Length and cardinality.** Every key is at most 47 bytes (U-Boot
  `BOARD_CONFIG_OV_NAME_LEN = 48`) and maps strictly 1:1 per board to a
  canonical non-symlink overlay basename.
- **Nothing outside the three namespaces.** Only `H40P_`, `DSI_<n>_`, and
  `CSI_<n>_` keys belong in `dt.map`. CPU operating points, NOR flash, a
  carrier board, a debug UART, a bare camera bus (`CSI_0_I2C`), or non-bus
  GPIO overlays (`w1-gpio`, `pps-gpio`, `gpio-shutdown`) stay outside `dt.map`
  under canonical silk-free basenames.

### DSI and CSI connectors

`DSI_<n>_<DEVICE>` and `CSI_<n>_<SENSOR>` name DSI or CSI connector `n` on that
board, then the panel or camera sensor (`n` starts at 0). Connector keys have
no 40-pin header pin set and do not wait for a second board.

```
DSI_0_LCD_7_RPI    dsi-rpi-7inch
CSI_0_OV5647       csi-ov5647
```

Use `ldto list` / `ldto info <alias>` for the board’s actual mapping.

## Dependencies (dt.deps)

Auto-generated (`make deps` / `scripts/overlay-deps.py`). `enable` and
`merge` expand consumers so bus overlays apply before devices.

A cycle in `dt.deps`, or a provider chain deeper than 16, is reported as a
`WARNING` and the command fails.

## Related

- [overlays.md](overlays.md) — source layout, naming, headers  
- [gpio-map.md](gpio-map.md) — pinout cross-ref used by `info` / `conflicts`  
- [README.md](../README.md) — index  
