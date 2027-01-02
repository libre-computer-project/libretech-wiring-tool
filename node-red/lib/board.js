// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Libre Computer Project contributors
'use strict'

// Which board this is, and its header pins from the wiring tool's gpio.map.
// Format: docs/gpio-map.md in libretech-wiring-tool.

const fs = require('fs')
const path = require('path')
const overlays = require('./overlays')

const DMI = '/sys/class/dmi/id'
const COMPATIBLE = '/proc/device-tree/compatible'
// boards/ is filled when the package is built; a source checkout reads the maps in place.
const MAP_ROOTS = [path.join(__dirname, '..', 'boards'), path.join(__dirname, '..', '..', 'libre-computer')]

// Pins no flow may claim, by SoC pad name.
const BLOCKED = {
  // As an input this pad takes the board down when low, and with the pull-down on,
  // the board stays off until its power is removed.
  TEST_N: 'as an input it takes the board down'
}

function readDmi (name) {
  try {
    return fs.readFileSync(path.join(DMI, name), 'utf8').replace(/\0/g, '').trim()
  } catch (e) {
    return ''
  }
}

// The board the kernel's device tree names, for a system that did not boot through
// EFI and so has no DMI table. A compute module's tree names the module, not its carrier.
function fromDeviceTree (file) {
  let names
  try {
    names = fs.readFileSync(file, 'utf8').split('\0')
  } catch (e) {
    return ''
  }
  const hit = names.map(n => /^(?:libre-computer|libretech),(.+)$/.exec(n)).find(Boolean)
  return hit ? hit[1] : ''
}

function detect (env = process.env, dmi = readDmi, compatible = COMPATIBLE) {
  const vendor = env.LC_GPIO_VENDOR || dmi('board_vendor')
  const board = env.LC_GPIO_BOARD || dmi('board_name')
  if (board) return { vendor, board }
  const named = fromDeviceTree(compatible)
  return named ? { vendor: 'libre-computer', board: named } : { vendor, board }
}

function parseMap (text) {
  const pins = []
  const seen = new Set()
  let rpiHeader = null
  for (const raw of text.split('\n')) {
    const line = raw.replace(/\r$/, '')
    const decl = /^#\s*rpi-header:\s*(\S+)/.exec(line)
    if (decl) {
      rpiHeader = decl[1].toLowerCase() === 'none' ? null : decl[1]
      continue
    }
    if (!line.trim() || line.startsWith('#')) continue
    const [header, pin, chip, offset, , name, , ref, desc] = line.split('\t').map(s => s.trim())
    if (!name) continue
    const id = `${header}-${pin}`
    // Two SoC lines can share one pin; the first row is the one to use.
    if (seen.has(id)) continue
    seen.add(id)
    const gpio = /^\d+$/.test(chip) && /^\d+$/.test(offset)
    pins.push({
      id,
      header,
      pin: Number(pin),
      gpio,
      chip: gpio ? Number(chip) : null,
      line: gpio ? Number(offset) : null,
      name,
      blocked: BLOCKED[name.replace(/\*+$/, '')] || '',
      ref: ref || '',
      functions: gpio && desc && desc !== '-' ? desc.split(/\s+/) : []
    })
  }
  return { rpiHeader, pins }
}

function load ({ vendor, board } = detect(), roots = MAP_ROOTS) {
  if (!board) throw new Error('cannot tell which board this is (no name in DMI or the device tree)')
  if (vendor !== 'libre-computer' || !/^[a-z0-9-]+$/.test(board)) {
    throw new Error(`not a Libre Computer board: ${vendor || 'unknown vendor'} ${board}`)
  }
  for (const root of roots) {
    const file = path.join(root, board, 'gpio.map')
    if (!fs.existsSync(file)) continue
    // Made by the package build. A source checkout that was not built has none, and gives no overlay warnings.
    const used = path.join(root, board, 'overlay.pins')
    return {
      vendor,
      board,
      ...parseMap(fs.readFileSync(file, 'utf8')),
      overlayPins: overlays.parse(fs.existsSync(used) ? fs.readFileSync(used, 'utf8') : '')
    }
  }
  throw new Error(`no pin map for ${board}`)
}

function findPin (map, id) {
  const pin = map.pins.find(p => p.id === id)
  if (!pin) throw new Error(`${map.board} has no pin ${id}`)
  if (!pin.gpio) throw new Error(`pin ${id} is ${pin.name}, not a GPIO`)
  if (pin.blocked) throw new Error(`pin ${id} (${pin.name}) cannot be used: ${pin.blocked}`)
  return pin
}

module.exports = { detect, parseMap, load, findPin }
