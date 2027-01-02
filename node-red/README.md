<!--
SPDX-License-Identifier: MIT
-->
# Node-RED nodes for Libre Computer boards

Digital input and output on the board's headers, from Node-RED. The nodes use the
kernel's GPIO interface directly: no Python, no `RPi.GPIO`, no daemon.

| Node | Does |
|---|---|
| **gpio in** | sends `0` or `1` when a pin changes; pull-up or pull-down, debounce, invert |
| **gpio out** | drives a pin from `0`, `1`, `true`, `false`, `"on"`, `"off"`; push-pull, open drain or open source |

The pin list comes from the wiring tool's [`gpio.map`](../docs/gpio-map.md) for the
board Node-RED runs on, so it shows every mapped header under its own pin names.

## Needs

- Linux 5.10 or later, 64-bit or 32-bit ARM (or x86-64), glibc 2.34 or later.
  Alpine, which the Node-RED container images use, is not supported yet.
- Node.js 18 or later, Node-RED 3 or later.
- Read and write access to `/dev/gpiochip*` for the user Node-RED runs as. Libre
  Computer images give it to the `gpio` group.

Tried on Sweet Potato V2, Solitude, ROC-RK3399-PC and Tritium (H5). The other boards'
pin lists come from the same maps `lgpio` uses, but the nodes have not run on them.

## Behaviour to know

- **Pin 15 on Le, Sweet and Das Potato is refused.** It is the SoC's `TEST_N`: as
  an input that reads low it takes the board down, and with the pull-down on, the board
  stays off until its power is removed.
- **A pin with no free interrupt is polled** every 10 ms. The node's status says so.
- **gpio out leaves the pin alone until its first message**, unless a start level is set.
- **A level is not guaranteed after the flow stops.**
- **The board is named by its firmware (DMI), or by the device tree when there is none.**
  A compute module without DMI shows the module's pins, not the carrier's. Set
  `LC_GPIO_VENDOR=libre-computer` and `LC_GPIO_BOARD=<board>` to name it yourself.
- **A pin an overlay uses is flagged, not refused.** The pin list, a warning and the node's
  status name the overlay. Using the pin takes it away from I2C, SPI and so on. Overlays
  that `ldto` enabled or merged are seen; those U-Boot applied from `overlays=` are not.

## Build and test

```bash
make            # native module for arm64, armhf and x86-64, plus the pin maps
make test       # host tests, no hardware
make pack       # build/libre-computer-node-red-wiring-<version>.tgz
```

`tools/load-test.sh <node> <red.js> <user dir>` checks that an installed package loads in
that Node-RED; it needs no board. On a board, with **nothing connected** to the pins named:

```bash
node tools/hardware.js 7J1-7 7J1-13
tools/node-red-e2e.sh <node> <red.js> <user dir> <out pin> <in pin> [refused pin]
```

`hardware.js` never drives a pin: it moves each one with the SoC's own pull-up and
pull-down. On Allwinner boards that cannot exercise interrupts, and it says so (`PART`).
`FIXED` is a pin the board itself holds high or low. `node-red-e2e.sh` drives the out pin
and reads it back from the kernel.
