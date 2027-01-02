// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Libre Computer Project contributors
'use strict'

// Which header pins the active overlays use. An overlay is active when it was
// enabled at runtime (configfs) or merged into the device tree this boot used,
// which ldto records under /chosen. Overlays the bootloader applied itself
// leave no such record and are not seen.

const fs = require('fs')
const path = require('path')

const CONFIGFS = '/sys/kernel/config/device-tree/overlays'
const MERGED = '/proc/device-tree/chosen/libretech,ldto-merged'

function read (file) {
  try {
    return fs.readFileSync(file, 'utf8')
  } catch (e) {
    return ''
  }
}

function active ({ configfs = CONFIGFS, merged = MERGED } = {}) {
  let dirs = []
  try {
    dirs = fs.readdirSync(configfs)
  } catch (e) { /* no runtime overlays on this kernel */ }
  const applied = dirs.filter(d => read(path.join(configfs, d, 'status')).trim() === 'applied')
  return [...new Set([...read(merged).split('\0').filter(Boolean), ...applied])]
}

// tools/overlay-pins.sh output: "<overlay> TAB <pin id> <pin id> ..."
function parse (text) {
  const pins = new Map()
  for (const line of text.split('\n')) {
    const [name, list] = line.split('\t')
    if (list) pins.set(name, list.trim().split(/\s+/))
  }
  return pins
}

// "w1-gpio:pin=7J1.11" and "w1-gpio:pin=11" move the overlay to that pin.
function pinsOf (map, spec) {
  const [name, params = ''] = spec.split(':')
  const moved = /(?:^|,)pin=(?:([^.,]+)\.)?(\d+)(?:,|$)/.exec(params)
  if (moved) {
    const hdr = moved[1] || map.rpiHeader
    return hdr ? [`${hdr}-${moved[2]}`] : []
  }
  return map.overlayPins.get(name) || []
}

// Map of pin id to the names of the active overlays that use it.
function users (map, names = active()) {
  const out = new Map()
  for (const spec of names) {
    for (const id of pinsOf(map, spec)) out.set(id, [...(out.get(id) || []), spec])
  }
  return out
}

module.exports = { active, parse, users }
