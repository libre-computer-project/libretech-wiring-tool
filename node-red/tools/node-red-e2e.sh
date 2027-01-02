#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Libre Computer Project contributors
#
# Runs a real Node-RED with our nodes on a board and checks the pins from outside it,
# through the kernel's debugfs (needs root or sudo to read). Nothing may be connected to the pins.
#
#   tools/node-red-e2e.sh <node binary> <node-red's red.js> <user dir with the module> <out pin> <in pin> [refused pin]
set -euo pipefail

node=$1 red=$2 user=$3 out=$4 in=$5 refused=${6:-}
port=18880
here=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
module=$user/node_modules/@libre-computer/node-red-wiring
fails=0
pid=
root=()
[ "$(id -u)" = 0 ] || root=(sudo -n)

http() { # <path> [JSON to post]: prints the reply, fails on an HTTP error
	"$node" -e 'const [u, b] = process.argv.slice(1)
		fetch(u, b ? { method: "POST", headers: { "Content-Type": "application/json" }, body: b } : {})
			.then(async r => { process.stdout.write(await r.text()); process.exitCode = r.ok ? 0 : 1 }, () => { process.exitCode = 1 })' \
		"http://127.0.0.1:$port$1" "${@:2}"
}

lookup() { # <pin> -> "chip line"
	"$node" -e 'const b=require(process.argv[1]+"/lib/board");const p=b.findPin(b.load(),process.argv[2]);console.log(p.chip,p.line)' "$module" "$1"
}

check() { # <what> <expected> <got>
	if [ "$2" = "$3" ]; then
		echo "PASS  $1: $3"
	else
		echo "FAIL  $1: expected '$2', got '$3'"
		fails=$((fails + 1))
	fi
}

stop() {
	if [ -n "$pid" ]; then
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
		pid=
	fi
}
trap stop EXIT

# The level and direction the kernel reports for a line: "out hi", "in lo", or "free".
# Boards with gpio-line-names list unclaimed lines too (no "|consumer" or direction).
kernel_view() { # <chip> <line>
	"${root[@]}" cat /sys/kernel/debug/gpio | awk -v chip="gpiochip$1" -v line="$2" '
		/^gpiochip/ { on = ($1 == chip ":"); split($0, r, "GPIOs "); split(r[2], b, "-"); base = b[1] + 0; next }
		on && match($0, /gpio-[0-9]+/) {
			n = substr($0, RSTART + 5, RLENGTH - 5) + 0
			if ((n - base == line || n == line) && /\|.*\) +(in|out) +(hi|lo)/) {
				seen = 1
				dir = /\) +out / ? "out" : "in"
				lvl = /\) +(in|out) +hi/ ? "hi" : "lo"
				print dir, lvl
				exit
			}
		}
		END { if (!seen) print "free" }'
}

write_flow() { # <input bias>
	"$node" - "$out" "$in" "$1" "$refused" > "$user/flows.json" <<'EOF'
const [out, inp, bias, refused] = process.argv.slice(2)
const n = [
  { id: 'tab', type: 'tab', label: 'test' },
  { id: 'h1', type: 'http in', z: 'tab', url: '/out', method: 'post', wires: [['f1']] },
  { id: 'f1', type: 'function', z: 'tab', func: 'return [{payload: msg.payload.v}, msg]', outputs: 2, wires: [['o1'], ['r1']] },
  { id: 'o1', type: 'lc-gpio-out', z: 'tab', pin: out, initial: '', drive: 'push-pull', wires: [] },
  { id: 'r1', type: 'http response', z: 'tab', wires: [] },
  { id: 'i1', type: 'lc-gpio-in', z: 'tab', pin: inp, bias, debounce: 25, initial: true, wires: [['f2']] },
  { id: 'f2', type: 'function', z: 'tab', func: 'flow.set("in", msg.payload); return null', outputs: 1, wires: [[]] },
  { id: 'h2', type: 'http in', z: 'tab', url: '/in', method: 'get', wires: [['f3']] },
  { id: 'f3', type: 'function', z: 'tab', func: 'msg.payload = String(flow.get("in")); return msg', outputs: 1, wires: [['r1']] }
]
if (refused) n.push({ id: 'x1', type: 'lc-gpio-in', z: 'tab', pin: refused, bias: 'down', debounce: 0, wires: [[]] })
console.log(JSON.stringify(n))
EOF
}

start() {
	"$node" "$red" --userDir "$user" --port "$port" -D uiHost=127.0.0.1 flows.json > "$user/red.log" 2>&1 &
	pid=$!
	for _ in $(seq 60); do
		if http /in > /dev/null 2>&1; then return 0; fi
		sleep 0.5
	done
	echo "Node-RED did not start:"; tail -n 20 "$user/red.log"; exit 1
}

# Refuse in the library first: a pin that must never be opened must not reach a flow otherwise.
if [ -n "$refused" ]; then
	if lookup "$refused" > /dev/null 2>&1; then echo "FAIL  $refused is not refused"; exit 1; fi
fi
read -r oc ol <<< "$(lookup "$out")"
read -r ic il <<< "$(lookup "$in")"

write_flow up
start
grep -o 'Node-RED version: .*\|Node.js  version: .*' "$user/red.log"
check "board seen by the editor" "$(cat /sys/class/dmi/id/board_name 2>/dev/null ||
	tr '\0' '\n' < /proc/device-tree/compatible | sed -n '1s/^[^,]*,//p')" \
	"$(http /libre-computer/pins | "$node" -p 'JSON.parse(require("fs").readFileSync(0)).board')"
check "output before any message" free "$(kernel_view "$oc" "$ol")"
check "input with pull-up, in the flow" 1 "$(http /in)"
for v in 1 0 1; do
	http /out "{\"v\":$v}" > /dev/null
	sleep 0.2
	check "output $v, read from the kernel" "out $([ "$v" = 1 ] && echo hi || echo lo)" "$(kernel_view "$oc" "$ol")"
done
http /out '{"v":0}' > /dev/null
if [ -n "$refused" ]; then
	check "refused pin named in the log" 1 "$(grep -c "pin $refused .* cannot be used" "$user/red.log")"
fi
check "Node-RED still running" yes "$(kill -0 "$pid" 2>/dev/null && echo yes || echo no)"
stop
check "output released at exit" free "$(kernel_view "$oc" "$ol")"
check "input released at exit" free "$(kernel_view "$ic" "$il")"

write_flow down
start
check "input with pull-down, in the flow" 0 "$(http /in)"
stop

echo "fails=$fails"
[ "$fails" = 0 ]
