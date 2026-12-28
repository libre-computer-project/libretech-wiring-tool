#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Copyright (C) 2026 Da Xue <da@libre.computer>
#
# ldto merge / reset / edit lifecycle, run against a scratch system root:
# boots are simulated by copying the DT U-Boot would hand over (the override
# DTB if present, else the built-in one) to sys/firmware/fdt, adding the
# per-boot /chosen values the bootloader writes, exposing /chosen under
# proc/device-tree, and giving every boot a new boot_id and an empty /run.
#
# Needs: built overlays for aml-s905x-cc (make BOARD_NAME=aml-s905x-cc) and the
# board's base DTB (LWT_BASE_DTB, default: the one `make base-dtbs` makes).
# Exit 0 = every case passed, 1 = a case failed, 0 with SKIP = no base DTB.

set -u

cd "$(readlink -f "$(dirname "${BASH_SOURCE[0]}")")/.."
LDTO=$PWD/ldto
BASE=${LWT_BASE_DTB:-$PWD/build/base-dtb/amlogic/meson-gxl-s905x-libretech-cc.dtb}
if [ ! -f "$BASE" ]; then
	echo "SKIP: no base DTB at $BASE (set LWT_BASE_DTB)"
	exit 0
fi
for o in spi-cc-1cs spi-cc-1cs-ili9341 spi-cc-1cs-enc28j60 pwm-a pwm-e; do
	if [ ! -f "libre-computer/aml-s905x-cc/dt/$o.dtbo" ]; then
		echo "SKIP: $o.dtbo not built (make BOARD_NAME=aml-s905x-cc)"
		exit 0
	fi
done

S=$(mktemp -d /tmp/ldto-lifecycle.XXXXXX)
trap 'rm -rf "$S"' EXIT
export VENDOR=libre-computer BOARD=aml-s905x-cc LDTO_SYSROOT=$S LDTO_EFI_DTB=$S/esp/dtb
OVR=$S/esp/dtb/amlogic/meson-gxl-s905x-libretech-cc.dtb
pass=0
fail=0
OUT=
RC=0

# U-Boot's per-boot DT fix-ups and its record of them (U-Boot
# boot/fdt_fixup_record.c): a changed /memory and CMA size, an added CMA reg
# and bad-DRAM node, added root and /chosen values, and the simplefb rename of
# framebuffer-hdmi. UBOOT_RECORD=none plays a U-Boot older than the record,
# =incomplete one that could not record everything.
UBOOT_RECORD=full
FB_NEW=/chosen/framebuffer@7f800000
uboot_fixups() {
	local f=$1 v p
	local -a list=()
	orig() { fdtput -t bx "$f" /chosen/u-boot,fixups-orig "${#list[@]}" $1; }
	fdtput -c "$f" /chosen/u-boot,fixups-orig
	v=$(fdtget -t bx "$f" /memory@0 reg); orig "$v"; list+=("~/memory@0:reg")
	fdtput -tx "$f" /memory@0 reg 0 0 0 7e000000
	v=$(fdtget -t bx "$f" /reserved-memory/linux,cma size); orig "$v"; list+=("~/reserved-memory/linux,cma:size")
	fdtput -tx "$f" /reserved-memory/linux,cma size 0 1d800000
	fdtput -tx "$f" /reserved-memory/linux,cma reg 0 9b000000 0 1d800000
	list+=("+/reserved-memory/linux,cma:reg")
	fdtput -c "$f" /reserved-memory/bad-dram@7e000000
	fdtput -tx "$f" /reserved-memory/bad-dram@7e000000 reg 0 7e000000 0 100000
	fdtput -t bx "$f" /reserved-memory/bad-dram@7e000000 no-map
	list+=("+/reserved-memory/bad-dram@7e000000")
	fdtput -ts "$f" / serial-number 82c000011400470478e4471c242f058f; list+=("+/:serial-number")
	fdtput -tx "$f" /chosen smbios3-entrypoint 0 bdf00000; list+=("+/chosen:smbios3-entrypoint")
	if fdtget -l "$f" /chosen | grep -qx framebuffer-hdmi; then
		fdtput -c "$f" "$FB_NEW"
		fdtput -ts "$f" "$FB_NEW" status okay
		fdtput -tx "$f" "$FB_NEW" reg 0 7f800000 0 800000
		list+=("+$FB_NEW" "-/chosen/framebuffer-hdmi")
		for p in $(fdtget -p "$f" /chosen/framebuffer-hdmi); do
			v=$(fdtget -t bx "$f" /chosen/framebuffer-hdmi "$p"); orig "$v"
			list+=("-/chosen/framebuffer-hdmi:$p")
		done
		fdtput -r "$f" /chosen/framebuffer-hdmi
	fi
	if [ "$UBOOT_RECORD" = incomplete ]; then
		list+=("!incomplete")
	fi
	if [ "$UBOOT_RECORD" = none ]; then
		fdtput -r "$f" /chosen/u-boot,fixups-orig
	else
		fdtput -ts -- "$f" /chosen u-boot,fixups "${list[@]}"
	fi
}

# boot: U-Boot loads the override if present, else its built-in DT.
# boot ignore-override: a bootloader that does not read the override.
boot() {
	local src=$BASE p v t
	if [ -f "$OVR" ] && [ "${1:-}" != ignore-override ]; then
		src=$OVR
	fi
	mkdir -p "$S/sys/firmware" "$S/proc/sys/kernel/random"
	cp -f "$src" "$S/sys/firmware/fdt"
	uboot_fixups "$S/sys/firmware/fdt"
	fdtput -p -ts "$S/sys/firmware/fdt" /chosen u-boot,version "2026.07-test"
	fdtput -p -tx "$S/sys/firmware/fdt" /chosen kaslr-seed 12345678 9abcdef0
	fdtput -p -tx "$S/sys/firmware/fdt" /chosen linux,elfcorehdr 0 1000
	rm -rf "$S/proc/device-tree" "$S/run"
	mkdir -p "$S/proc/device-tree/chosen"
	for p in libretech,ldto-id libretech,ldto-merged libretech,ldto-u-boot libretech,ldto-edited; do
		if v=$(fdtget -ts "$S/sys/firmware/fdt" /chosen "$p" 2>/dev/null); then
			# shellcheck disable=SC2086 # one word per string
			printf '%s\0' $v > "$S/proc/device-tree/chosen/$p"
		fi
	done
	cat /proc/sys/kernel/random/uuid > "$S/proc/sys/kernel/random/boot_id"
}

run() {
	OUT=$("$LDTO" "$@" 2>&1)
	RC=$?
}

check() {
	local what=$1
	shift
	if "$@"; then
		pass=$((pass + 1))
	else
		fail=$((fail + 1))
		echo "FAIL: $what"
		echo "      rc=$RC"
		printf '%s\n' "$OUT" | sed 's/^/      | /'
	fi
}

rc_is() { [ "$RC" -eq "$1" ]; }
same_nonempty() { [ -n "$1" ] && [ "$1" = "$2" ]; }
says() { printf '%s\n' "$OUT" | grep -q -- "$1"; }
state_is() { run status; says "#Next boot DT: $1"; }
chosen() { fdtget -ts "$OVR" /chosen "$1" 2>/dev/null; }

# --- built-in boot, first merge -------------------------------------------
boot
check "fresh boot: next boot is the built-in DT" state_is builtin
run merge spi-cc-1cs-ili9341
check "first merge succeeds" rc_is 0
check "record lists provider and device" [ "$(chosen libretech,ldto-merged)" = "spi-cc-1cs spi-cc-1cs-ili9341" ]
check "base kind names the U-Boot version" [ "$(chosen libretech,ldto-base)" = "builtin:2026.07-test" ]
check "per-boot kaslr-seed not frozen into the override" bash -c "! fdtget '$OVR' /chosen kaslr-seed >/dev/null 2>&1"
check "per-boot u-boot,version not frozen into the override" bash -c "! fdtget '$OVR' /chosen u-boot,version >/dev/null 2>&1"
check "kexec linux,elfcorehdr not frozen into the override" bash -c "! fdtget '$OVR' /chosen linux,elfcorehdr >/dev/null 2>&1"
check "merge says it undid U-Boot's fix-ups" says "U-Boot DT fix-ups undone: "
check "...and none failed" bash -c "! printf '%s' \"\$1\" | grep -q 'could not be undone'" _ "$OUT"
same_prop() { [ "$(fdtget -t bx "$OVR" "$1" "$2" 2>&1)" = "$(fdtget -t bx "$BASE" "$1" "$2" 2>&1)" ]; }
absent_prop() { ! fdtget "$OVR" "$1" "$2" >/dev/null 2>&1; }
absent_node() { ! fdtget -l "$OVR" "$1" >/dev/null 2>&1; }
check "U-Boot's changed /memory reg is the built-in DT's again" same_prop /memory@0 reg
check "U-Boot's changed CMA size is the built-in DT's again" same_prop /reserved-memory/linux,cma size
check "U-Boot's added CMA reg is not frozen" absent_prop /reserved-memory/linux,cma reg
check "U-Boot's added bad-DRAM node is not frozen" absent_node /reserved-memory/bad-dram@7e000000
check "U-Boot's added serial-number is not frozen" absent_prop / serial-number
check "U-Boot's added smbios3-entrypoint is not frozen" absent_prop /chosen smbios3-entrypoint
check "the renamed framebuffer is not frozen" absent_node "$FB_NEW"
check "framebuffer-hdmi is back with its status" same_prop /chosen/framebuffer-hdmi status
check "...its compatible" same_prop /chosen/framebuffer-hdmi compatible
check "...and the same properties" [ "$(fdtget -p "$OVR" /chosen/framebuffer-hdmi | sort)" = "$(fdtget -p "$BASE" /chosen/framebuffer-hdmi | sort)" ]
check "U-Boot's record is not frozen" absent_prop /chosen u-boot,fixups
check "...nor its saved values" absent_node /chosen/u-boot,fixups-orig
check "merged, not rebooted: pending-merge" state_is pending-merge
run merge spi-cc-1cs-ili9341
check "re-merge: nothing to do" says "nothing to do"
run merge spi-cc-1cs-enc28j60
check "merge conflicting with the recorded ili9341 is refused" rc_is 1
check "...and the override is unchanged" [ "$(chosen libretech,ldto-merged)" = "spi-cc-1cs spi-cc-1cs-ili9341" ]

# --- boot the override, merge more ----------------------------------------
boot
check "booted the override: sync" state_is sync
run merge pwm-a
check "second merge succeeds" rc_is 0
check "record appended" [ "$(chosen libretech,ldto-merged)" = "spi-cc-1cs spi-cc-1cs-ili9341 pwm-a" ]
check "merged since boot: changed" state_is changed

# --- reset without reboot -------------------------------------------------
boot
run reset
check "reset succeeds" rc_is 0
check "reset tells the user to reboot" says "reboot before the next 'ldto merge'"
check "reset, not rebooted: removed" state_is removed
check "...and status names what this boot still runs" says "merged: spi-cc-1cs spi-cc-1cs-ili9341 pwm-a"
run merge pwm-e
check "merge refused while the removed override still runs" rc_is 1
check "...with the reason" says "merge refused"
check "...and no override written" [ ! -f "$OVR" ]
run enable --dry-run pwm-e
check "enable warns that the next boot differs" says "reboot to apply"
run merge --force pwm-e
check "--force merges anyway" rc_is 0
run reset

# --- reboot to built-in, merge, then tamper / replace ---------------------
boot
check "rebooted after reset: built-in" state_is builtin
run merge pwm-e
check "merge after reboot succeeds" rc_is 0
fdtput -ts "$OVR" / model "edited by hand"
check "override changed outside ldto: tampered" state_is tampered
run reset
boot
run merge pwm-e
boot
check "booted the new override: sync" state_is sync
cp -f "$BASE" "$OVR"
check "override overwritten by another tool: replaced" state_is replaced
check "...naming the lost overlays" says "pwm-e"

# --- edit ------------------------------------------------------------------
run reset
boot
run merge pwm-a
boot
rec_before=$(chosen libretech,ldto-merged)
EDITOR=true run edit
check "edit with no change: says so" says "no changes; override unchanged"
check "...does not mark the record edited" [ -z "$(chosen libretech,ldto-edited)" ]
check "...and the next boot is still this one" state_is sync
EDITOR="sed -i s/Libre/LIBRE/" run edit
check "edit succeeds (EDITOR with arguments)" rc_is 0
check "...the change is in the override" bash -c "fdtget -ts '$OVR' / model | grep -q LIBRE"
check "edit keeps the record" same_nonempty "$rec_before" "$(chosen libretech,ldto-merged)"
check "edit marks the record advisory" [ "$(chosen libretech,ldto-edited)" = "1" ]
check "edited since boot: changed" state_is changed

# --- legacy override (no stamp): /run fallback ----------------------------
run reset
cp -f "$BASE" "$OVR"
fdtput -ts "$OVR" / model "legacy override"
boot
check "booted an unstamped override: legacy" state_is legacy
run reset
check "reset of an unstamped override leaves the per-boot marker" [ -f "$S/run/ldto/reset-pending" ]
check "...so the state is removed" state_is removed
run merge pwm-a
check "...and merge is refused" rc_is 1
echo "00000000-0000-0000-0000-000000000000" > "$S/proc/sys/kernel/random/boot_id"
check "a marker from another boot is ignored" state_is builtin
boot
run merge pwm-a
check "after reboot, merge succeeds" rc_is 0

# --- reset of an override merged onto the built-in DT in this boot --------
run reset
boot
run merge pwm-e
run reset
check "same-boot merge from built-in, then reset: no marker" [ ! -f "$S/run/ldto/reset-pending" ]
check "...state builtin" state_is builtin
run merge pwm-a
check "...merge allowed" rc_is 0

# --- U-Boot version note ---------------------------------------------------
run reset
boot
run merge pwm-a
check "override records the U-Boot version it was built on" [ "$(chosen libretech,ldto-u-boot)" = "2026.07-test" ]
boot
check "same U-Boot: no note" bash -c "! printf '%s' \"\$(\"$LDTO\" status 2>&1)\" | grep -q 'U-Boot is now'"
fdtput -ts "$S/sys/firmware/fdt" /chosen u-boot,version "2027.01-test"
printf '%s\0' "2027.01-test" > "$S/proc/device-tree/chosen/u-boot,version"
run status
check "newer U-Boot than the override's base: note" says "U-Boot is now 2027.01-test"

# --- after-check: crafted overlays in a scratch copy of the board ----------
run reset
boot
V=$S/vendor
mkdir -p "$V"
cp -a libre-computer/aml-s905x-cc "$V/"
mkov() { # mkov NAME BODY -- overlay with one root fragment
	cat > "$V/aml-s905x-cc/dt/$1.dts" <<-EOF
	/dts-v1/;
	/plugin/;
	/ {
		compatible = "libre-computer,aml-s905x-cc";
		fragment@0 {
			target-path = "/";
			__overlay__ {
	$2
			};
		};
	};
	EOF
	dtc -q -@ -I dts -O dtb -o "$V/aml-s905x-cc/dt/$1.dtbo" "$V/aml-s905x-cc/dt/$1.dts"
}
mkov test-dup-gpio '			test-a { gpios = <&gpio_ao 4 0>; };
			test-b { gpios = <&gpio_ao 4 0>; };'
mkov test-led-gpio '			test-c { gpios = <&gpio_ao 2 0>; };'
mkov test-uart-pins '			test-d { pinctrl-names = "default"; pinctrl-0 = <&uart_ao_a_pins>; };'
mkov test-rewrite '			chosen { stdout-path = "serial9:115200n8"; };'
mkov test-disabled-dup '			test-e { status = "disabled"; gpios = <&gpio_ao 2 0>; };'
VENDOR=$V run merge --dry-run test-dup-gpio
check "two new nodes on one GPIO: refused" rc_is 1
check "...after-check names the line" says "after-check: GPIO .*bank@14 4 is held by two enabled nodes"
VENDOR=$V run merge --dry-run test-led-gpio
check "new node on the blue LED's GPIO: refused" says "held by two enabled nodes: /leds/led-blue /test-c"
VENDOR=$V run merge --dry-run test-uart-pins
check "new node taking the console UART's pinctrl group: refused" says "pinctrl group .*uart_ao_a is held by two enabled nodes"
VENDOR=$V run merge --dry-run test-rewrite
check "overlay rewriting /chosen stdout-path: refused" says "rewrites existing node /chosen (stdout-path)"
VENDOR=$V run merge --dry-run test-disabled-dup
check "a disabled node claims nothing" rc_is 0
VENDOR=$V run merge --dry-run --no-check test-dup-gpio
check "--no-check skips the after-check" rc_is 0

# --- after-check, pad level: pinctrl debugfs of the AO controller ----------
# uart_ao_b_0_1 muxes the console's pads GPIOAO_0/1 through other groups,
# which only the pads (debugfs) show.
mkov test-uart-b01 '			test-f { pinctrl-names = "default"; pinctrl-0 = <&uart_ao_b_0_1_pins>; };'
mkov test-gpio-console '			test-g { gpios = <&gpio_ao 0 0>; };'
VENDOR=$V run merge --dry-run test-uart-b01
check "no debugfs: a different group on the console pads is not seen" rc_is 0
AO=/soc/bus@c8100000/pinctrl@14
D=$S/sys/kernel/debug/pinctrl/c8100000.bus:pinctrl@14-pinctrl-meson
mkdir -p "$D" "$S/sys/bus/platform/devices/c8100000.bus:pinctrl@14"
printf 'name [pinmux] [pinconf]\npinctrl-meson yes yes\n' > "$S/sys/kernel/debug/pinctrl/pinctrl-devices"
ln -s "../../../../firmware/devicetree/base$AO" "$S/sys/bus/platform/devices/c8100000.bus:pinctrl@14/of_node"
{
	echo "registered pins: 10"
	for i in 0 1 2 3 4 5 6 7 8 9; do echo "pin $i (GPIOAO_$i) $i:aobus-banks  c8100000.bus:pinctrl@14"; done
} > "$D/pins"
{
	echo "registered pin groups:"
	for g in uart_tx_ao_a:0 uart_rx_ao_a:1 uart_tx_ao_b_0:0 uart_rx_ao_b_1:1 GPIOAO_2:2; do
		printf 'group: %s\npin %s (GPIOAO_%s)\n\n' "${g%%:*}" "${g#*:}" "${g#*:}"
	done
} > "$D/pingroups"
VENDOR=$V run merge --dry-run test-uart-b01
check "debugfs: another group on the console pads is refused" says "pad GPIOAO_0 on $AO is held by two enabled nodes: /soc/bus@c8100000/serial@4c0 /test-f"
VENDOR=$V run merge --dry-run test-gpio-console
check "debugfs: a GPIO on a console pad is refused" says "pad GPIOAO_0 on $AO is held by two enabled nodes: /soc/bus@c8100000/serial@4c0 /test-g"
VENDOR=$V run merge --dry-run test-uart-pins
check "debugfs: the same group is reported once, not again per pad" bash -c "printf '%s' \"\$1\" | grep -q 'pinctrl group' && ! printf '%s' \"\$1\" | grep -q 'pad GPIOAO'" _ "$OUT"
VENDOR=$V run merge --dry-run pwm-e
check "debugfs: a clean overlay still merges" rc_is 0

# --- runtime (configfs) against what this boot's DT already holds ----------
CFG=$S/sys/kernel/config/device-tree/overlays
# The sleep keeps the directory times, which are the apply order, apart.
fake_active() { mkdir -p "$CFG/$1"; echo applied > "$CFG/$1/status"; sleep 0.02; }
run reset
boot
run merge spi-cc-1cs-ili9341
boot
mkdir -p "$CFG"
run enable --dry-run spi-cc-1cs-ili9341
check "enable of an overlay merged in this boot's DT: not applied again" says "spi-cc-1cs-ili9341: already merged in this boot's DT"
run enable --dry-run spi-cc-1cs-enc28j60
check "enable conflicting with an overlay merged in this boot's DT: refused" rc_is 1
run disable spi-cc-1cs-ili9341
check "disable of a merged overlay: refused with the reason" says "merged into this boot's DT, not a runtime overlay"
run reset
boot
fake_active spi-cc-1cs
fake_active spi-cc-1cs-enc28j60
run disable spi-cc-1cs
check "disable of a provider an active overlay needs: refused" says "'spi-cc-1cs' is required by active overlay 'spi-cc-1cs-enc28j60'"
check "...and nothing removed" [ -d "$CFG/spi-cc-1cs" ]
rm -rf "$CFG"

# --- one overlay under two names: spicc is a symlink to spi-cc-1cs ---------
fake_active spicc
run enable --dry-run spi-cc-1cs-ili9341
check "a provider active under its legacy name satisfies the consumer" rc_is 0
run active spi-cc-1cs
check "active finds it by its canonical name" rc_is 0
run active spicc
check "...and by the legacy one" rc_is 0
run disable spi-cc-1cs
check "disable finds the overlay under the name it went in with" says "Overlay spicc: "
fake_active spi-cc-1cs-ili9341
run disable spicc
check "...and a consumer still protects it" says "'spi-cc-1cs' is required by active overlay 'spi-cc-1cs-ili9341'"
rm -rf "$CFG"

# --- removal order: the kernel undoes the newer of two overlapping overlays first
mkdir -p "$S/shim-rmdir"
# a kernel that lets go: its own list shrinks with the configfs directory
printf '#!/bin/sh\nfor d; do rm -r "$d" || exit 1; [ -n "$STUCK" ] || /bin/rmdir "$LIVE/$(ls "$LIVE" | tail -1)"; done\n' > "$S/shim-rmdir/rmdir"
chmod +x "$S/shim-rmdir/rmdir"
export LIVE="$S/sys/firmware/devicetree/overlays"
fake_live() { rm -rf "$LIVE"; mkdir -p "$LIVE"; for n; do mkdir "$LIVE/$n"; done; }
fake_active uart-a
fake_active i2c-ao
fake_live 1 2
run disable uart-a
check "disable under a later overlay that changed the same node: refused" rc_is 1
check "...naming it and the node" says "'uart-a' cannot go before 'i2c-ao', which was applied after it: both change /aliases"
check "...nothing removed" [ -d "$CFG/uart-a" ]
PATH="$S/shim-rmdir:$PATH" run disable uart-a i2c-ao
check "naming both: removed" rc_is 0
check "...newest first" bash -c "printf '%s' \"\$1\" | grep ': removed' | head -1 | grep -q i2c-ao" _ "$OUT"
mkov test-par-a 'test-parent { one { x-y = "1"; }; };'
mkov test-par-b 'test-parent { two { x-y = "1"; }; };'
fake_active test-par-a
fake_active test-par-b
VENDOR=$V run disable test-par-a
check "two overlays under one new parent: the older is refused" says "both change /test-parent"
rm -rf "$CFG"
fake_active pwm-a
fake_active spi-cc-1cs
fake_live 1 2
PATH="$S/shim-rmdir:$PATH" run disable pwm-a
check "an older overlay that shares no node with the newer one: removed" rc_is 0
STUCK=1 PATH="$S/shim-rmdir:$PATH" run disable spi-cc-1cs
check "configfs dropped it but the kernel kept it: an error, not 'removed'" says "the kernel kept it"
check "...exit status says so" rc_is 1
run status
check "status counts an overlay with no handle left" says "1 more than listed"
fake_active pwm-a
fake_live
run status
check "status names a listed overlay the kernel does not hold" says "holds only 0 of the 1 listed"
rm -rf "$CFG" "$LIVE"

run merge spicc-ili9341
check "merge by legacy name records the canonical ones" [ "$(chosen libretech,ldto-merged)" = "spi-cc-1cs spi-cc-1cs-ili9341" ]
fdtput -ts "$OVR" /chosen libretech,ldto-merged spicc spicc-ili9341
run merge spi-cc-1cs-ili9341
check "a record holding legacy names still matches" says "nothing to do"
run reset
boot

# --- what the kernel refuses, and what it accepts to no effect -------------
mkov test-dup-label '			uart_AO: test-h { };'
VENDOR=$V run enable --dry-run test-dup-label
check "enable of an overlay defining a label the tree has: refused" rc_is 1
check "...naming it" says "defines label(s) this boot's tree already has (uart_AO)"
VENDOR=$V run merge --dry-run test-dup-label
check "merge of it is not refused for that" rc_is 0
mkov test-dead 'soc { bus@c8100000 { i2c@500 { rtc@68 { compatible = "dallas,ds3231"; reg = <0x68>; }; }; }; };'
VENDOR=$V run enable --dry-run test-dead
check "a device under a disabled bus: still applies" rc_is 0
check "...with a warning naming the bus" says "rtc@68 is under /soc/bus@c8100000/i2c@500, which is disabled"
VENDOR=$V run merge --dry-run test-dead
check "merge warns the same" says "which is disabled"
VENDOR=$V run enable --dry-run i2c-ao test-dead
check "with the bus overlay first: no warning" bash -c "! printf '%s' \"\$1\" | grep -q 'which is disabled'" _ "$OUT"

# --- the bootloader does not load the override -----------------------------
run merge pwm-a
boot ignore-override
check "override written in an earlier boot and not loaded: ignored" state_is ignored
check "...naming the cause" says "otherwise the bootloader does not read this override"
boot

# --- one changing command at a time ----------------------------------------
mkdir -p "$S/run/ldto"
flock "$S/run/ldto/lock" sleep 5 &
lockpid=$!
sleep 1
LDTO_LOCK_WAIT=0 run merge pwm-e
check "a second changing command while one runs: refused" says "another ldto command is still running"
wait "$lockpid"
check "...and the override is unchanged" [ "$(chosen libretech,ldto-merged)" = "pwm-a" ]

# --- a failed ESP write leaves the override as it was ----------------------
if [ "$(id -u)" -ne 0 ]; then
	cp -f "$OVR" "$S/ovr-before.dtb"
	chmod a-w "${OVR%/*}"
	run merge pwm-e
	chmod u+w "${OVR%/*}"
	check "ESP not writable: merge fails" rc_is 1
	check "...saying the override was not modified" says "ESP override not modified"
	check "...and it is byte-identical" cmp -s "$OVR" "$S/ovr-before.dtb"
	check "...with no staging file left behind" bash -c "! ls -A '${OVR%/*}' | grep -q '^\.ldto-new'"
fi

# --- --help never acts ------------------------------------------------------
run reset --help
check "reset --help: only prints usage" [ -f "$OVR" ]
EDITOR="sed -i s/pwm/PWM/" run edit -h
check "edit -h: only prints usage" [ "$(chosen libretech,ldto-merged)" = "pwm-a" ]
run reset bogus
check "reset with an unknown argument: refused, nothing removed" bash -c "[ $RC -eq 1 ] && [ -f '$OVR' ]"

# --- two merges from the built-in DT in one boot, then reset ----------------
run reset
boot
run merge pwm-a
run merge pwm-e
check "second merge keeps the built-in origin" [ "$(chosen libretech,ldto-u-boot)" = "2026.07-test" ]
run reset
check "...reset: no marker (this boot's DT is the built-in one)" [ ! -f "$S/run/ldto/reset-pending" ]
check "...state builtin" state_is builtin
run merge pwm-a
check "...and merge is allowed" rc_is 0

# --- a pending merge overwritten before the reboot ------------------------
run reset
boot
run merge pwm-e
cp -f "$BASE" "$OVR"
check "pending merge overwritten by another tool: replaced, not legacy" state_is replaced
check "...naming what was lost" says "pwm-e"

# --- merge --force after reset keeps what the tree already holds ------------
run reset
boot
run merge pwm-a
boot
run reset
run merge --force pwm-e
check "merge --force: record starts from the booted one" [ "$(chosen libretech,ldto-merged)" = "pwm-a pwm-e" ]
check "...and keeps the U-Boot origin" [ "$(chosen libretech,ldto-u-boot)" = "2026.07-test" ]

# --- reset that cannot record itself removes nothing -----------------------
run reset
cp -f "$BASE" "$OVR"
fdtput -ts "$OVR" / model "legacy override"
boot
mkdir -p "$S/run/ldto/reset-pending"
run reset
check "reset of a legacy override with no way to record it: refused" says "reset refused"
check "...and the override is still there" [ -f "$OVR" ]
rmdir "$S/run/ldto/reset-pending"

# --- no lock, no change -----------------------------------------------------
rm -rf "$S/run"
touch "$S/run"
run reset
check "lock directory unusable: refused" says "cannot take the ldto lock"
check "...and the override is still there" [ -f "$OVR" ]
rm -f "$S/run"

# --- reset after this boot's legacy override was rewritten --------------------
# by ldto itself (merge onto it), then reset: this boot still runs the legacy
run reset
cp -f "$BASE" "$OVR"
fdtput -ts "$OVR" / model "legacy override"
boot
run merge pwm-a
run reset
check "legacy boot, merged onto, reset: marker" [ -f "$S/run/ldto/reset-pending" ]
run merge pwm-e
check "...and the next merge is refused (its base would be the legacy tree)" says "merge refused"
# by a kernel deploy, then reset
cp -f "$BASE" "$OVR"
fdtput -ts "$OVR" / model "legacy override OLD"
boot
cp -f "$BASE" "$OVR"
fdtput -ts "$OVR" / model "legacy override NEW"
run reset
check "legacy boot, override rewritten by a deploy, reset: marker" [ -f "$S/run/ldto/reset-pending" ]
check "...state removed" state_is removed
boot
run merge pwm-a
check "after the reboot, merge allowed" rc_is 0
# an editor that leaves a child running does not keep the lock
EDITOR='sleep 5 >/dev/null 2>&1 </dev/null & true' run edit
LDTO_LOCK_WAIT=0 run merge pwm-e
check "editor's background child does not hold the ldto lock" bash -c "! printf '%s' \"\$1\" | grep -q 'another ldto command'" _ "$OUT"
run reset
boot
run merge pwm-a

# --- review round 5 -----------------------------------------------------------
# a stamped, built-in-origin override copied over this boot's legacy override
boot
cp -f "$OVR" "$S/stamped.dtb"
run reset
cp -f "$BASE" "$OVR"
fdtput -ts "$OVR" / model "legacy override"
boot
cp -f "$S/stamped.dtb" "$OVR"
run reset
check "stamped file copied over this boot's legacy override, reset: marker" [ -f "$S/run/ldto/reset-pending" ]
# a backup restored during a boot: ignored, naming both causes (no clock)
boot
cp -f "$S/stamped.dtb" "$OVR"
boot
cp -f "$OVR" "$S/backup-p.dtb"
run reset
boot
cp -p "$S/backup-p.dtb" "$OVR"
check "backup restored during this boot: ignored (advisory)" state_is ignored
check "...naming the copy-in cause first" says "if it was copied here during this boot, a reboot loads it"
# no decision reads the wall clock: file times far in the past or future change nothing
touch -d @0 "$OVR"
check "file time 1970: still ignored" state_is ignored
touch -d '2099-01-01' "$OVR"
check "file time 2099: still ignored" state_is ignored
run reset
boot
run merge pwm-a
touch -d @0 "$OVR"
check "written this boot, file time 1970: still pending-merge" state_is pending-merge
# a built-in boot whose bootloader sets no u-boot,version
run reset
boot
fdtput -d "$S/sys/firmware/fdt" /chosen u-boot,version
run merge pwm-a
check "no u-boot,version: origin recorded as unknown" [ "$(chosen libretech,ldto-u-boot)" = "unknown" ]
run reset
check "...reset: no marker" [ ! -f "$S/run/ldto/reset-pending" ]
check "...state builtin" state_is builtin
# the override changes while the editor is open
run merge pwm-a
printf '#!/bin/sh\nsed -i s/Libre/LIBRE/ "$1"\ncp -f "%s" "%s"\n' "$BASE" "$OVR" > "$S/ed-race.sh"
EDITOR="sh $S/ed-race.sh" run edit
check "override changed while editing: edit refused" says "the override changed while the editor was open"
check "...the other writer's file is kept" cmp -s "$OVR" "$BASE"
# unreadable override (non-root status)
if [ "$(id -u)" -ne 0 ]; then
	chmod 000 "$OVR"
	run status
	chmod 644 "$OVR"
	check "unreadable override: status says so, not replaced" says "cannot read"
fi
run disable --help
check "disable --help: usage, rc 0" rc_is 0
run disable pwm-a --help
check "disable X --help: usage, rc 0" bash -c "[ $RC -eq 0 ] && printf '%s' \"\$1\" | grep -q 'disable OVERLAY'" _ "$OUT"
run reset
boot
run merge pwm-a

# --- review round 6 -----------------------------------------------------------
# legacy boot, stamped built-in-origin file copied over it, merged onto / edited, reset
for how in merge edit; do
	run reset
	cp -f "$BASE" "$OVR"
	fdtput -ts "$OVR" / model "legacy override"
	boot
	cp -f "$S/stamped.dtb" "$OVR"
	if [ "$how" = merge ]; then
		run merge pwm-e
	else
		EDITOR="sed -i s/Libre/LIBRE/" run edit
	fi
	run reset
	check "legacy boot, stamped copy $how'd, reset: marker" [ -f "$S/run/ldto/reset-pending" ]
done
# a booted override proves the bootloader reads the path: changed, never ignored
boot
run merge pwm-a
boot
cp -f "$S/stamped.dtb" "$OVR"
check "stamped file over a booted override: changed, not ignored" state_is changed
# ignored does not excuse reset from its marker
run reset
boot
run merge pwm-a
boot ignore-override
check "(ignored)" state_is ignored
run reset
check "reset of an ignored override: marker" [ -f "$S/run/ldto/reset-pending" ]
boot
run merge pwm-a

# --- review round 7 -----------------------------------------------------------
# a hand-edited record is advisory: enable and merge say so when they rely on it
boot
EDITOR="sed -i s/Libre/LIBRE/" run edit
boot
run enable --dry-run pwm-a
check "enable on a hand-edited boot DT: record called advisory" says "hand-edited (ldto edit, or outside ldto) after its overlays were merged"
run merge pwm-a
check "merge onto a hand-edited override: record called advisory" says "hand-edited after its overlays were merged"
# Ctrl-C reaching ldto while the editor runs does not discard the saved edit
EDITOR="kill -INT \$PPID; sed -i s/LIBRE/LiBRE/" run edit
check "SIGINT during the editor: the saved edit is installed" bash -c "fdtget -ts '$OVR' / model | grep -q LiBRE"
# interrupted right after the rename: says so and records the write
mkdir -p "$S/shim"
printf '#!/bin/sh\nfor a; do if [ -d "$a" ]; then kill -INT $PPID; sleep 1; fi; done\nexit 0\n' > "$S/shim/sync"
chmod +x "$S/shim/sync"
PATH="$S/shim:$PATH" run merge pwm-e
check "interrupted after the rename: says the override was replaced" says "was already replaced by the new file"
check "...and the write is recorded for this boot" bash -c "grep -q '^merged=.*pwm-e' '$S/run/ldto/written'"
# the editor runs on the caller's PATH (LWT_CALLER_PATH), not the wrapper's
mkdir -p "$S/wrapbin"
printf '#!/bin/sh\nexit 0\n' > "$S/wrapbin/lastlog2"
chmod +x "$S/wrapbin/lastlog2"
LWT_CALLER_PATH="$PATH" PATH="$S/wrapbin:$PATH" EDITOR="! command -v lastlog2 >/dev/null || sed -i s/Computer/LEAK/" run edit
check "the editor does not see the wrapper's PATH" says "no changes; override unchanged"
PATH="$S/wrapbin:$PATH" EDITOR="! command -v lastlog2 >/dev/null || sed -i s/Computer/LEAK/" run edit
check "...control: without LWT_CALLER_PATH it does" rc_is 0
check "...and that edit landed" bash -c "fdtget -ts '$OVR' / model | grep -q LEAK"
# the editor gets Ctrl-C with its default effect (not ignored)
EDITOR="grep -q '^SigIgn:.*0000000000000000\$' /proc/\$\$/status" run edit
check "the editor's INT/TERM are not ignored" says "no changes; override unchanged"
# a recompile failure keeps the edit
EDITOR="sed -i 's/^\/ {/\/ { broken/'" run edit
check "recompile failure: the edit is kept and named" says "your edit is in /tmp/ldto-edit-kept"
run reset
boot
run merge pwm-a
# a stamped backup copied in during a boot: ignored (advisory, both causes)
boot
cp -f "$OVR" "$S/backup.dtb"
run reset
boot
cp -f "$S/backup.dtb" "$OVR"
check "stamped override copied in during this boot: ignored (advisory)" state_is ignored
# merge --force after reset keeps the edited mark of the booted override
run reset
boot
run merge pwm-a
EDITOR="sed -i s/Libre/LIBRE/" run edit
boot
run reset
run merge --force pwm-e
check "merge --force onto an edited override keeps the edited mark" [ "$(chosen libretech,ldto-edited)" = "1" ]
check "...and names its base as the removed override" says "the removed override, still running"
# disable of a merged overlay with a leftover unapplied configfs node
mkdir -p "$CFG/pwm-a"
echo unapplied > "$CFG/pwm-a/status"
run disable pwm-a
check "disable of a merged overlay with a stale configfs node: refused" says "merged into this boot's DT, not a runtime overlay"
check "...the node is left alone" [ -d "$CFG/pwm-a" ]
rm -rf "$CFG"

# --- /aliases at runtime: the RTC overlays ---------------------------------
# design/rules/audit/2026-11-24-rtc-all-boards-review.md step 7: the RTC
# overlays name the chip rtc0 under /aliases, and the kernel reads /aliases
# once, at boot. An overlay put in through configfs therefore names nothing --
# the chip is a later rtcN and sets no clock -- so enable has to say so and
# point at the command that does reach it, without refusing.
mkov_alias() { # mkov_alias NAME PROPERTIES -- overlay with an /aliases fragment
	cat > "$V/aml-s905x-cc/dt/$1.dts" <<-EOF
	/dts-v1/;
	/plugin/;
	/ {
		compatible = "libre-computer,aml-s905x-cc";
		fragment@0 {
			target-path = "/";
			__overlay__ {
				test-h { status = "okay"; };
			};
		};
		fragment@1 {
			target-path = "/aliases";
			__overlay__ {
	$2
			};
		};
	};
	EOF
	dtc -q -@ -I dts -O dtb -o "$V/aml-s905x-cc/dt/$1.dtbo" "$V/aml-s905x-cc/dt/$1.dts"
}
run reset
boot
mkov_alias test-alias-rtc '			rtc0 = "/soc/bus@c8100000/i2c@500/rtc@52";
			rtc1 = "/soc/bus@c8100000/rtc@a8";'
mkdir -p "$CFG" "$S/shim-alias"
# configfs gives a new node a status file the kernel writes; a scratch root has
# no kernel, so the mkdir shim plays that part and lets a real apply finish.
printf '#!/bin/sh\n/bin/mkdir "$@" || exit $?\nfor d in "$@"; do case "$d" in */device-tree/overlays/*) [ -d "$d" ] && printf applied > "$d/status" ;; esac; done\n' > "$S/shim-alias/mkdir"
chmod +x "$S/shim-alias/mkdir"
VENDOR=$V run enable --dry-run test-alias-rtc
check "enable of an /aliases overlay: warns that a runtime overlay names nothing" says "sets /aliases (rtc0 rtc1)"
check "...names the merge that does reach them" says "for the names: ldto merge test-alias-rtc and reboot"
check "...and only warns: the dry-run is not refused" rc_is 0
PATH="$S/shim-alias:$PATH" VENDOR=$V run enable test-alias-rtc
check "enable of an /aliases overlay: still applied" says "Overlay test-alias-rtc: applied"
check "...the warning did not stop the apply" rc_is 0
rm -rf "$CFG"
VENDOR=$V run enable --dry-run pwm-a
check "an overlay with no /aliases fragment: no warning" bash -c "! printf '%s' \"\$1\" | grep -q 'runtime overlay sets none'" _ "$OUT"
mkdir -p "$CFG"
VENDOR=$V run merge test-alias-rtc
boot
check "the merged /aliases overlay is this boot's record" [ "$(chosen libretech,ldto-merged)" = "test-alias-rtc" ]
run enable --dry-run test-alias-rtc
check "enable of an overlay already merged in this boot's DT: no alias warning" bash -c "! printf '%s' \"\$1\" | grep -q 'runtime overlay sets none'" _ "$OUT"
# a kernel package rewriting the ESP DTB replaces the merged override: the
# chip falls back to a later id until it is merged again, so status names it
rm -rf "$CFG"
cp -f "$BASE" "$OVR"
run status
check "a kernel package replaced the merged /aliases override: replaced" state_is replaced
check "...and status names the overlay to merge again" says "not in it: test-alias-rtc -- merge them again"
rm -rf "$CFG"

# --- U-Boot's fix-up record missing or incomplete: warn, merge anyway ----
rm -f "$OVR"
UBOOT_RECORD=none
boot
run merge pwm-a
check "a U-Boot with no fix-up record: merge goes on" rc_is 0
check "...and warns that this boot's values are frozen" says "left no record of its DT fix-ups"
rm -f "$OVR"
UBOOT_RECORD=incomplete
boot
run merge pwm-a
check "an incomplete fix-up record: merge goes on" rc_is 0
check "...warns that some values are frozen" says "could not record all of its DT fix-ups"
check "...and still undoes what was recorded" absent_node "$FB_NEW"
UBOOT_RECORD=full
rm -f "$OVR"
boot
cp -f "$S/sys/firmware/fdt" "$OVR"
run merge --force pwm-e
check "a hand-saved override carrying U-Boot's fix-ups: warned" says "carries U-Boot's DT fix-ups"
rm -f "$OVR"

# --- ldto list (--all) and show (H40P alias, legacy symlink, missing) ---
run list
check "ldto list: hides same-dir legacy symlink spicc by default" bash -c "! printf '%s\n' \"\$1\" | grep -q '^spicc '" _ "$OUT"
check "ldto list: includes canonical spi-cc-1cs" bash -c "printf '%s\n' \"\$1\" | grep -q '^spi-cc-1cs '" _ "$OUT"
run list --all
check "ldto list --all: includes legacy symlink spicc" bash -c "printf '%s\n' \"\$1\" | grep -q '^spicc '" _ "$OUT"
run show H40P_I2C_0
check "ldto show H40P_I2C_0: resolves dt.map alias with no override DTB" rc_is 0
check "...and prints i2c_AO overlay DTS" says "i2c_AO"
run show spicc
check "ldto show spicc: resolves legacy symlink" rc_is 0
check "...and prints spicc overlay DTS" says "spicc"
run show nonexistent-overlay-xyz
check "ldto show unknown: fails cleanly" rc_is 1
run show i2c-ao spicc
check "ldto show two args: refused" rc_is 1

# --- Parameterized overlays (pin=, bcm=, addr=) ---
rm -f "$OVR"
boot
run merge w1-gpio-7j1-7 pin=11
check "param pin=11 (cross-bank gpio->gpio_ao): merge succeeds" rc_is 0
check "...records w1-gpio-7j1-7:pin=11 in override" [ "$(fdtget -ts "$OVR" /chosen libretech,ldto-merged)" = "w1-gpio-7j1-7:pin=11" ]
check "...creates renamed node /onewire-p11" fdtget "$OVR" /onewire-p11 compatible
check "...resolves gpios phandle to gpio_ao (not gpio) and line 0x08" bash -c '
	ao_ph=$(fdtget -t u "$1" /soc/bus@c8100000/pinctrl@14/bank@14 phandle 2>/dev/null)
	gp=$(fdtget -t u "$1" /onewire-p11 gpios 2>/dev/null)
	[ -n "$ao_ph" ] && [ "$gp" = "$ao_ph 8 0" ]
' _ "$OVR"
run merge w1-gpio-7j1-7 bcm=17
check "param bcm=17 normalizes to pin=11 and deduplicates as already merged" rc_is 0
check "...reports already merged" says "already merged"
run merge w1-gpio-7j1-7
check "default w1-gpio-7j1-7 (pin 7) stacks cleanly with pin=11" rc_is 0
check "...both /onewire and /onewire-p11 present" bash -c 'fdtget "$1" /onewire compatible >/dev/null && fdtget "$1" /onewire-p11 compatible >/dev/null' _ "$OVR"
run conflicts w1-gpio-7j1-7 pin=11 pwm-ao-a
check "param conflicts: w1-gpio pin=11 clashes with pwm-ao-a (7J1.11)" rc_is 2
run conflicts w1-gpio-7j1-7 pin=13 pwm-ao-a
check "param conflicts: w1-gpio pin=13 does not clash with pwm-ao-a" rc_is 0
run merge w1-gpio-7j1-7 pin=15
check "param electrical hazard: TEST_N (7J1.15) refused" rc_is 1
check "...names electrical hazard" says "electrical hazard"
run show w1-gpio-7j1-7 pin=11
check "ldto show w1-gpio-7j1-7 pin=11: decompiles patched dtbo" rc_is 0
check "...shows renamed node onewire-p11 and gpio_ao fixup" bash -c 'printf "%s" "$1" | grep -q "onewire-p11" && printf "%s" "$1" | grep -q "gpio_ao"' _ "$OUT"
run enable --dry-run w1-gpio-7j1-7 pin=13
check "ldto enable --dry-run param: shows [apply], not [MISSING-dtbo]" bash -c 'printf "%s" "$1" | grep -q "\[apply\]" && ! printf "%s" "$1" | grep -q "MISSING-dtbo"' _ "$OUT"
# Active parameterized configfs overlay + second enable (LDTO_buildLiveBase) + disable bcm=17
rm -f "$OVR"
boot
mkdir -p "$CFG"
PATH="$S/shim-alias:$PATH" run enable w1-gpio-7j1-7 pin=11
check "runtime enable w1-gpio-7j1-7 pin=11: applied" rc_is 0
run enable --dry-run pwm-e
check "live preflight with active param overlay in configfs: succeeds without missing .dtbo warning" bash -c '[ "$1" -eq 0 ] && ! printf "%s" "$2" | grep -q "has no local .dtbo"' _ "$RC" "$OUT"
printf '#!/bin/sh\nrm -rf "$@"\n' > "$S/shim-alias/rmdir"
chmod +x "$S/shim-alias/rmdir"
PATH="$S/shim-alias:$PATH" run disable w1-gpio-7j1-7 bcm=17
check "runtime disable w1-gpio-7j1-7 bcm=17 (resolves to pin=11): succeeds" rc_is 0
rm -rf "$CFG"
run merge gpio-key-power-2j3-6 pin=11
check "param scope guard: interrupts-extended overlay refused" rc_is 1
check "...explains interrupts-extended limit" says "interrupts-extended"

# I2C addr= parameterization + stacking with default 0x68
rm -f "$OVR"
boot
run merge i2c-ao-ds3231
check "i2c-ao-ds3231 default 0x68 merges cleanly" rc_is 0
run merge i2c-ao-ds3231 addr=0x69
check "param addr=0x69 stacks cleanly with default 0x68" rc_is 0
check "...both rtc@68 and rtc@69 present with distinct reg" bash -c '
	r68=$(fdtget -t x "$1" /soc/bus@c8100000/i2c@500/rtc@68 reg 2>/dev/null)
	r69=$(fdtget -t x "$1" /soc/bus@c8100000/i2c@500/rtc@69 reg 2>/dev/null)
	[ "$r68" = "68" ] && [ "$r69" = "69" ]
' _ "$OVR"
run merge H40P_I2C_1_DS3231 addr=0x69
check "param addr=0x69 via H40P alias resolves and merges cleanly" rc_is 0
run merge H40P_I2C_1_DS3231 addr=0x80
check "param addr=0x80 out of 7-bit range: refused" rc_is 1

# I2C addr= with __local_fixups__ (wm8960@1a -> wm8960@1b on aml-a311d-cc)
OUT=$(VENDOR=libre-computer BOARD=aml-a311d-cc "$LDTO" show i2s-a-wm8960 addr=0x1b 2>&1)
RC=$?
check "param addr=0x1b on wm8960 with __local_fixups__: succeeds" rc_is 0
check "...renames wm8960@1a to wm8960@1b everywhere including __local_fixups__" bash -c 'printf "%s" "$1" | grep -q "wm8960@1b" && ! printf "%s" "$1" | grep -q "wm8960@1a"' _ "$OUT"

# Allwinner 3-cell gpios (pio bank/pin/flags) parameterization check
mkdir -p "$S/aw-tree/libre-computer/all-h3-cc-h3/dt"
cp -f libre-computer/all-h3-cc-h3/gpio.map "$S/aw-tree/libre-computer/all-h3-cc-h3/gpio.map"
cp -f "$PWD/ldto" "$S/aw-tree/ldto"
cat > "$S/aw-tree/libre-computer/all-h3-cc-h3/dt/w1-gpio.dts" <<'EOF'
/dts-v1/;
/plugin/;
/ {
	fragment@0 {
		target-path = "/";
		__overlay__ {
			onewire {
				compatible = "w1-gpio";
				gpios = <&pio 0 2 0>;
				status = "okay";
			};
		};
	};
};
EOF
dtc -@ -q -I dts -O dtb -o "$S/aw-tree/libre-computer/all-h3-cc-h3/dt/w1-gpio.dtbo" "$S/aw-tree/libre-computer/all-h3-cc-h3/dt/w1-gpio.dts"
AW_BASE="$PWD/build/base-dtb/allwinner/sun8i-h3-libretech-all-h3-cc.dtb"
mkdir -p "$S/aw-sysroot/sys/firmware"
if [ -f "$AW_BASE" ]; then
	cp -f "$AW_BASE" "$S/aw-sysroot/sys/firmware/fdt"
fi
OUT=$(LDTO_SYSROOT="$S/aw-sysroot" VENDOR=libre-computer BOARD=all-h3-cc-h3 "$S/aw-tree/ldto" enable --dry-run w1-gpio pin=12 2>&1)
RC=$?
check "Allwinner 3-cell param pin=12 (PG11): dry-run succeeds against real H3 base DTB" rc_is 0
check "...resolves 7J1.12 PG11" says "PG11"

# --- Read-only HAT EEPROM probe (ldto hat-probe) ---
python3 - "$S" <<'PY'
import os, struct, sys

def getcrc(data: bytes) -> int:
    out = 0
    for b in data:
        for bit in range(8):
            bit_flag = (out >> 15) & 1
            out = ((out << 1) & 0xFFFF) | ((b >> bit) & 1)
            if bit_flag:
                out ^= 0x8005
    for _ in range(16):
        bit_flag = (out >> 15) & 1
        out = (out << 1) & 0xFFFF
        if bit_flag:
            out ^= 0x8005
    crc = 0
    for i in range(16):
        if out & (1 << (15 - i)):
            crc |= 1 << i
    return crc

def make_hat(vendor: str, product: str, pid: int = 1, pver: int = 1) -> bytes:
    vb, pb = vendor.encode("ascii"), product.encode("ascii")
    uuid_bytes = bytes(range(16))
    payload = uuid_bytes + struct.pack("<HHBB", pid, pver, len(vb), len(pb)) + vb + pb
    dlen = len(payload) + 2
    atom_hdr = struct.pack("<HHI", 0x0001, 0, dlen)
    crc = getcrc(atom_hdr + payload)
    atom = atom_hdr + payload + struct.pack("<H", crc)
    eeplen = 12 + len(atom)
    hdr = b"R-Pi" + struct.pack("<BBHI", 1, 0, 1, eeplen)
    return hdr + atom

root = sys.argv[1]
good = make_hat("Adafruit", "PiTFT 2.2 HAT", pid=0x0022, pver=0x0001)
unk = make_hat("Acme Corp", "Custom Sensor Board", pid=0x0099, pver=0x0002)
bad_crc = bytearray(good)
bad_crc[-1] ^= 0xFF
bad_sig = b"NOPE" + good[4:]

open(os.path.join(root, "hat-pitft.bin"), "wb").write(good)
open(os.path.join(root, "hat-unknown.bin"), "wb").write(unk)
open(os.path.join(root, "hat-badcrc.bin"), "wb").write(bytes(bad_crc))
open(os.path.join(root, "hat-badsig.bin"), "wb").write(bad_sig)
open(os.path.join(root, "hat-short.bin"), "wb").write(good[:8])
os.makedirs(os.path.join(root, "sys/bus/i2c/devices/0-0050"), exist_ok=True)
open(os.path.join(root, "sys/bus/i2c/devices/0-0050/eeprom"), "wb").write(good)
PY

run hat-probe --file "$S/hat-pitft.bin"
check "hat-probe valid known HAT: succeeds" rc_is 0
check "...verifies R-Pi v1 + CRC16 OK" says "CRC16 OK"
check "...prints Vendor and Product" says "PiTFT 2.2 HAT"
check "...suggests H40P_SPI_0_1CS_PITFT22" says "ldto enable H40P_SPI_0_1CS_PITFT22"
run hat-probe --file "$S/hat-unknown.bin"
check "hat-probe valid unknown HAT: succeeds" rc_is 0
check "...reports unknown HAT suggestion" says "unknown HAT"
run hat-probe --file "$S/hat-badcrc.bin"
check "hat-probe corrupt CRC16: fails" rc_is 1
check "...reports CRC16 mismatch" says "CRC16 mismatch"
run hat-probe --file "$S/hat-badsig.bin"
check "hat-probe bad signature: fails" rc_is 1
check "...reports invalid signature" says "Invalid HAT signature"
run hat-probe --file "$S/hat-short.bin"
check "hat-probe truncated image: fails" rc_is 1
run hat-probe --bus /dev/i2c-0
check "hat-probe sysfs at24 eeprom path: succeeds without /dev/i2c-0" rc_is 0
check "...reads known HAT from sysfs eeprom" says "PiTFT 2.2 HAT"

echo "ldto merge lifecycle: $pass pass, $fail fail"
[ "$fail" -eq 0 ]
