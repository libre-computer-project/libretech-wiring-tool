#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (C) 2026 Da Xue <da@libre.computer>

# PURPOSE: lgpio never makes a TEST_N header pin an input. Runs on any host:
# the libgpiod tools are stand-ins that only record how they were called.

set -u
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.."

TMP=$(mktemp -d)
trap 'rm -r "$TMP"' EXIT
export CALLS="$TMP/calls" VENDOR=libre-computer
fails=0 count=0

stubs(){
	local tool
	for tool in gpioget gpioset gpiomon; do
		cat > "$TMP/$tool" <<-EOF
			#!/bin/bash
			[ "\$1" = --help ] && { echo "$1"; exit 0; }
			echo "$tool \$*" >> "\$CALLS"
		EOF
		chmod +x "$TMP/$tool"
	done
}

# check NAME WANT_RC WANT_CALLED WANT_STDERR lgpio-args...
check(){
	local name="$1" want_rc="$2" want_called="$3" want_err="$4" rc=0 called=no err
	shift 4
	: > "$CALLS"
	err=$(PATH="$TMP:$PATH" ./lgpio "$@" 2>&1 >/dev/null) || rc=1
	[ -s "$CALLS" ] && called=yes
	count=$((count + 1))
	if [ "$rc" != "$want_rc" ] || [ "$called" != "$want_called" ] ||
	   { [ -n "$want_err" ] && [[ "$err" != *"$want_err"* ]]; } ||
	   { [ -z "$want_err" ] && [[ "$err" == *TEST_N* ]]; }; then
		echo "FAIL: $BOARD $name: rc=$rc called=$called stderr=$err"
		fails=$((fails + 1))
	fi
}

for usage in "gpioset <line=value>" "gpioset <chip> <offset>=<value>"; do
	stubs "$usage"
	for BOARD in aml-s905x-cc aml-s905x-cc-v2 aml-s905x-cc-v3; do
		export BOARD
		check "get"                 1 no  refused  get 15
		check "get, header named"   1 no  refused  get 7j1 15
		check "watch"               1 no  refused  watch 15
		check "watch, pull-up"      1 no  refused  watch -b pull-up 7J1 15
		check "set open-drain"      1 no  refused  set -d open-drain 15=1
		check "set open-source"     1 no  refused  set -d open-source 15=0
		check "set"                 0 yes WARNING  set 15=1
		check "set push-pull"       0 yes WARNING  set -d push-pull 7J1_15=0
		check "info"                0 no  WARNING  info 15
		check "bcm"                 0 no  WARNING  bcm 22 gpiod
		check "pinmux"              0 no  WARNING  pinmux 15
		check "pinmux, all pins"    0 no  WARNING  pinmux
		check "get another pin"     0 yes ""       get 11
		check "watch another pin"   0 yes ""       watch 11
		check "set open-drain, another pin" 0 yes "" set -d open-drain 11=1
		check "info on another pin" 0 no  ""       info 11
	done
	# The same position is an ordinary GPIO on this board.
	export BOARD=aml-s905d3-cc
	check "get" 0 yes "" get 15
done

echo "reset-pin: $((count - fails))/$count cases pass"
[ "$fails" -eq 0 ]
