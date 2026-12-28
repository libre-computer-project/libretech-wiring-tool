#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (C) 2026 Da Xue <da@libre.computer>
"""Check how overlays stack: every pair on every board, and the kernel's rules.

check-fdtoverlay applies one overlay (with its providers) at a time. This asks
the two questions that leaves open.

UNGATED   two overlays contend for something and `ldto conflicts` says nothing.
          For each pair, what the two chains really do to the merged tree is
          compared with the claims ldto reads from their headers. They contend
          when unrelated overlays
            - set one property of one node to different values (two overlays for
              the two channels of a PWM: the second replaces the first's
              pinctrl-0, whose pin then carries nothing);
            - give one pad to two enabled nodes;
            - put two devices at one I2C address or SPI chip select;
            - define one label (the kernel refuses the second at run time; in a
              merge the last one wins).
          Fix: a Resource-provides token both headers carry (docs/overlays.md).

KERNEL    `ldto enable` would fail although fdtoverlay applies the overlay. The
          kernel (drivers/of/overlay.c) refuses an overlay that defines a label
          the live tree already has, gives a phandle to an existing node that
          has one, or changes #address-cells / #size-cells of an existing node.

CHAIN     an overlay's own provider chain conflicts with itself, so nobody can
          enable it: dt.deps names two providers of which one is wrong.

Pairs ldto refuses without a contention found here are counted, and listed by
--explain: most are alternatives for one controller (uart-a and uart-a-clk81).

Needs built overlays, base DTBs (LWT_DTB_DIR / --dtb-dir) and, for Amlogic
pinctrl groups, a kernel tree (--linux), like check-overlay-pins. A board with
no base DTB is a SKIP. Exit 1 on any finding.
"""
from __future__ import annotations

import argparse
import collections
import importlib.util
import itertools
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
_spec = importlib.util.spec_from_file_location("cop", ROOT / "scripts/check-overlay-pins.py")
cop = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cop)
fdt, pinmux = cop.fdt, cop.pinmux
Tree, parse_dts, dts_of, strings, cells = cop.Tree, cop.parse_dts, cop.dts_of, cop.strings, cop.cells

# ldto's own functions (everything above its dispatch), so the claims compared
# are the ones it uses. Its "cd to my directory" line is dropped: cwd is ROOT.
DRIVER = r"""
set +e
LDTO_loadMap; LDTO_loadDeps; LDTO_loadGpioMap
for d in "$PATH_DTBO"/*.dts; do
  n=$(basename "$d" .dts)
  [ "$(LDTO_canonName "$n")" = "$n" ] || continue
  echo "@ $n"
  LDTO_expandDeps "$n" | sed 's/^/E /'
  LDTO_collectOverlayPins "$n" | awk -F'\t' '{print "P " $1 "." $2}' | sort -u
  LDTO_exclusiveClaims "$n" | sort -u | sed 's/^/T /'
  LDTO_lcStrings "$d" provides | sed 's/^/V /'
  LDTO_lcStrings "$d" requires | sed 's/^/R /'
done
"""


def ldto_claims(board: str) -> dict:
    text = (ROOT / "ldto").read_text().split("\nLDTO_requireConfigFS()")[0]
    text = re.sub(r"(?m)^cd \$\(dirname.*$", "", text)
    env = dict(os.environ, VENDOR="libre-computer", BOARD=board)
    out = subprocess.run(["bash", "-s"], input=text + DRIVER, cwd=ROOT, env=env,
                         capture_output=True, text=True).stdout
    claims: dict = {}
    cur = None
    for line in out.splitlines():
        k, _, v = line.partition(" ")
        if k == "@":
            cur = claims.setdefault(v, collections.defaultdict(list))
        elif cur is not None and v:
            cur[k].append(v)
    return claims


def fragments(t: Tree, symbols: dict[str, str]):
    """(overlay node path, path it lands on) for every node an overlay writes."""
    fixups = t.nodes.get("/__fixups__", {})
    for frag, props in t.nodes.items():
        if not re.match(r"^/fragment@\d+$", frag):
            continue
        if "target-path" in props:
            tgt = strings(props["target-path"])[0]
        else:
            tgt = next((symbols.get(l) for l, r in fixups.items()
                        if f"{frag}:target:0" in strings(r)), None)
        if not tgt:
            continue
        ov = frag + "/__overlay__"
        for p in [ov] + t.children(ov):
            if p in t.nodes:
                yield p, (tgt.rstrip("/") + p[len(ov):]) or "/"


def writes(t: Tree, symbols: dict[str, str]) -> dict[tuple[str, str], str]:
    """{(node, property): value} an overlay sets, with every phandle cell
    written as what it points at: raw cells differ between two overlays that
    say the same thing, and agree (0xffffffff) between two that do not."""
    ref = collections.defaultdict(list)
    for label, refs in t.nodes.get("/__fixups__", {}).items():
        for r in strings(refs):
            p, prop, off = r.rsplit(":", 2)
            ref[(p, prop)].append((int(off), "&" + label))
    for p, props in t.nodes.items():
        if p.startswith("/__local_fixups__"):
            real = p[len("/__local_fixups__"):]
            for prop, v in props.items():
                src = cells(t.nodes.get(real, {}).get(prop, ""))
                for off in cells(v):
                    ph = src[off // 4] if off // 4 < len(src) else None
                    ref[(real, prop)].append(
                        (off, "&" + str(t.by_phandle.get(ph)).split("/__overlay__")[-1]))
    out = {}
    for p, dest in fragments(t, symbols):
        for k, v in t.nodes[p].items():
            if k in ("phandle", "linux,phandle"):
                continue
            if ref.get((p, k)) and cells(v):
                c: list = list(cells(v))
                for off, lab in ref[(p, k)]:
                    if off // 4 < len(c):
                        c[off // 4] = lab
                v = str(c)
            out[(dest, k)] = v
    return out


def overlay_labels(t: Tree) -> set[str]:
    return {k for k, v in t.nodes.get("/__symbols__", {}).items()
            if "/__overlay__" in "".join(strings(v))}


def kernel_refuses(t: Tree, live: Tree) -> list[str]:
    """Why drivers/of/overlay.c returns -EINVAL for this overlay on this tree."""
    why = [f"defines label {l}, which the tree already has"
           for l in sorted(overlay_labels(t) & set(live.symbols))]
    for p, dest in fragments(t, live.symbols):
        old, new = live.nodes.get(dest), t.nodes[p]
        if old is None:
            continue
        # the fragment's own __overlay__ node is not matched against a child
        if not p.endswith("/__overlay__") and "phandle" in old and "phandle" in new:
            why.append(f"gives existing node {dest} a second phandle")
        for k in ("#address-cells", "#size-cells"):
            if k in old and k in new and cells(old[k]) != cells(new[k]):
                why.append(f"changes {k} of {dest}")
    return why


def slots(t: Tree, base: Tree) -> dict[tuple[str, str, str], str]:
    """{(bus kind, bus node, address): device} for devices added to an I2C or
    SPI controller."""
    out = {}
    for p, props in t.nodes.items():
        if p in base.nodes or "reg" not in props or "compatible" not in props:
            continue
        par = t.parent(p)
        name = par.rsplit("/", 1)[-1]
        m = re.match(r"(i2c|spi)", name)
        if m:
            out[(m.group(1), par, props["reg"])] = p
    return out


def contention(a: dict, b: dict, deps) -> list[str]:
    """What two chains (as built by check_board) fight over."""
    def apart(x: str, y: str) -> bool:
        # a consumer adjusting its own provider is the design
        return x != y and x not in deps(y) and y not in deps(x)

    why = [f"{k[0]}:{k[1]} set twice" for k in a["w"].keys() & b["w"].keys()
           if a["w"][k][0] != b["w"][k][0] and apart(a["w"][k][1], b["w"][k][1])]
    why += [f"pad {p}" for p in a["h"].keys() & b["h"].keys()
            if a["h"][p] != b["h"][p] and len(a["h"][p] | b["h"][p]) > 1]
    why += [f"{k[0]} address {k[2]} on {k[1]}" for k in a["slots"].keys() & b["slots"].keys()
            if apart(a["slots"][k][1], b["slots"][k][1])]
    why += [f"label {l}" for l in a["labels"].keys() & b["labels"].keys()
            if apart(a["labels"][l], b["labels"][l])]
    return sorted(why)


def check_board(name: str, roots: list[Path], linux: Path, explain: bool) -> tuple[list[str], dict]:
    board, out = ROOT / "libre-computer" / name, []
    stats = collections.Counter()
    soc = pinmux.SOC_OF_BOARD.get(name)
    family = cop.FAMILY.get(soc or "")
    base = fdt.resolve_base(fdt.parse_dt_config(board / "dt.config") or "", roots)
    if base is None:
        stats["skip"] += 1
        return [f"SKIP: {name}: no base DTB"], stats
    groups: dict[str, list[str]] = {}
    bind = irq = None
    if family == "meson":
        for pad, gs in pinmux.meson_pad_muxes(linux / pinmux.DRIVER[soc]).items():
            for g in gs:
                groups.setdefault(g, []).append(pad)
        inc = ROOT / "include/dt-bindings"
        bind = cop.meson_bindings(inc / "gpio" / cop.BINDING[soc])
        irq = cop.meson_irqids(inc / "interrupt-controller" / f"amlogic,meson-{soc}-gpio-intc.h")
    cl = ldto_claims(name)
    base_tree = Tree(parse_dts(dts_of(base)))
    compat = fdt.root_compatible(base)
    dt = board / "dt"

    def holders(tree: Tree) -> dict[str, set[str]]:
        res, h = cop.Resolver(family, tree, groups, bind, irq), collections.defaultdict(set)
        for p in tree.nodes:
            if not p.startswith(("/__", "/aliases", "/chosen")):
                for pad in res.node_pads(p):
                    h[pad].add(p)
        return h
    base_h = holders(base_tree)

    def one(n: str):
        if not (dt / f"{n}.dtbo").is_file() or \
                not fdt.claims_board(fdt.root_compatible(dt / f"{n}.dtbo"), compat):
            return None
        chain, live = cl[n]["E"], base_tree
        info: dict = {"w": {}, "labels": {}, "slots": {}, "kernel": []}
        with tempfile.TemporaryDirectory(prefix="lwt-stack-") as tmp:
            for i, c in enumerate(chain):
                nxt = Path(tmp) / f"{i}.dtb"
                prev = base if i == 0 else Path(tmp) / f"{i - 1}.dtb"
                if fdt.run_fdtoverlay("fdtoverlay", prev, [dt / f"{c}.dtbo"], nxt)[0]:
                    return None  # check-fdtoverlay reports apply failures
                t = Tree(parse_dts(dts_of(dt / f"{c}.dtbo")))
                if c == n:
                    info["kernel"] = kernel_refuses(t, live)
                for k, v in writes(t, live.symbols).items():
                    info["w"][k] = (v, c)
                for l in overlay_labels(t):
                    info["labels"][l] = c
                after = Tree(parse_dts(dts_of(nxt)))
                for k, p in slots(after, live).items():
                    info["slots"][k] = (p, c)
                live = after
        h = {p: s - base_h.get(p, set()) for p, s in holders(live).items()}
        info["h"] = {p: s for p, s in h.items() if s}
        return n, info
    info = {}
    with ThreadPoolExecutor(6) as ex:
        for r in ex.map(one, sorted(cl)):
            if r:
                info[r[0]] = r[1]

    def deps(n: str) -> list[str]:
        return cl[n]["E"]

    def related(a: str, b: str) -> bool:  # _ldto_is_related
        return b in deps(a) or a in deps(b) or \
            bool(set(cl[a]["R"]) & set(cl[b]["V"]) or set(cl[b]["R"]) & set(cl[a]["V"]))

    def gate(a: str, b: str) -> list[str]:
        own = collections.defaultdict(list)
        for s in dict.fromkeys(deps(a) + deps(b)):
            for x in set(cl[s]["P"]) | set(cl[s]["T"]):
                own[x].append(s)
        return sorted(k for k, o in own.items()
                      if any(not related(x, y) for x, y in itertools.combinations(o, 2)))

    for n in sorted(info):
        g = gate(n, n)
        if g:
            stats["chain"] += 1
            out.append(f"CHAIN: {name}/{n}: its chain ({' '.join(deps(n))}) conflicts with itself: {', '.join(g)}")
        for w in info[n]["kernel"]:
            stats["kernel"] += 1
            out.append(f"KERNEL: {name}/{n}: {w}")
    for a, b in itertools.combinations(sorted(info), 2):
        stats["pairs"] += 1
        why, g = contention(info[a], info[b], deps), gate(a, b)
        if why and not g:
            stats["ungated"] += 1
            out.append(f"UNGATED: {name}: {a} + {b}: {'; '.join(why[:3])}"
                       + (f" (+{len(why) - 3} more)" if len(why) > 3 else ""))
        elif g and not why:
            stats["extra"] += 1
            if explain:
                out.append(f"EXPLAIN: {name}: {a} + {b} refused for {', '.join(g)}; no contention found")
        elif g:
            stats["gated"] += 1
    stats["overlays"] = len(info)
    return out, stats


SELF_TEST_BASE = """/dts-v1/;
/ {
	pwm {
		phandle = <0x01>;
		status = "disabled";
	};
	bus {
		#address-cells = <0x01>;
		keep {
			phandle = <0x02>;
		};
	};
	__symbols__ {
		pwm = "/pwm";
		keep = "/bus/keep";
	};
};
"""


def _ovl(target: str, body: str, symbols: str = "", extra: str = "") -> Tree:
    return Tree(parse_dts(f"""/dts-v1/;
/ {{
	fragment@0 {{
		target-path = "{target}";
		__overlay__ {{
{body}
		}};
	}};
	__symbols__ {{
{symbols}
	}};
{extra}
}};
"""))


def self_test() -> int:
    base = Tree(parse_dts(SELF_TEST_BASE))
    fan = '			fan {\n				phandle = <0x01>;\n			};'
    keep = '			keep {\n				phandle = <0x01>;\n			};'

    def info(t: Tree, n: str) -> dict:
        return {"w": {k: (v, n) for k, v in writes(t, base.symbols).items()}, "h": {}, "slots": {},
                "labels": {l: n for l in overlay_labels(t)}}
    a = _ovl("/pwm", "			pinctrl-0 = <0xffffffff>;", "",
             '	__fixups__ {\n		pin_e = "/fragment@0/__overlay__:pinctrl-0:0";\n	};')
    b = _ovl("/pwm", "			pinctrl-0 = <0xffffffff>;", "",
             '	__fixups__ {\n		pin_f = "/fragment@0/__overlay__:pinctrl-0:0";\n	};')
    lab = '		fan0 = "/fragment@0/__overlay__/fan";'
    alone = lambda n: [n]  # noqa: E731
    cases = [
        ("two pinctrl labels on one node contend", bool(contention(info(a, "a"), info(b, "b"), alone)), True),
        ("the same value does not", bool(contention(info(a, "a"), info(a, "b"), alone)), False),
        ("nor a consumer over its provider",
         bool(contention(info(a, "a"), info(b, "b"), lambda n: ["a", "b"])), False),
        ("one label in two overlays contends",
         contention(info(_ovl("/", fan, lab), "a"), info(_ovl("/bus", fan, lab), "b"), alone), ["label fan0"]),
        ("a new label is accepted", kernel_refuses(_ovl("/", fan, lab), base), []),
        ("a label the tree has is refused",
         kernel_refuses(_ovl("/", fan, '		keep = "/fragment@0/__overlay__/fan";'), base) != [], True),
        ("a second phandle is refused",
         kernel_refuses(_ovl("/bus", keep), base), ["gives existing node /bus/keep a second phandle"]),
        ("changed #address-cells is refused",
         kernel_refuses(_ovl("/bus", "			#address-cells = <0x02>;"), base),
         ["changes #address-cells of /bus"]),
        ("equal #address-cells is not",
         kernel_refuses(_ovl("/bus", "			#address-cells = <0x01>;"), base), []),
    ]
    bad = [n for n, got, want in cases if got != want]
    for n in bad:
        print(f"check-stacking --self-test FAIL: {n}", file=sys.stderr)
    print(f"check-stacking --self-test: {len(cases) - len(bad)}/{len(cases)} cases pass")
    return 1 if bad else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--board")
    ap.add_argument("--linux", type=Path, help="kernel source tree (Amlogic pinctrl group tables)")
    ap.add_argument("--dtb-dir", action="append", default=[], help="base DTB root (also LWT_DTB_DIR)")
    ap.add_argument("--explain", action="store_true", help="also list refusals with no contention found")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    linux = args.linux or next((p for p in pinmux.DEFAULT_LINUX if (p / "drivers").is_dir()), None)
    if linux is None:
        print("SKIP: no kernel tree (--linux); meson group tables unavailable")
        return 0
    roots = [Path(d) for d in args.dtb_dir] + fdt.home_paths()
    names = []
    for d in sorted((ROOT / "libre-computer").glob("*/dt")):
        n = d.parent.name
        if not cop.FAMILY.get(pinmux.SOC_OF_BOARD.get(n) or ""):
            if args.board in (None, n):
                print(f"NOT CHECKED: {n}: no pin-function table for this board")
            continue
        if args.board in (None, n):
            names.append(n)
    if args.board and not names:
        print(f"check-stacking: {args.board} has no dt/ of its own to check", file=sys.stderr)
        return 0
    total: collections.Counter = collections.Counter()
    with ProcessPoolExecutor(min(8, os.cpu_count() or 1)) as ex:
        for lines, stats in ex.map(check_board, names, itertools.repeat(roots),
                                   itertools.repeat(linux), itertools.repeat(args.explain)):
            total.update(stats)
            for line in lines:
                print(line)
    print(f"check-stacking: {total['overlays']} overlays, {total['pairs']} pairs; {total['ungated']} "
          f"contending pair(s) ldto does not refuse, {total['kernel']} finding(s) the kernel refuses at "
          f"run time, {total['chain']} self-conflicting chain(s); {total['gated']} contending pairs refused, {total['extra']} refused with "
          f"no contention found; {total['skip']} board(s) without a base DTB")
    return 1 if total["ungated"] or total["kernel"] or total["chain"] else 0


if __name__ == "__main__":
    sys.exit(main())
