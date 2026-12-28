#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Libre Computer Project contributors
#
# Does this package load in a given Node-RED and Node.js? Needs no board.
#   load-test.sh <node binary> <node-red/red.js> <user dir with the package installed> [port]
# Checks both node types, the pin list of a named board, and the example flows.

set -uo pipefail
[ $# -ge 3 ] || { sed -n '5,7p' "$0" >&2; exit 2; }
node=$1 red=$2 user=$3 port=${4:-18950}
log=$user/load-test.log
LC_GPIO_VENDOR=libre-computer LC_GPIO_BOARD=aml-s905x-cc "$node" "$red" -u "$user" -p "$port" > "$log" 2>&1 &
pid=$!
trap 'kill $pid 2>/dev/null; wait $pid 2>/dev/null' EXIT
for _ in $(seq 60); do
	grep -q 'Started flows' "$log" && break
	kill -0 $pid 2>/dev/null || break
	sleep 0.5
done
"$node" - "http://127.0.0.1:$port" << 'EOF'
const base = process.argv[2]
const get = async p => (await fetch(base + p, { headers: { Accept: 'application/json' } })).json()
;(async () => {
  const set = (await get('/nodes')).find(n => n.module === '@libre-computer/node-red-wiring')
  const pins = await get('/libre-computer/pins')
  const examples = JSON.stringify(await get('/library/examples/flows/@libre-computer/node-red-wiring'))
  const checks = {
    'both node types load': !!set && set.enabled && !set.err && set.types.join() === 'lc-gpio-in,lc-gpio-out',
    'pin list of the named board': pins.board === 'aml-s905x-cc' && pins.pins.some(p => p.id === '7J1-40' && p.gpio),
    'both example flows offered': examples.includes('gpio in - show a button') && examples.includes('gpio out - switch an LED')
  }
  for (const [name, ok] of Object.entries(checks)) console.log(ok ? 'PASS ' : 'FAIL ', name)
  if (!checks['both example flows offered']) console.log(examples.slice(0, 300))
  process.exitCode = Object.values(checks).every(Boolean) ? 0 : 1
})().catch(e => { console.log('FAIL ', e.message); process.exitCode = 1 })
EOF
rc=$?
[ $rc = 0 ] || tail -15 "$log"
exit $rc
