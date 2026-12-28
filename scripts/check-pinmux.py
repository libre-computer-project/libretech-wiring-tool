#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Da Xue <da@libre.computer>
"""Cross-check gpio.map Desc (alt-mux column) against the SoC's mux table.

check-lwt.py validates the *offsets* (Chip/Line vs dt-bindings). This validates
the *mux inventory*: for every header pad, does Desc list the functions the SoC
can actually mux onto that pad, and does every Desc token correspond to a real
one?

Authority per SoC family (best available, in order of preference):

    meson GXL / G12A   drivers/pinctrl/meson/pinctrl-meson-{gxl,g12a}.c
                       <group>_pins[] = { PAD } enumerates every muxable
                       group, so pad -> {groups} is the driver's whole table.
    sunxi H3 / H5      drivers/pinctrl/sunxi/pinctrl-sun{8i-h3,50i-h5}.c
                       SUNXI_PIN(...) carries all four mux functions per pad,
                       transcribed from the datasheet pin-list.
    rockchip RK3328    NO per-pin enumeration exists in the kernel (DT encodes
                       mux indices, not names), and no RK3328 TRM is in the
                       tree -- reported as unaudited, never as clean.

The kernel driver is a *proxy* for the datasheet, not the datasheet: mainline
omits functions nobody upstreamed (GXL JTAG on GPIOH_6..9 is the known case).
So a Desc token with no kernel group is reported separately from a kernel group
missing from Desc -- the first is usually datasheet-only, the second is usually
a gap in the map.

It also cross-checks the rows the mux check has to skip: for a supply or ground
row, Chip carries the rail class and Ref carries the board's own net name, and
the two must describe the same net. Four boards published a 3.3V supply as
ground on header pin 17 for four years because nothing compared them (--rails
runs that check alone; it needs no kernel tree).

--rails also checks the Pad (BGA ball) column of every board against the ball
the vendor's pin table gives that pad -- Rockchip via the datasheet's Pin
Number Order table, Amlogic and Allwinner via their gpio_electrical.json. The
kernel carries no balls, so this is the only authority Pad has.

Usage:
    scripts/check-pinmux.py [--board B] [--linux PATH] [--verbose] [--strict]
    scripts/check-pinmux.py --rails [--board B]
    scripts/check-pinmux.py --self-test
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LC = ROOT / "libre-computer"
DEFAULT_LINUX = [
    Path.home() / "git" / "linux-worktree" / "lc74-port",
    Path.home() / "git" / "libretech-builder" / "linux",
]
# Rockchip has no per-pin mux names in the kernel, so its authority is the
# datasheet's Function IO Description table, extracted to JSON by
# tools/gpio_extract.py in the claude doc repo.
DEFAULT_RK_PINMUX = [
    Path.home() / "git" / "claude" / "rockchip" / "rk3328" / "gpio_pinmux.json",
]
# RK3399 splits its IOMUX registers across two syscons -- GPIO0/GPIO1 in
# PMUGRF, GPIO2..4 in GRF -- so its authority is two extracts, merged.
RK_PINMUX = {
    "rk3328": [Path.home() / "git/claude/rockchip/rk3328/gpio_pinmux.json"],
    "rk3399": [Path.home() / "git/claude/rockchip/rk3399/gpio_pinmux.json",
               Path.home() / "git/claude/rockchip/rk3399/gpio_pinmux_pmu.json"],
}

# The pinctrl driver is a SUBSET of the datasheet -- mainline models no JTAG,
# PCM or CLK24 group on GXL -- so checking Desc against the driver alone
# answers a weaker question than it appears to. These are the vendor's own
# multiplexing tables, extracted by tools/gpio_ocr_extract.py in the claude doc
# repo, with every name verified against the PDF text layer.
#
# Keyed by BOARD, not by the SoC name below: SOC_OF_BOARD collapses S905X and
# S805X to "gxl" and A311D and S905D3 to "g12a" because they share a pinctrl
# driver, but they do NOT share a datasheet. S905D3 documents TDMB_D4..D7 on
# six GPIOA pads and A311D documents none of them, which is precisely the
# difference a driver-keyed lookup would erase.
CLAUDE = Path.home() / "git" / "claude"
DATASHEET_JSON = {
    "aml-s905x-cc": CLAUDE / "amlogic/gxl/s905x/gpio_pinmux.json",
    "aml-s905x-cc-v2": CLAUDE / "amlogic/gxl/s905x/gpio_pinmux.json",
    "aml-s905x-cc-v3": CLAUDE / "amlogic/gxl/s905x/gpio_pinmux.json",
    "aml-s805x-ac": CLAUDE / "amlogic/gxl/s805x/gpio_pinmux.json",
    "aml-s805x-ac-v2": CLAUDE / "amlogic/gxl/s805x/gpio_pinmux.json",
    "aml-a311d-cc": CLAUDE / "amlogic/g12sm1/a311d/gpio_pinmux.json",
    "aml-a311d-cc-v01": CLAUDE / "amlogic/g12sm1/a311d/gpio_pinmux.json",
    "aml-a311d-cm": CLAUDE / "amlogic/g12sm1/a311d/gpio_pinmux.json",
    "aml-a311d-cm-rpi-cm4-io": CLAUDE / "amlogic/g12sm1/a311d/gpio_pinmux.json",
    "aml-a311d-cm-rpi-cm5-io": CLAUDE / "amlogic/g12sm1/a311d/gpio_pinmux.json",
    "aml-s905d3-cc": CLAUDE / "amlogic/g12sm1/s905d3/gpio_pinmux.json",
    "aml-s905d3-cc-v01": CLAUDE / "amlogic/g12sm1/s905d3/gpio_pinmux.json",
    "aml-s905d3-cm": CLAUDE / "amlogic/g12sm1/s905d3/gpio_pinmux.json",
    "aml-s905d3-cm-rpi-cm4-io": CLAUDE / "amlogic/g12sm1/s905d3/gpio_pinmux.json",
    "aml-s905d3-cm-rpi-cm5-io": CLAUDE / "amlogic/g12sm1/s905d3/gpio_pinmux.json",
    "all-h3-cc-h3": CLAUDE / "allwinner/h3/gpio_pinmux.json",
    # H5's book states alternates as a row-per-function pin list rather than
    # Func1..FuncN columns, which needed its own reader (gpio_ocr_extract.py
    # --shape pinlist). It carries the mux INDEX per function, which the
    # column-shaped books do not.
    "all-h3-cc-h5": CLAUDE / "allwinner/h5/gpio_pinmux.json",
}

# Chip classes the mux checks must skip: the row is not a muxable SoC pad, so
# there is no pinctrl group to look its Desc up against. Not only rails --
# ADC and PHY are here for the same reason, and PCIE joins them: roc-rk3399-pc
# J21 brings four PCIe lanes and the reference clock out on a 2x15 header, and
# a differential pair is hard-wired silicon, not a mux option. 12V is the
# header's own supply on that connector (J21.3/J21.5 SYS_12V).
#
# Known gap, deliberately not widened here: 1.8V, 3.0V, USB, CLK, I2C, AUDIO,
# DAC and CVBS are also non-mux Chip classes in use and are NOT in this set,
# so they still emit a NOTE per Desc token (14 of them on roc-rk3399-pc alone).
# Adding them is a separate change with its own before/after -- this comment
# exists so the next reader knows the omission is known, not overlooked.
# NC is here for the opposite reason to the rest: not "this pad is fixed
# function" but "this position is wired to nothing". roc-rk3399-pc carries 21
# of them (J12.13-30, J21.1/2, J20.30) so the drawing can show all 30
# positions of each 2x15 connector. There is no pad to audit and no Desc to
# audit it against, so auditing one as a mux pad would only manufacture NOTEs.
# POE is here on the same footing as PCIE: roc-rk3399-pc J1 brings the RJ45
# magnetics' four centre taps out on a 2x3 header, and a transformer tap is
# hard-wired copper, not a mux option. Nothing on that net reaches the SoC.
POWER = {"3.3V", "5V", "12V", "GND", "ADC", "PHY", "PCIE", "POE", "NC"}

# Tokens that carry no function identity -- routing/variant suffixes, pad
# qualifiers, and the drive/pull decorations Rockchip hangs off a mux name.
NOISE = {
    "M0", "M1", "M2", "M3", "S0",
    "PINS", "PIN",
    "AO", "EE",          # domain markers: present in some names, not others
    # instance / bank / master-slave letters: which bus, not which function
    "A", "B", "C", "D", "E", "F", "H", "M", "S", "U", "W", "X", "Z",
}
# Digits stay significant: TDMB_D1 and tdm_b_dout2 are different lanes.

SOC_OF_BOARD = {
    "aml-s905x-cc": "gxl", "aml-s905x-cc-v2": "gxl", "aml-s905x-cc-v3": "gxl",
    "aml-s805x-ac": "gxl", "aml-s805x-ac-v2": "gxl",
    "aml-a311d-cc": "g12a", "aml-a311d-cc-v01": "g12a",
    "aml-a311d-cm": "g12a", "aml-a311d-cm-rpi-cm4-io": "g12a", "aml-a311d-cm-rpi-cm5-io": "g12a",
    "aml-s905d3-cc": "g12a", "aml-s905d3-cc-v01": "g12a",
    "aml-s905d3-cm": "g12a", "aml-s905d3-cm-rpi-cm4-io": "g12a", "aml-s905d3-cm-rpi-cm5-io": "g12a",
    "all-h3-cc-h3": "h3", "all-h3-cc-h5": "h5",
    "roc-rk3328-cc": "rk3328", "roc-rk3328-cc-v2": "rk3328",
    "roc-rk3399-pc": "rk3399",
}

# SUSPECT rows that have been CONFIRMED against the book and are a real
# datasheet/driver disagreement rather than a shifted row. Keyed by
# (SoC, pad, function); the value says what was read where.
#
# The rule this closes is "confirm before adding" -- so a confirmation has to
# be recorded somewhere, and it belongs beside the check that asks for it. An
# entry here still prints; it just prints as the answer rather than as the
# question, and adds nothing to any board map, because the mainline driver has
# no group for it and no overlay can select it.
CONFIRMED_DISAGREEMENT = {
    ("g12a", "GPIOAO_9", "IR_REMOTE_OUT"):
        "A311D p224 and S905D3 p187 both print IR_REMOTE_OUT on GPIOAO_9's "
        "own row (Func2, AO_RTI_PIN_MUX_REG1 [7:4], which gpio_reg_crosscheck "
        "confirms against the driver's arithmetic for GPIOAO_9); "
        "pinctrl-meson-g12a.c's remote_ao_out_pins[] lists only GPIOAO_4",
}

DRIVER = {
    "gxl": "drivers/pinctrl/meson/pinctrl-meson-gxl.c",
    "g12a": "drivers/pinctrl/meson/pinctrl-meson-g12a.c",
    "h3": "drivers/pinctrl/sunxi/pinctrl-sun8i-h3.c",
    "h5": "drivers/pinctrl/sunxi/pinctrl-sun50i-h5.c",
}


# Same function, different vocabulary. Datasheet/silk names on the left of each
# pair, kernel driver names on the right; both sides normalise to the first.
ALIAS = {
    "TWI": "I2C",          # Allwinner calls I2C "TWI"
    "SCL": "SCK",
    "SLAVE": "S",          # meson i2c_ao_slave_* == datasheet I2C_AO_S0_*
    "MASTER": "M",
    "SYNC": "FS",          # I2S/TDM frame sync
    "LRCK": "FS",
    "SCLK": "CLK",
    # A data lane is one pad; the driver splits it per direction, the
    # datasheet names the lane. TDMB_D1 == tdm_b_dout1 == tdm_b_din1.
    "DOUT": "D",
    "DIN": "D",
    "SDO": "D",
    "SDI": "D",
    # meson TSIN groups fold the controller letter into the signal
    "ASOP": "SOP",
    "ACLK": "CLK",
    "ADIN": "D",
    "AVALID": "VALID",
    "AFAIL": "FAIL",
    "EINT": "INT",
    "OWA": "SPDIF",        # Allwinner calls S/PDIF "OWA" (One Wire Audio)
    "MMC": "SDC",          # sunxi driver "mmc2" == datasheet SDC2
    "PCM": "I2S",          # sunxi: one block, datasheet says PCM, driver I2S
    "DATA": "D",           # rockchip TRM cif_data5m1 == datasheet cif_d5m1
}


def squash(name: str) -> str:
    """Separator-insensitive form: I2SOUT_CH45 == i2s_out_ch45."""
    return re.sub(r"[^A-Z0-9]", "", name.upper())


def canon(name: str) -> str:
    """Squash plus the decorations that ride along with a Rockchip mux name.

    `cif_data5m1` (TRM) and `CIF_D5_M1_u` (map) are one function wearing three
    differences: DATA vs D, a glued vs separated M-route marker, and a reset-
    pull suffix. Length guards keep the strippers off short names -- PWM1 must
    not lose its M1 and become PW.
    """
    # The reset pull is written as a LOWERCASE, underscore-separated suffix --
    # I2C2_SCL_u, SPI3_CLK_d -- so strip it before case is thrown away. Doing
    # it after squashing needed a guard (a digit before the U/D/Z) that failed
    # on every name ending in a letter, leaving 29 real RK3399 muxes unmatched;
    # doing it without a guard would eat the D of SPI2_TXD. Case and the
    # separator together say which is which, and both are still here.
    name = re.sub(r"_[udz]$", "", name)
    s = squash(name).replace("DBG", "")
    m = re.match(r"^(.*\d)[UDZ]$", s)       # reset pull, glued: …1u
    if m and len(m.group(1)) >= 4:
        s = m.group(1)
    m = re.match(r"^(.*?)M\d$", s)          # route marker: …M0 / …M1
    if m and len(m.group(1)) >= 4:
        s = m.group(1)
    return s.replace("DATA", "D")


def tokens(name: str) -> frozenset[str]:
    """Comparable token set: case/underscore/instance-suffix insensitive."""
    out = raw_tokens(name)
    return frozenset(t for t in out if t not in NOISE) or frozenset(out)


# Controllers whose instance letter is glued on in datasheet names: TDMB_D1,
# PCMA, TSINB. Only these split -- EMMC or DATA must not become EMM+C / DAT+A.
GLUED_INSTANCE = {"TDM", "PCM", "PDM", "TSIN", "I2S", "SPI", "UART", "PWM", "I2C"}


def instances(name: str) -> frozenset[str]:
    """The single-letter instance markers a name carries: UART_TX_B -> {B},
    TDMB_D1 -> {B}, tdm_c_dout2_a -> {C, A} (a bank suffix counts too). A
    letter with a lane number (D1) or an aliased word (DATA, DOUT) is not one.
    tokens() drops instance letters as NOISE so that a name with no instance
    still matches one that has it; this keeps them so that two names with
    DIFFERENT instances do not (UART_TX_B is not uart_tx_a)."""
    out = set()
    for p in re.split(r"[^A-Za-z0-9]+", re.sub(r"_[udz]$", "", name).upper()):
        if len(p) == 1 and p in "ABCDEF":
            out.add(p)
            continue
        m = re.match(r"^([A-Z0-9]*?[A-Z])([A-F])$", p)
        if m and m.group(1) in GLUED_INSTANCE:
            out.add(m.group(2))
    return frozenset(out)


def raw_tokens(name: str) -> set[str]:
    """tokens() before the NOISE filter."""
    # Same lowercase reset-pull suffix canon() drops, dropped here too -- left
    # in, the stray U/D became a token of its own and no map name could ever be
    # a subset of the TRM's.
    parts = re.split(r"[^A-Za-z0-9]+", re.sub(r"_[udz]$", "", name).upper())
    out = set()
    for p in parts:
        if not p:
            continue
        # rockchip glues the reference design's CONSUMER onto the block name --
        # uart2dbg, i2c2tp_scl (touch panel), spi2tpm_rxd, uart0bt_sin,
        # uart3gps_ctsn -- so the TRM says who Rockchip expected to wire there
        # and the board map says only which controller it is. The consumer is
        # not part of the function, and keeping it left 29 real RK3399 muxes
        # looking unmatched. DBG is the same rule, written out longhand before.
        p = re.sub(r"DBG$", "", p)
        # Split at the LAST digit, not after a run of letters: the block name
        # may itself contain one, and I2C6TPM is i2c6 + tpm, not i + 2 + ....
        # A letters-then-digit rule silently skipped every I2C consumer and
        # left those four looking like omissions.
        m = re.match(r"^(.*\d)[A-Z]{2,}$", p)
        if m:
            p = m.group(1)
        # split a trailing instance number so UART2 and UART_2 agree, and so
        # I2C0 splits to I2C+0 (the leading 2 is part of the block name)
        m = re.match(r"^(.*[A-Z])(\d+)$", p)
        if m:
            p, num = m.group(1), m.group(2)
            out.add(num)
        # split a trailing instance letter: TDMB == tdm_b
        m = re.match(r"^([A-Z]{3,})([A-C])$", p)
        if m:
            out.add(m.group(2))
            p = m.group(1)
        out.add(ALIAS.get(p, p))
    return out


def match_score(a: str, b: str) -> int:
    """How well two names from different vocabularies agree. 0 means not at all.

    Graded rather than boolean because the loose rules are ambiguous on their
    own: {i2c,sck,ao} is a subset of {i2c,slave,sck,ao}, so a Desc listing
    I2C_SCK_AO would otherwise be read as covering the pad's *separate*
    i2c_slave_sck_ao function. The caller resolves that by giving each Desc
    token to its best-matching function only.
    """
    sa, sb = squash(a), squash(b)
    if sa and sb and sa == sb:
        return 4
    ca, cb = canon(a), canon(b)
    if ca and cb and ca == cb:
        return 3
    # Both name an instance and share none: a different controller of the same
    # kind (UART_TX_B vs uart_tx_a, PWM_F vs pwm_e, TDMA_D1 vs tdm_b_dout1).
    ia, ib = instances(a), instances(b)
    if ia and ib and not ia & ib:
        return 0
    if sa and sb and (sa in sb or sb in sa):
        return 2
    ta, tb = tokens(a), tokens(b)
    if not ta or not tb:
        return 0
    if ta <= tb or tb <= ta:
        return 1
    return 0


def same_function(a: str, b: str) -> bool:
    """Do two names from different vocabularies denote the same function?"""
    return match_score(a, b) > 0


def covered(known: set[str], listed: list[str]) -> set[str]:
    """Which known functions does this Desc actually account for?

    Each Desc token is spent on the single function it matches best, so a
    less specific token cannot stand in for a more specific function that the
    same pad also has.
    """
    pairs = sorted(
        ((match_score(g, t), g, t) for g in known for t in listed),
        key=lambda p: (-p[0], p[1], p[2]))
    used_g, used_t = set(), set()
    for score, group, tok in pairs:
        if score == 0 or group in used_g or tok in used_t:
            continue
        used_g.add(group)
        used_t.add(tok)
    return used_g


# ---------------------------------------------------------------- authorities


def meson_pad_muxes(driver: Path) -> dict[str, set[str]]:
    """pad name -> {group names} from <group>_pins[] = { PAD, ... };"""
    text = driver.read_text(errors="replace")
    pads: dict[str, set[str]] = {}
    for m in re.finditer(
        r"static const unsigned int (\w+)_pins\[\]\s*=\s*\{([^}]*)\}", text
    ):
        group, body = m.group(1), m.group(2)
        for pad in re.findall(r"\b([A-Z][A-Z0-9_]+)\b", body):
            pads.setdefault(pad, set()).add(group)
    return pads


def sunxi_pad_muxes(driver: Path) -> dict[str, set[str]]:
    """pad name (PA0) -> {FUNC_SIGNAL} from SUNXI_PIN(...) blocks."""
    text = driver.read_text(errors="replace")
    pads: dict[str, set[str]] = {}
    blocks = re.split(r"SUNXI_PIN\(SUNXI_PINCTRL_PIN\(", text)[1:]
    for block in blocks:
        head = re.match(r"([A-Z]),\s*(\d+)\)", block)
        if not head:
            continue
        pad = f"P{head.group(1)}{head.group(2)}"
        body = block.split("SUNXI_PIN(")[0]
        funcs: set[str] = set()
        for fm in re.finditer(
            r'SUNXI_FUNCTION(?:_VARIANT)?\(0x[0-9a-fA-F]+,\s*"([^"]+)"\)'
            # the last function of a pin closes SUNXI_PIN too, so allow any
            # run of ) and , before the signal comment
            r"[),]*[ \t]*(?:/\*\s*([^*]*?)\s*\*/)?",
            body,
        ):
            func, sig = fm.group(1), (fm.group(2) or "").strip()
            if func in ("gpio_in", "gpio_out", "io_disabled"):
                continue
            funcs.add(f"{func}_{sig}".upper() if sig else func.upper())
        for im in re.finditer(r"SUNXI_FUNCTION_IRQ_BANK\(0x[0-9a-fA-F]+,\s*(\d+),\s*(\d+)\)", body):
            funcs.add(f"P{head.group(1)}_EINT{im.group(2)}")
        if funcs:
            pads[pad] = funcs
    return pads


def rk_pad_muxes(path: Path) -> dict[str, set[str]]:
    """pad name (GPIO2_D1) -> {function names} from a gpio_extract.py JSON.

    Entry 0 of each ball's mux list is the pad's own GPIO function; the rest
    are the datasheet's Func 2..6.
    """
    import json

    doc = json.loads(path.read_text())
    pads: dict[str, set[str]] = {}
    for ball in doc.get("balls", []):
        m = re.match(r"^(gpio\d_[a-d]\d)", ball.get("reset_function", ""), re.I)
        if not m:
            continue
        funcs = {x["signal_name"].upper() for x in ball.get("mux", [])[1:]}
        if funcs:
            pads[m.group(1).upper()] = funcs
    return pads


def load_authority(soc: str, linux: Path,
                   rk_json: Path | None) -> tuple[dict[str, set[str]] | None, str]:
    if soc in RK_PINMUX:
        paths = [p for p in RK_PINMUX[soc] if p.is_file()]
        if soc == "rk3328" and rk_json is not None and rk_json.is_file():
            paths = [rk_json]
        if not paths:
            return None, (f"{soc}: no TRM pinmux extract "
                          f"(tools/gpio_extract.py --soc {soc} in the claude repo)")
        merged: dict[str, set[str]] = {}
        for path in paths:
            for pad, groups in rk_pad_muxes(path).items():
                merged.setdefault(pad, set()).update(groups)
        return merged, ", ".join(str(p) for p in paths)
    rel = DRIVER.get(soc)
    if rel is None:
        return None, f"{soc}: no per-pin mux authority available"
    path = linux / rel
    if not path.is_file():
        return None, f"{soc}: driver not found ({path})"
    if soc in ("gxl", "g12a"):
        return meson_pad_muxes(path), rel
    return sunxi_pad_muxes(path), rel


# ------------------------------------------------------------------ gpio.map


def load_map(path: Path) -> list[dict]:
    rows = []
    for n, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        f = line.split("\t")
        if len(f) < 9:
            # Dropping it silently would take a rail row out of --rails, the
            # one gate that fails hard; check-lwt reports the same row.
            print(f"WARNING: {path}:{n}: {len(f)} tab-separated field(s), need 9 "
                  f"-- row not checked")
            continue
        rows.append({
            "header": f[0], "pin": f[1], "chip": f[2], "line": f[3],
            # Trailing '*' / '**' are footnote markers on the map's own name
            # column, not part of the pad name, and leaving them attached makes
            # every lookup against the driver miss.
            "name": f[5].rstrip("*"), "pad": f[6], "ref": f[7],
            "desc": f[8].strip(),
        })
    return rows


def desc_tokens(desc: str) -> list[str]:
    return [t for t in re.split(r"[\s/]+", desc) if t and t != "-"]


# --------------------------------------------------------------------- rails
#
# Every check above this line asks what a GPIO pad can be muxed to, so every one
# of them SKIPS the rows whose Chip is a supply or a ground -- and that is
# precisely where the map was wrong for four years. all-h3-cc-h3, all-h3-cc-h5,
# roc-rk3328-cc and roc-rk3328-cc-v2 carried header pin 17 as Chip=GND Name=GND
# Desc=GND while Ref -- the board's own net name -- said VCC3V3-OUT (Tritium) /
# VCC_IO (Renegade): a 3.3V supply published as ground, fixed in 0bff83d0a /
# 6b23dbe. hardware-gpio colours a pin from Chip, so the page told the reader to
# tie a live rail into their ground, which is the dangerous direction of that
# error. It was present in each file's first commit (2022) and survived a
# 3465217 RK3328 TRM audit two days before it was found, because a TRM has
# nothing to say about a row that claims not to be a GPIO at all. The only
# witness is inside the row: Chip and Ref have to describe the same net.
#
# Scope. A rail-ish SUBSTRING is not enough. A GPIO's net name may legitimately
# mention a rail -- roc-rk3399-pc J20.26 carries TCPD_VBUS_BDIS_d -- and a check
# that fired on those would be switched off inside a week, which costs more than
# not having it. A row is in scope only when Chip is itself a rail class, or
# when Ref is WHOLLY a rail name. That is the narrowest rule that still contains
# the defect, because the bad rows satisfied both halves at once.

# A supply name that ends in one of these is a signal ABOUT a rail (an enable, a
# power-good), not the rail: VCC5V_EN is a GPIO. Deliberately no IN/OUT here --
# Tritium's rail is literally named VCC3V3-OUT.
CONTROL_SUFFIX = ("EN", "ON", "OFF", "SEL", "CTL", "CTRL", "DET", "PG",
                  "PWRGD", "PWROK", "OK", "FAULT", "TRIG", "HOLD")
# A name with one of these parts ANYWHERE is an indicator driven from a rail,
# not the rail: the Amlogic CM modules' VDDAO_LED_RED / VDDEE_LED_GREEN are
# open-collector LED outputs.
CONTROL_PART = ("LED",)

# Voltages are read as millivolts, not sorted into three named classes. The
# headers are not only 3.3V/5V/GND: roc-rk3399-pc brings out VCC_1V8 (1.8V) on
# J15.16 and VCCA3V0_CODEC (3.0V) on J20.16, and rounding those to the nearest
# of three would either invent a disagreement or hide a real one. The decimal
# point may be '.' or '_': the Amlogic CC drawings name their always-on rail
# VDDAO_3_3V, which is 3.3V, not 3V.
VOLTAGE = re.compile(
    r"(?<![0-9])(?:(\d+)[._](\d+)\s*V|(\d+)V(\d+)|(\d+)\s*V)(?![0-9A-Za-z])")
GROUND_NAME = re.compile(r"[AD]?GND\d*|VSS[A-Z0-9_]*", re.I)
SUPPLY_NAME = re.compile(r"(?:[AD])?(?:VCC|VDD|VBUS|VBAT|VIN|VPP)[A-Z0-9._+-]*"
                         r"|\d+(?:[.]\d+)?V\d*", re.I)
# A net named for its voltage without a VCC/VDD prefix -- SYS_12V, DC_12V, +3V3,
# P3V3, 5V_OUT -- is a supply too: one '_'/'-' separated part is a voltage.
VOLTAGE_PART = re.compile(r"\+?P?\d+(?:[.]\d+)?V\d*", re.I)
NET_NAME = re.compile(r"[+A-Za-z0-9._-]+")
# Chip classes that are supplies of no fixed voltage, so they constrain only the
# sign: BAT is a battery rail (med-mt88-mx-g5-v04 J2502.30/32 VBAT, a Li-ion
# cell). VIN (J2502.22-28 DC_IN, the module's 4.5-23 V input) already reads as
# a supply through SUPPLY_NAME.
CHIP_RAIL = {"BAT": ("SUPPLY", None)}


def rail_mv(name: str) -> int | None:
    """Millivolts a rail name spells out, or None when it names no voltage."""
    m = VOLTAGE.search(name)
    if not m:
        return None
    if m.group(1):
        return round(float(f"{m.group(1)}.{m.group(2)}") * 1000)
    if m.group(3):
        return round(float(f"{m.group(3)}.{m.group(4)}") * 1000)
    return int(m.group(5)) * 1000


def rail_class(name: str) -> tuple[str, int | None] | None:
    """('GND'|'SUPPLY', millivolts or None) for a whole-field rail name.

    None means "this field does not name a rail", which is the answer for every
    GPIO row and for the non-rail Chip classes (a gpiochip index, ADC, PHY, I2C,
    USB, PCIE, CLK, AUDIO, DAC, CVBS). fullmatch, not search, is the whole point
    of the scope rule above. Chip='12V' IS a rail class and does match, which is
    why roc-rk3399-pc J21.3/J21.5 land in scope: Chip says 12V, Ref says
    SYS_12V, and the sign has to agree even though the net name states no
    voltage of its own.
    """
    n = name.strip()
    if not n or n == "-":
        return None
    if GROUND_NAME.fullmatch(n):
        return "GND", None
    if SUPPLY_NAME.fullmatch(n) or (
            NET_NAME.fullmatch(n)
            and any(VOLTAGE_PART.fullmatch(p) for p in re.split(r"[_-]", n))):
        parts = re.split(r"[._-]", n.upper())
        if parts[-1] in CONTROL_SUFFIX or any(p in CONTROL_PART for p in parts):
            return None
        return "SUPPLY", rail_mv(n)
    return None


def rail_verdict(chip: str, ref: str) -> str | None:
    """Why Chip and Ref cannot both be right, or None when they agree.

    A supply name that states no voltage -- VCC_IO, VCC_SYS -- constrains only
    the SIGN of the row: supply, not ground. roc-rk3399-pc J15.20 is Chip=5V
    Ref=VCC_SYS and VCC_SYS really is 5V there (DC_12V -> TPS563200 -> VCC_SYS);
    roc-rk3328-cc J1.1 is Chip=3.3V Ref=VCC_IO and VCC_IO really is 3.3V. Both
    are correct rows whose two columns merely use different vocabularies, so
    demanding that such a name spell its voltage would enforce a naming
    convention rather than correctness -- and two known-good rows in the report
    is the entire cost of a check nobody trusts. What still has to fire, and
    does, is either of those names against Chip=GND.
    """
    c, r = CHIP_RAIL.get(chip) or rail_class(chip), rail_class(ref)
    if r is None:
        # Chip may still say rail here (Ref '-' or a connector label). Nothing
        # to compare against, so nothing to claim.
        return None
    if c is None:
        return (f"Chip='{chip}' is not a supply or ground class, but Ref="
                f"'{ref}' is wholly a rail name")
    if c[0] != r[0]:
        return (f"Chip='{chip}' is {'ground' if c[0] == 'GND' else 'a supply'}, "
                f"but Ref='{ref}' names "
                f"{'ground' if r[0] == 'GND' else 'a supply'}")
    if c[1] is not None and r[1] is not None and c[1] != r[1]:
        return (f"Chip='{chip}' is {c[1] / 1000:g}V, but Ref='{ref}' names "
                f"{r[1] / 1000:g}V")
    return None


def check_rails(board: Path) -> tuple[int, int]:
    """(contradictions, rows in scope) from Chip vs Ref, row by row.

    Needs no kernel tree and no datasheet -- it is an internal consistency check
    on the file, which is why it runs even for the SoCs reported UNAUDITED above
    and why it is cheap enough for `make check`.

    The second number is reported for the same reason coverage() exists: "0
    contradictions" is only as strong as the number of rows that were in scope
    at all, and a scope rule tightened until nothing matches would otherwise
    read exactly like a clean board.
    """
    gmap = board / "gpio.map"
    if not gmap.is_file():
        return 0, 0
    bad = scope = 0
    for row in load_map(gmap):
        if rail_class(row["chip"]) is None and rail_class(row["ref"]) is None:
            continue
        scope += 1
        why = rail_verdict(row["chip"], row["ref"])
        if why is None:
            continue
        bad += 1
        print(f"MISMATCH: {board.name} {row['header']}.{row['pin']}: {why} -- "
              f"the two columns describe different nets and hardware-gpio "
              f"colours the pin from Chip [Name: {row['name']}]")
    return bad, scope


# --------------------------------------------------------------------- balls


def rk_pad_balls(path: Path) -> dict[str, str]:
    """pad name (GPIO2_D1) -> BGA ball (R17) from a gpio_extract.py JSON.

    The TRM IOMUX tables carry no balls; gpio_extract.py joins them in from the
    datasheet's Pin Number Order table. A pad with no ball is left out, so an
    extract that predates the join yields {} and the check reports UNAUDITED
    instead of a clean run.
    """
    import json

    pads = {}
    for ball in json.loads(path.read_text()).get("balls", []):
        m = re.match(r"^(gpio\d_[a-d]\d)", ball.get("reset_function", ""), re.I)
        if m and ball.get("ball_location"):
            pads[m.group(1).upper()] = ball["ball_location"]
    return pads


def electrical_pad_balls(path: Path) -> dict[str, str]:
    """pad name (GPIOX_8, PA0) -> ball from a gpio_electrical.json.

    The Amlogic (gpio_extract_aml_ds.py) and Allwinner (gpio_extract.py
    SUNXI_TEXT) extracts read each pad's ball from the vendor's own pin table.
    """
    import json

    return {p["ball_name"]: p["ball_location"]
            for p in json.loads(path.read_text()).get("pads", [])
            if p.get("ball_location")}


def ball_mismatches(rows: list[dict],
                    pad_ball: dict[str, str]) -> tuple[list[str], int, list[str]]:
    """(contradictions, rows compared, GPIO rows the authority has no ball for).

    Pad is the one gpio.map column the kernel cannot check -- pinctrl knows pad
    names and offsets, never package balls -- so the datasheet is the only
    authority it has. Any row whose Name the authority knows is compared (that
    includes dedicated pads such as TEST_N); a GPIO row -- numeric Chip -- whose
    Name it does not know is counted, never passed.
    """
    bad, compared, unknown = [], 0, []
    for row in rows:
        if row["chip"] in POWER:
            continue
        want = pad_ball.get(row["name"])
        if want is None:
            if row["chip"].isdigit():
                unknown.append(f"{row['header']}.{row['pin']}:{row['name']}")
            continue
        compared += 1
        if row["pad"] != want:
            bad.append(f"{row['header']}.{row['pin']} {row['name']}: Pad "
                       f"'{row['pad']}', datasheet ball '{want}'")
    return bad, compared, unknown


def check_balls(board: Path) -> tuple[int, int, int]:
    """(contradictions, rows compared, unaudited) for one board's Pad column.

    Every board with a map is audited or reported UNAUDITED -- a family with no
    ball authority must not read as a clean run.
    """
    soc = SOC_OF_BOARD.get(board.name)
    pad_ball: dict[str, str] = {}
    if soc in RK_PINMUX:
        # The datasheet extract too: RK3399's TRM IOMUX tables omit pads that
        # carry no alternate function (GPIO4_D2/D3, GPIO0_B2), which a board
        # can still route to a header. Both take balls from the same table.
        for path in RK_PINMUX[soc] + [RK_PINMUX[soc][0].with_name(
                "gpio_pinmux_datasheet.json")]:
            if path.is_file():
                pad_ball.update(rk_pad_balls(path))
    elif board.name in DATASHEET_JSON:
        # Amlogic + Allwinner: the electrical extract beside the mux extract
        # carries the balls. Keyed by board for the same reason DATASHEET_JSON
        # is: S905X and S805X share a driver but not a package.
        path = DATASHEET_JSON[board.name].with_name("gpio_electrical.json")
        if path.is_file():
            pad_ball = electrical_pad_balls(path)
    if not pad_ball:
        print(f"UNAUDITED: {board.name}: Pad -- no extract for "
              f"{soc or 'this board'} carries balls")
        return 0, 0, 1
    bad, compared, unknown = ball_mismatches(load_map(board / "gpio.map"),
                                             pad_ball)
    for b in bad:
        print(f"MISMATCH: {board.name} {b}")
    if unknown:
        print(f"NOTE: {board.name}: no datasheet ball for {' '.join(unknown)}")
    if not compared:
        print(f"UNAUDITED: {board.name}: Pad -- the extract matched no row")
        return len(bad), 0, 1
    return len(bad), compared, 0


BALL_ROWS = [  # roc-rk3328-cc J1, verbatim Name/Pad
    {"header": "J1", "pin": "7", "chip": "1", "name": "GPIO1_D4", "pad": "V14"},
    {"header": "J1", "pin": "8", "chip": "2", "name": "GPIO2_D1", "pad": "R17"},
    {"header": "J1", "pin": "6", "chip": "GND", "name": "GND", "pad": ""},
]
BALL_AUTH = {"GPIO1_D4": "V14", "GPIO2_D1": "R17"}
BALL_TEST = [
    # (description, authority, rows, want (contradictions, compared, unknown))
    ("clean map agrees", BALL_AUTH, BALL_ROWS, (0, 2, 0)),
    ("wrong ball fires", BALL_AUTH,
     [dict(BALL_ROWS[0], pad="V15")] + BALL_ROWS[1:], (1, 2, 0)),
    ("swapped pads fire twice", BALL_AUTH,
     [dict(BALL_ROWS[0], pad="R17"), dict(BALL_ROWS[1], pad="V14")], (2, 2, 0)),
    ("pad unknown to authority is counted, not passed",
     {"GPIO1_D4": "V14"}, BALL_ROWS, (0, 1, 1)),
    ("empty authority compares nothing", {}, BALL_ROWS, (0, 0, 2)),
    # Allwinner names pads P<bank><n>; all-h3-cc-h3 7J1.16 once carried PG7's
    # ball D3 on PG9 -- the defect that motivated the identity check
    ("sunxi pad name, wrong ball fires", {"PG9": "D4", "PG7": "D3"},
     [{"header": "7J1", "pin": "16", "chip": "1", "name": "PG9", "pad": "D3"}],
     (1, 1, 0)),
    # a dedicated (non-GPIO) pad the authority knows is compared, not skipped
    ("dedicated pad compared", {"TEST_N": "B12"},
     [{"header": "7J1", "pin": "15", "chip": "TEST", "name": "TEST_N",
       "pad": "D12"}], (1, 1, 0)),
]


# Kept beside the rule it exercises, not in test/, because test/ holds
# board-attached scripts (spi bench, gpio pattern) that cannot run on a build
# host. Every no-fire case below is a real row from a real map: the check is
# only worth having if a clean run means something.
SELF_TEST = [
    # (Chip, Ref, must the check fire?)
    ("GND", "VCC3V3-OUT", True),            # all-h3-cc-h3/-h5 7J1.17, pre-fix
    ("GND", "VCC_IO", True),                # roc-rk3328-cc(-v2) J1.17, pre-fix
    ("GND", "VCC_SYS", True),               # same shape, voltage unstated
    ("3.3V", "GND", True),                  # the mirror error
    ("3.3V", "VCC5V", True),                # both supplies, wrong voltage
    ("5V", "VCC3V3_SYS", True),
    ("2", "GND", True),                     # a rail row given a gpiochip
    ("GND", "GND", False),
    ("3.3V", "VCC3.3V", False),             # aml-* 7J1.1 / 7J1.17
    ("3.3V", "VCC_IO", False),              # roc-rk3328-cc J1.1
    ("5V", "VCC_SYS", False),               # roc-rk3399-pc J15.20, rk3328 J1.2
    ("5V", "VCC5V", False),                 # all-h3-cc / aml-* 7J1.2
    ("1.8V", "VCC_1V8", False),             # roc-rk3399-pc J15.16
    ("3.0V", "VCCA3V0_CODEC", False),       # roc-rk3399-pc J20.16
    ("3.3V", "VCC3V3_SYS", False),          # roc-rk3399-pc J15.18
    ("3.3V", "VDDIO_AO3.3V", False),        # aml-s905x-cc 2J3.8
    ("3.3V", "VDDAO_3_3V", False),          # aml-a311d-cc / aml-s905d3-cc 7J1.1
    ("5V", "VDDAO_3_3V", True),             # same net, wrong voltage
    ("12V", "DC_12V", False),               # roc-rk3399-pc J6.3, jack-side 12V
    ("12V", "SYS_12V", False),              # roc-rk3399-pc J21.3
    ("GND", "SYS_12V", True),               # same row published as ground
    ("GND", "DC_12V", True),
    ("GND", "+3V3", True),
    ("3.3V", "P3V3", False),
    ("5V", "5V_OUT", False),
    ("3.3V", "SYS_12V", True),              # both supplies, wrong voltage
    ("0", "SDIO_1V8_EN", False),            # an enable signal, not a rail
    ("POE", "POE1", False),                 # roc-rk3399-pc J1.1, magnetics tap
    ("0", "GPIO0_B4(V1.1A)/EDP_TP(V1.2A)", False),   # roc-rk3399-pc J20.26
    ("2", "I2C2_SCL", False),
    ("0", "WIFI_REG_ON_H", False),
    ("ADC", "ADC1", False),
    ("PHY", "PWREN", False),
    ("AUDIO", "MIC_IN1P", False),
    ("CLK", "RTC_CLKO_WIFI", False),
    ("0", "VCC5V_EN", False),               # names a rail, IS an enable signal
    ("CTRL", "VDDAO_LED_RED", False),       # aml-a311d-cm J1.95, an LED output
    ("CTRL", "VDDEE_LED_GREEN", False),     # aml-a311d-cm J1.21
    ("GND", "VDDAO_LED_RED", False),        # not a rail, so no sign to check
    ("GND", "-", False),
    ("BAT", "VBAT", False),                 # med-mt88-mx-g5-v04 J2502.30, battery
    ("BAT", "GND", True),                   # a battery row on a ground net
    ("VIN", "DC_IN", False),                # J2502.22: DC_IN names no voltage
    ("VIN", "GND", True),
]


def self_test() -> int:
    fails = 0
    for chip, ref, want in SELF_TEST:
        got = rail_verdict(chip, ref)
        if bool(got) != want:
            fails += 1
            print(f"SELFTEST FAIL: Chip={chip!r} Ref={ref!r}: expected "
                  f"{'a mismatch' if want else 'no mismatch'}, got {got!r}")
    print(f"check-pinmux --self-test: {len(SELF_TEST) - fails}/{len(SELF_TEST)} "
          f"rail cases pass")
    bfails = 0
    for what, auth, rows, want in BALL_TEST:
        bad, compared, unknown = ball_mismatches(rows, auth)
        got = (len(bad), compared, len(unknown))
        if got != want:
            bfails += 1
            print(f"SELFTEST FAIL: ball case '{what}': expected {want}, got {got}")
    print(f"check-pinmux --self-test: {len(BALL_TEST) - bfails}/{len(BALL_TEST)} "
          f"ball cases pass")
    mfails = 0
    for a, b, want in MATCH_TEST:
        got = match_score(a, b) > 0
        if got != want:
            mfails += 1
            print(f"SELFTEST FAIL: match {a!r} vs {b!r}: expected "
                  f"{'a match' if want else 'no match'}, got score {match_score(a, b)}")
    print(f"check-pinmux --self-test: {len(MATCH_TEST) - mfails}/{len(MATCH_TEST)} "
          f"match cases pass")
    return 1 if fails or bfails or mfails else 0


# (driver/datasheet name, map Desc token, must they match?) -- real pairs from
# the GXL/G12A/RK3399 maps, plus the wrong-instance defects that used to pass.
MATCH_TEST = [
    ("uart_tx_a", "UART_TX_A", True),
    ("uart_tx_a", "UART_TX_B", False),        # another UART instance
    ("uart_tx_ao_b", "UART_TX_AO_A", False),
    ("pwm_e", "PWM_F", False),
    ("tdm_b_dout1", "TDMA_D1", False),
    ("tdm_b_dout1", "TDMB_D1", True),         # glued instance, lane number
    ("tdm_c_dout2_a", "TDMC_D2", True),       # bank suffix _a is not a mismatch
    ("pwm_f_a", "PWM_F", True),
    ("pdm_din0_a", "PDM_DIN0", True),
    ("i2c_sck_d", "I2C_SCK_D", True),
    ("spi0_clk_x", "SPI_A_SCLK", True),       # one side names no instance
    ("uart_c_rts", "UART_EE_C_RTS", True),
    ("SDIO_DATA0", "SDIO0_D0", True),         # DATA is not DAT + instance A
    ("emmc_nand_d0", "EMMC_D0", True),        # EMMC is not EMM + instance C
]


# --------------------------------------------------------------------- check


def check_board(board: Path, linux: Path, rk_json: Path | None,
                verbose: bool) -> tuple[int, int, int, int]:
    gmap = board / "gpio.map"
    if not gmap.is_file():
        return 0, 0, 0, 0
    soc = SOC_OF_BOARD.get(board.name)
    if soc is None:
        # Returning quietly here made a whole board invisible: roc-rk3399-pc
        # exposes 55 IO with 52 Desc entries and no SoC mapping, so every run
        # reported it as neither clean nor unaudited -- it simply was not
        # there. An unmapped board is unaudited, and says so.
        print(f"UNAUDITED: {board.name}: no SoC mapping "
              f"(add to SOC_OF_BOARD + DRIVER or DATASHEET_JSON)")
        return 0, 0, 0, 1
    pads, src = load_authority(soc, linux, rk_json)
    if pads is None:
        print(f"UNAUDITED: {board.name}: {src}")
        return 0, 0, 0, 1

    ds_known, _ = load_datasheet(board)
    ds_known = ds_known or {}
    missing = extra = bare = 0
    for row in load_map(gmap):
        if row["chip"] in POWER or row["name"] in POWER:
            continue
        known = pads.get(row["name"])
        listed = desc_tokens(row["desc"])
        if known is None:
            # The driver gives this pad no alternate function at all. Skipping
            # the row here is what let net names (BT_EN, BT_WAKE_HOST) sit in
            # the mux column unnoticed, so report instead: whatever is in Desc
            # is either a datasheet function mainline lacks, or not a function.
            # ...unless the datasheet names it a mux on this pad, which settles
            # the question the NOTE was asking the reader to go settle.
            ds = ds_known.get(row["name"], set())
            for tok in listed:
                if any(same_function(group, tok) for group in ds):
                    continue
                bare += 1
                print(f"NOTE: {board.name} {row['header']}.{row['pin']} "
                      f"{row['name']}: '{tok}' listed on a pad the {soc} "
                      f"driver treats as GPIO-only -- confirm against the "
                      f"datasheet that it is a mux and not a net name")
            continue
        accounted = covered(known, listed)
        for group in sorted(known):
            if group not in accounted:
                missing += 1
                print(f"WARNING: {board.name} {row['header']}.{row['pin']} "
                      f"{row['name']}: Desc omits '{group}' "
                      f"[Desc: {row['desc']}]")
        # A Desc token has to be unknown to BOTH authorities before it is
        # unmatched. Checking it against the driver alone called 117 tokens
        # unmatched that the vendor's own table names -- the driver models a
        # subset of the silicon, which is the whole reason the datasheet
        # extracts exist.
        #
        # And the count itself used to be computed only under --verbose, so the
        # headline read '0 unmatched Desc token(s)' on every default run no
        # matter what was in the maps. Verbosity decides what is PRINTED; it
        # must never decide what is COUNTED.
        for tok in listed:
            if any(same_function(group, tok)
                   for group in known | ds_known.get(row["name"], set())):
                continue
            extra += 1
            if verbose:
                print(f"NOTE: {board.name} {row['header']}.{row['pin']} "
                      f"{row['name']}: '{tok}' is in neither the {soc} driver "
                      f"nor the datasheet extract (board-level name, or "
                      f"misspelt)")

    missing += check_datasheet(board, linux, verbose)
    return missing, extra, bare, 0


def load_datasheet(board: Path) -> tuple[dict[str, set[str]] | None, str]:
    """pad -> {function names} from the vendor's own multiplexing tables."""
    path = DATASHEET_JSON.get(board.name)
    if path is None:
        return None, "no datasheet extract mapped for this board"
    if not path.is_file():
        return None, f"{path} not present"
    import json
    data = json.loads(path.read_text())
    return {p: set(f) for p, f in data.get("pads", {}).items()}, str(path)


def check_datasheet(board: Path, linux: Path, verbose: bool) -> int:
    """Report functions the DATASHEET gives a pad that Desc does not list.

    Separate from the driver check because the two authorities disagree in both
    directions: mainline has TSIN_B_CLK on GPIOH_6 where the datasheet shows
    only JTAG_TCK and I2S_AM_CLK, and the datasheet has I2C_SLAVE_SCK_AO where
    Desc had nothing. A pad is only fully described when both are satisfied.
    """
    pads, src = load_datasheet(board)
    if pads is None:
        if verbose:
            print(f"NOTE: {board.name}: datasheet check skipped -- {src}")
        return 0

    # Which pad does the DRIVER put each function on? An extraction can slip a
    # row, and a shifted row is invisible to name verification because the name
    # itself is real -- TSIN_B_DIN0 read against GPIOX_11 when it belongs to
    # GPIOX_10. If the driver places a function on some other pad and not this
    # one, hold the row back rather than inviting a wrong function into the map.
    # Not always an extraction error: H5's PA6 PCM0_MCLK is in the datasheet and
    # absent from the driver, which is a real disagreement, so this reports
    # rather than decides.
    soc = SOC_OF_BOARD.get(board.name)
    driver_pads, _ = load_authority(soc, linux, None) if soc else (None, "")
    def driver_owners(name: str) -> set[str]:
        """Pads the driver puts this function on, matched by vocabulary."""
        return {pad for pad, groups in (driver_pads or {}).items()
                if any(same_function(g, name) for g in groups)}

    missing = 0
    for row in load_map(board / "gpio.map"):
        if row["chip"] in POWER or row["name"] in POWER:
            continue
        known = pads.get(row["name"])
        if not known:
            continue
        listed = desc_tokens(row["desc"])
        for group in sorted(known - covered(known, listed)):
            owners = driver_owners(group)
            if owners and row["name"] not in owners:
                why = CONFIRMED_DISAGREEMENT.get((soc, row["name"], group))
                if why:
                    print(f"CONFIRMED: {board.name} "
                          f"{row['header']}.{row['pin']} {row['name']}: "
                          f"'{group}' is a real datasheet/driver "
                          f"disagreement, not a shifted row -- {why}")
                    continue
                print(f"SUSPECT: {board.name} {row['header']}.{row['pin']} "
                      f"{row['name']}: datasheet extract claims '{group}', but "
                      f"the driver puts it on {sorted(owners)} -- either a "
                      f"shifted row in the extraction, or a real "
                      f"datasheet/driver disagreement; confirm before adding")
                continue
            missing += 1
            print(f"WARNING: {board.name} {row['header']}.{row['pin']} "
                  f"{row['name']}: Desc omits '{group}' (datasheet) "
                  f"[Desc: {row['desc']}]")
    return missing


def coverage(linux: Path, rk_json: Path | None) -> int:
    """Per board: how much of the exposed IO an authority actually knows.

    "0 omissions" is only as strong as the number of pads that could be looked
    up at all. A pad absent from both authorities is skipped, so without this
    table a clean run is indistinguishable from an empty one.
    """
    print(f"{'board':<20} {'IO':>4} {'driver':>7} {'datasheet':>10} "
          f"{'neither':>8}   pads with no authority")
    print("-" * 96)
    worst = 0
    for board in sorted(p for p in LC.iterdir() if p.is_dir()):
        gmap = board / "gpio.map"
        if not gmap.is_file():
            continue
        soc = SOC_OF_BOARD.get(board.name)
        drv = load_authority(soc, linux, rk_json)[0] if soc else None
        ds = load_datasheet(board)[0]
        io = ndrv = nds = 0
        orphans = []
        for row in load_map(gmap):
            if row["chip"] in POWER or row["name"] in POWER:
                continue
            io += 1
            a = bool(drv and drv.get(row["name"]))
            b = bool(ds and ds.get(row["name"]))
            ndrv += a
            nds += b
            if not a and not b:
                orphans.append(f"{row['header']}.{row['pin']}:{row['name']}")
        worst += len(orphans)
        print(f"{board.name:<20} {io:>4} {ndrv:>7} {nds:>10} {len(orphans):>8}   "
              f"{' '.join(orphans[:5])}{' …' if len(orphans) > 5 else ''}")
    print("-" * 96)
    print(f"{worst} exposed pad(s) across all boards have no authority at all")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--board", help="single board directory name")
    ap.add_argument("--linux", help="kernel source tree (pinctrl drivers)")
    ap.add_argument("--rk-pinmux",
                    help="RK3328 gpio_pinmux.json from tools/gpio_extract.py")
    ap.add_argument("--verbose", action="store_true",
                    help="also report Desc tokens with no driver group")
    ap.add_argument("--strict", action="store_true",
                    help="exit 1 when Desc omits a function")
    ap.add_argument("--coverage", action="store_true",
                    help="report how much exposed IO each authority knows, "
                         "instead of checking Desc")
    ap.add_argument("--rails", action="store_true",
                    help="only the checks that need no kernel tree: Chip (rail "
                         "class) against Ref (net name) on supply/ground rows, "
                         "and Pad against the datasheet ball")
    ap.add_argument("--self-test", action="store_true",
                    help="run the rail cross-check against its case table")
    args = ap.parse_args()

    if args.self_test:
        return self_test()

    boards = [b for b in ([LC / args.board] if args.board
                          else sorted(p for p in LC.iterdir() if p.is_dir()))
              if (b / "gpio.map").is_file()]
    if not boards:
        # An empty population is not a clean one: "0 contradictions across 0
        # boards" is what a misspelled --board would otherwise print.
        print(f"ERROR: no gpio.map for {args.board or 'any board'}")
        return 2

    # Run BEFORE the kernel-tree gate, on purpose. The rail check reads nothing
    # but the map, so a host with no kernel source still gets it, and so does a
    # SoC the mux check reports UNAUDITED -- the four boards that carried the
    # pin-17 defect include two whose SoC has no per-pin mux authority at all.
    # Its exit code is also not behind --strict: a row whose own two columns
    # contradict each other is a defect, not the candidate list the mux
    # warnings are.
    rails = 0
    if not args.coverage:
        counted = [check_rails(b) for b in boards]
        rails = sum(c[0] for c in counted)
        print(f"check-pinmux: {rails} rail contradiction(s) (Chip vs Ref) in "
              f"{sum(c[1] for c in counted)} supply/ground row(s) across "
              f"{len(boards)} board(s)")
    # Same footing as the rails: needs no kernel tree, and a Pad that names
    # another pad's ball is a defect, not a candidate, so it is not behind
    # --strict either.
    balls = 0
    if not args.coverage:
        counted = [check_balls(b) for b in boards]
        balls = sum(c[0] for c in counted)
        print(f"check-pinmux: {balls} Pad/ball contradiction(s) in "
              f"{sum(c[1] for c in counted)} GPIO row(s) compared against a "
              f"datasheet ball; {sum(c[2] for c in counted)} board(s) with no "
              f"ball authority")
    rails += balls
    if args.rails:
        return 1 if rails else 0

    if args.linux:
        linux = Path(args.linux)
    else:
        linux = next((p for p in DEFAULT_LINUX if (p / "drivers").is_dir()), None)
    if linux is None or not (linux / "drivers").is_dir():
        print("SKIP: no kernel tree found (--linux PATH); pinmux check not run")
        return 1 if rails else 0

    rk_json = (Path(args.rk_pinmux) if args.rk_pinmux
               else next((p for p in DEFAULT_RK_PINMUX if p.is_file()), None))

    if args.coverage:
        return coverage(linux, rk_json)

    missing = extra = bare = unaudited = 0
    for board in boards:
        m, e, b, u = check_board(board, linux, rk_json, args.verbose)
        missing += m
        extra += e
        bare += b
        unaudited += u

    print(f"check-pinmux: {missing} omitted function(s), {extra} unmatched Desc "
          f"token(s), {bare} token(s) on GPIO-only pads, {unaudited} unaudited "
          f"SoC(s) [authority: {linux}]")
    return 1 if (rails or (args.strict and missing)) else 0


if __name__ == "__main__":
    sys.exit(main())
