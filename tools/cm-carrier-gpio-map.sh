#!/bin/bash
# Copyright (C) 2026 Libre Computer
# SPDX-License-Identifier: MIT
#
# Generate a compute module carrier's gpio.map by joining:
#   carriers/<carrier>.map  x  libre-computer/<module>/gpio.map
#
# Usage:
#   tools/cm-carrier-gpio-map.sh <module> <carrier> > libre-computer/<module>-<carrier>/gpio.map
#
# Desc is copied verbatim from the module's gpio.map (pure SoC alt-functions
# for check-pinmux.py); carrier net and module-pin provenance go in Ref.
set -euo pipefail
module=${1:?module, e.g. aml-a311d-cm}
carrier=${2:?carrier, e.g. rpi-cm4-io}
root=$(cd "$(dirname "$0")/.." && pwd)
mod_map=$root/libre-computer/$module/gpio.map
car_map=$root/carriers/$carrier.map
[ -f "$mod_map" ] || { echo "$0: no $mod_map" >&2; exit 1; }
[ -f "$car_map" ] || { echo "$0: no $car_map" >&2; exit 1; }

mod_ff=$(awk -F': *' '/^#form-factor:/ { print $2; exit }' "$mod_map")
car_ff=$(awk -F': *' '/^#form-factor:/ { print $2; exit }' "$car_map")
if [ -n "$mod_ff" ] && [ -n "$car_ff" ] && [ "$mod_ff" != "$car_ff" ]; then
	echo "$0: form-factor mismatch: $module ($mod_ff) vs $carrier ($car_ff)" >&2
	exit 1
fi
rpi_hdr=$(awk -F': *' '/^#rpi-header:/ { print $2; exit }' "$car_map")

printf '# Copyright (C) 2026 Libre Computer\n# SPDX-License-Identifier: MIT\n'
printf '# %s on %s: generated from libre-computer/%s/gpio.map + carriers/%s.map.\n' \
	"$module" "$carrier" "$module" "$carrier"
printf '#module: %s\n#carrier: %s\n' "$module" "$carrier"
[ -n "$car_ff" ] && printf '#form-factor: %s\n' "$car_ff"
[ -n "$rpi_hdr" ] && printf '#rpi-header: %s\n' "$rpi_hdr"
grep '^#constraint:' "$car_map" || true
printf '#Header\tPin\tChip\tLine\tsysfs\tName\tPad\tRef\tDesc\n'

while IFS=$'\t' read -r chdr cpin kind mhdr mpin cnet || [ -n "${chdr:-}" ]; do
	[ -z "${chdr:-}" ] && continue
	[[ "$chdr" =~ ^# ]] && continue
	case "$kind" in
		POWER)
			printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
				"$chdr" "$cpin" "$cnet" "$cnet" "$cnet" "$cnet" "$cnet" "$cnet" "$cnet"
			;;
		NC|CARRIER_DEV)
			printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
				"$chdr" "$cpin" "$kind" "$kind" "$kind" "$cnet" "-" "$cnet" "-"
			;;
		SIGNAL)
			mod=$(awk -F'\t' -v h="$mhdr" -v p="$mpin" '$1 == h && $2 == p { print; exit }' "$mod_map")
			[ -n "$mod" ] || { echo "$0: $module has no $mhdr.$mpin ($chdr.$cpin, $cnet)" >&2; exit 1; }
			# Columns 3..9: Chip Line sysfs Name Pad Ref Desc.
			# Keep Desc pure SoC alt-functions; attach carrier provenance to Ref.
			cut -f3-9 <<< "$mod" | awk -F'\t' -v OFS='\t' \
				-v chdr="$chdr" -v cpin="$cpin" -v cnet="$cnet" -v mhdr="$mhdr" -v mpin="$mpin" \
				'{ $6 = $6 " [" cnet " / " mhdr "." mpin "]"; print chdr, cpin, $0 }'
			;;
		*)
			echo "$0: unknown Kind '$kind' in $car_map ($chdr.$cpin)" >&2
			exit 1
			;;
	esac
done < "$car_map"
