#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Da Xue <da@libre.computer>
"""Check every overlay's device compatible strings against a Linux kernel tree.

Every other LWT checker validates DT syntax, pins, and stacking, but an overlay
can pass all of them and still silently fail to probe if its device compatible
has no matching driver (or its driver is not enabled in the shipped kernel).

Scans every non-symlink .dts under libre-computer/*/dt/, extracts device-node
compatible strings (excluding the root board compatible), and checks them
against of_device_id tables in <linux>/drivers and <linux>/sound (plus I2C/SPI
id_table fallbacks for vendor,part tokens). When --config is given, also checks
whether the matched driver's Makefile CONFIG_* symbol is enabled (=y or =m).

    scripts/check-drivers.py [--board B] [--linux PATH] [--config .config] [--strict]
    scripts/check-drivers.py --self-test
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_LINUX = [
    Path.home() / "git/linux-worktree/lc74-port",
    Path.home() / "git/libretech-builder/linux",
]

# Framework / non-driver compatibles handled by OF core or clock/regulator core
BUILTIN_COMPATS = {
    "fixed-clock",
    "regulator-fixed",
    "simple-audio-card",
    "simple-audio-amplifier",
    "linux,spidev",
    "gpio-leds",
    "gpio-keys",
    "gpio-keys-polled",
    "pwm-fan",
    "w1-gpio",
    "pps-gpio",
    "spi-gpio",
    "i2c-gpio",
    "rotary-encoder",
}

_COMMENT_RE = re.compile(r"/\*.*?\*/|//[^\n]*", re.S)
_COMPAT_PROP_RE = re.compile(r"\bcompatible\s*=\s*([^;]+);")
_STR_RE = re.compile(r'"([^"]+)"')
_OF_COMPAT_RE = re.compile(r'\.compatible\s*=\s*"([^"]+)"')
_FBTFT_COMPAT_RE = re.compile(r'FBTFT_REGISTER_DRIVER\s*\([^,]+,\s*"([^"]+)"')
_ID_ENTRY_RE = re.compile(r'\{\s*"([a-zA-Z0-9._-]+)"\s*,')
_MK_OBJ_RE = re.compile(r"obj-\$\((CONFIG_[A-Z0-9_]+)\)\s*\+?=\s*(.+)")
_MK_MOD_RE = re.compile(r"^([a-zA-Z0-9_-]+)-(?:y|objs)\s*\+?=\s*(.+)")


def extract_overlay_compats(dts_text: str) -> list[list[str]]:
    """Return list of compatible-string lists for non-root nodes in a .dts."""
    clean = _COMMENT_RE.sub("", dts_text)
    groups: list[list[str]] = []
    # Track brace depth; root node is depth 1, fragments are depth 2,
    # __overlay__ is depth 3, devices/targets are depth >= 3.
    # The first compatible at depth 1 is the board root compatible -> skip it.
    depth = 0
    i = 0
    n = len(clean)
    while i < n:
        ch = clean[i]
        if ch == "{":
            depth += 1
            i += 1
        elif ch == "}":
            depth = max(0, depth - 1)
            i += 1
        elif depth >= 2 and clean.startswith("compatible", i):
            m = _COMPAT_PROP_RE.match(clean, i)
            if m and (i == 0 or not (clean[i - 1].isalnum() or clean[i - 1] in "_-")):
                strs = _STR_RE.findall(m.group(1))
                if strs:
                    groups.append(strs)
                i = m.end()
                continue
            i += 1
        else:
            i += 1
    return groups


def index_kernel_drivers(linux: Path) -> tuple[dict[str, set[Path]], dict[str, set[Path]]]:
    """Index .compatible strings and legacy id_table names across drivers/ and sound/."""
    of_map: dict[str, set[Path]] = {}
    id_map: dict[str, set[Path]] = {}
    for top in ("drivers", "sound"):
        base = linux / top
        if not base.is_dir():
            continue
        for cfile in base.rglob("*.c"):
            try:
                text = cfile.read_text(errors="ignore")
            except OSError:
                continue
            if ".compatible" in text:
                for m in _OF_COMPAT_RE.finditer(text):
                    of_map.setdefault(m.group(1), set()).add(cfile)
            if "FBTFT_REGISTER_DRIVER" in text:
                for m in _FBTFT_COMPAT_RE.finditer(text):
                    of_map.setdefault(m.group(1), set()).add(cfile)
            if "i2c_device_id" in text or "spi_device_id" in text:
                for m in _ID_ENTRY_RE.finditer(text):
                    id_map.setdefault(m.group(1), set()).add(cfile)
    return of_map, id_map


def kconfig_for_source(cfile: Path) -> set[str]:
    """Find CONFIG_* symbols in cfile's sibling Makefile that build cfile.stem.o."""
    mk = cfile.parent / "Makefile"
    if not mk.is_file():
        return set()
    obj_name = f"{cfile.stem}.o"
    # Join backslash-continued lines
    raw = re.sub(r"\\\n", " ", mk.read_text(errors="ignore"))
    mod_to_objs: dict[str, set[str]] = {}
    cfg_to_objs: list[tuple[str, set[str]]] = []
    for line in raw.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        m = _MK_OBJ_RE.match(line)
        if m:
            cfg_to_objs.append((m.group(1), set(m.group(2).split())))
            continue
        m2 = _MK_MOD_RE.match(line)
        if m2:
            mod_to_objs.setdefault(f"{m2.group(1)}.o", set()).update(m2.group(2).split())
    target_objs = {obj_name}
    for mod, parts in mod_to_objs.items():
        if obj_name in parts:
            target_objs.add(mod)
    syms: set[str] = set()
    for cfg, objs in cfg_to_objs:
        if objs & target_objs:
            syms.add(cfg)
    return syms


def load_kconfig_enabled(config_path: Path) -> set[str]:
    enabled: set[str] = set()
    for line in config_path.read_text(errors="ignore").splitlines():
        if line.startswith("CONFIG_") and ("=y" in line or "=m" in line):
            enabled.add(line.split("=", 1)[0])
    return enabled


def check_compat_group(
    compats: list[str],
    of_map: dict[str, set[Path]],
    id_map: dict[str, set[Path]],
    enabled_cfgs: set[str] | None,
) -> tuple[str, str]:
    """Evaluate one node's compatible list. Returns (status, detail).
    status in {'ok', 'unbound', 'disabled'}."""
    matched_files: set[Path] = set()
    for c in compats:
        if c in BUILTIN_COMPATS:
            return "ok", f"builtin:{c}"
        if c in of_map:
            matched_files |= of_map[c]
        elif "," in c and c.split(",", 1)[1] in id_map:
            matched_files |= id_map[c.split(",", 1)[1]]
    if not matched_files:
        return "unbound", f"no driver matches {compats}"
    if enabled_cfgs is not None:
        all_cfgs: set[str] = set()
        for f in matched_files:
            all_cfgs |= kconfig_for_source(f)
        if all_cfgs and not (all_cfgs & enabled_cfgs):
            return "disabled", f"{compats[0]} matched {sorted(all_cfgs)}, none enabled in config"
    return "ok", str(next(iter(sorted(matched_files))))


def self_test() -> int:
    sample_dts = """
    /dts-v1/;
    /plugin/;
    / {
        compatible = "libre-computer,test", "amlogic,gxl";
        fragment@0 {
            target = <&spicc>;
            __overlay__ {
                dev@0 {
                    compatible = "microchip,mcp2515";
                };
                bad@1 {
                    compatible = "bogus,nonexistent-chip";
                };
            };
        };
    };
    """
    groups = extract_overlay_compats(sample_dts)
    fake_of = {"microchip,mcp2515": {Path("/fake/mcp251x.c")}}
    cases = [
        ("extracts device compats and skips root compatible",
         groups, [["microchip,mcp2515"], ["bogus,nonexistent-chip"]]),
        ("known of_device_id passes",
         check_compat_group(["microchip,mcp2515"], fake_of, {}, None)[0], "ok"),
        ("unknown compatible fails as unbound",
         check_compat_group(["bogus,nonexistent-chip"], fake_of, {}, None)[0], "unbound"),
        ("builtin compatible passes",
         check_compat_group(["w1-gpio"], {}, {}, None)[0], "ok"),
        ("i2c/spi id_table fallback matches vendor,part",
         check_compat_group(["maxim,ds3231"], {}, {"ds3231": {Path("/fake/rtc-ds1307.c")}}, None)[0], "ok"),
    ]
    fails = 0
    for what, got, want in cases:
        if got != want:
            fails += 1
            print(f"SELFTEST FAIL: {what}: expected {want!r}, got {got!r}")
    print(f"check-drivers --self-test: {len(cases) - fails}/{len(cases)} cases pass")
    return 1 if fails else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--board", help="check one board slug")
    ap.add_argument("--linux", help="Linux kernel tree path")
    ap.add_argument("--config", help="optional kernel .config to check CONFIG_* enabled")
    ap.add_argument("--strict", action="store_true", help="exit 1 on any unbound/disabled finding")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        return self_test()

    linux = Path(a.linux) if a.linux else next(
        (p for p in DEFAULT_LINUX if (p / "drivers").is_dir()), None)
    if linux is None:
        print("SKIP: no kernel tree (--linux); driver tables unavailable")
        return 0

    enabled_cfgs = load_kconfig_enabled(Path(a.config)) if a.config else None
    of_map, id_map = index_kernel_drivers(linux)

    lc_dir = ROOT / "libre-computer"
    boards = [lc_dir / a.board] if a.board else sorted(p for p in lc_dir.iterdir() if p.is_dir())
    checked_overlays = 0
    checked_nodes = 0
    unbound = 0
    disabled = 0

    for b in boards:
        dt_dir = b / "dt"
        if not dt_dir.is_dir() or dt_dir.is_symlink():
            continue
        for dts in sorted(dt_dir.glob("*.dts")):
            if dts.is_symlink() or dts.name.endswith(".pre.dts"):
                continue
            checked_overlays += 1
            for compats in extract_overlay_compats(dts.read_text(errors="ignore")):
                checked_nodes += 1
                st, detail = check_compat_group(compats, of_map, id_map, enabled_cfgs)
                if st == "unbound":
                    unbound += 1
                    print(f"UNBOUND: {b.name}/{dts.stem}: {detail}")
                elif st == "disabled":
                    disabled += 1
                    print(f"DISABLED: {b.name}/{dts.stem}: {detail}")

    print(f"check-drivers: {checked_overlays} overlays, {checked_nodes} device nodes; "
          f"{unbound} unbound, {disabled} disabled [linux: {linux}]")
    if a.strict and (unbound or disabled):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
