#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Libre Computer Project contributors
#
# The header pins each overlay of a board uses, as ldto itself sees them:
#   overlay-pins.sh <board>
# prints one "<overlay> TAB <header>-<pin> <header>-<pin> ..." line per overlay.

set -euo pipefail

board=$1
cd "$(dirname "$0")/../.."
export VENDOR=libre-computer BOARD=$board
[ -d "libre-computer/$board/dt" ] || exit 0

# ldto's functions: the file up to its command dispatch, without its own "cd".
lib=$(sed -e '/^LDTO_requireConfigFS()/,$d' -e '/^cd \$(dirname/d' ldto)
set +eu
eval "$lib"
LDTO_loadMap
LDTO_loadGpioMap
declare -F LDTO_collectOverlayPins > /dev/null || { echo "$0: ldto has no LDTO_collectOverlayPins" >&2; exit 1; }
for dts in "$PATH_DTBO"/*.dts; do
	name=$(basename "$dts" .dts)
	# Old names are links; ldto records the name they lead to.
	[ "$(LDTO_canonName "$name")" = "$name" ] || continue
	pins=$(LDTO_collectOverlayPins "$name" | awk -F'\t' '{ print $1 "-" $2 }' | sort -u -V | paste -sd' ' -)
	[ -z "$pins" ] || printf '%s\t%s\n' "$name" "$pins"
done
