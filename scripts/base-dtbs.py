#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (C) 2026 Da Xue <da@libre.computer>
"""Compile every board's base DTB (dt.config DT_OVERRIDE) from a kernel tree.

The overlay checks apply overlays to real base DTBs. This makes them with cpp
and dtc alone -- no kernel configuration or build -- into build/base-dtb/,
where check-fdtoverlay, check-overlay-pins, check-stacking and check-ldto look
first after LWT_DTB_DIR. Exit 1 if a board's DTB could not be made.
"""
from __future__ import annotations

import argparse
import importlib.util
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
_spec = importlib.util.spec_from_file_location("cop", ROOT / "scripts/check-overlay-pins.py")
cop = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cop)


def build(linux: Path, out: Path, rel: str) -> str | None:
    stem = Path(rel).stem
    src = next((p for a in ("arm64", "arm")
                for p in sorted((linux / "arch" / a / "boot/dts").rglob(stem + ".dts"))), None)
    if src is None:
        return "no source in this kernel tree"
    dst = out / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    pre = dst.with_suffix(".pre.dts")
    for cmd in (["cpp", "-nostdinc", "-undef", "-D__DTS__", "-x", "assembler-with-cpp",
                 "-I", str(linux / "scripts/dtc/include-prefixes"), "-I", str(src.parent), str(src), str(pre)],
                ["dtc", "-@", "-qq", "-I", "dts", "-O", "dtb", "-i", str(src.parent), "-o", str(dst), str(pre)]):
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode:
            dst.unlink(missing_ok=True)
            pre.unlink(missing_ok=True)
            return f"{cmd[0]}: {r.stderr.strip()[-300:]}"
    pre.unlink()
    return None


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--linux", type=Path, help="kernel source tree")
    ap.add_argument("-o", "--output", type=Path, default=ROOT / "build/base-dtb")
    a = ap.parse_args()
    linux = a.linux or next((p for p in cop.pinmux.DEFAULT_LINUX if (p / "drivers").is_dir()), None)
    if linux is None:
        print("base-dtbs: no kernel tree (--linux)", file=sys.stderr)
        return 1
    want = sorted({r for c in (ROOT / "libre-computer").glob("*/dt.config")
                   if (r := cop.fdt.parse_dt_config(c))})
    with ThreadPoolExecutor(os.cpu_count() or 1) as ex:
        bad = [(r, e) for r, e in zip(want, ex.map(lambda r: build(linux, a.output, r), want)) if e]
    for r, e in bad:
        print(f"WARNING: {r}: {e}", file=sys.stderr)
    print(f"base-dtbs: {len(want) - len(bad)} of {len(want)} from {linux} in {a.output}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
