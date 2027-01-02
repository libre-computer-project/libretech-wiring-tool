// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Libre Computer Project contributors
'use strict'

// Header pins as input and output lines, on the kernel's GPIO character device.

const path = require('path')

// include/uapi/linux/gpio.h, enum gpio_v2_line_flag
const FLAG = {
  USED: 1 << 0,
  ACTIVE_LOW: 1 << 1,
  INPUT: 1 << 2,
  OUTPUT: 1 << 3,
  EDGE_RISING: 1 << 4,
  EDGE_FALLING: 1 << 5,
  OPEN_DRAIN: 1 << 6,
  OPEN_SOURCE: 1 << 7,
  BIAS_PULL_UP: 1 << 8,
  BIAS_PULL_DOWN: 1 << 9,
  BIAS_DISABLED: 1 << 10
}
const BIAS = { 'as-is': 0, up: FLAG.BIAS_PULL_UP, down: FLAG.BIAS_PULL_DOWN, off: FLAG.BIAS_DISABLED }
const DRIVE = { 'push-pull': 0, 'open-drain': FLAG.OPEN_DRAIN, 'open-source': FLAG.OPEN_SOURCE }
const CONSUMER = 'node-red'
const POLL_MS = 10
const MAX_DEBOUNCE_US = 0xffffffff

let binding
function native () {
  if (!binding) {
    const file = path.join(__dirname, '..', 'prebuilds', `${process.platform}-${process.arch}`, 'gpio.node')
    try {
      binding = require(file)
    } catch (e) {
      throw new Error(`no GPIO support for ${process.platform}-${process.arch}: ${e.message}`)
    }
  }
  return binding
}

function pick (table, key, what) {
  if (!Object.prototype.hasOwnProperty.call(table, key)) throw new Error(`unknown ${what}: ${key}`)
  return table[key]
}

const chipPath = pin => `/dev/gpiochip${pin.chip}`

// Turn a kernel refusal into something the person at the editor can act on.
function explain (err, pin) {
  let text
  if (err.code === 'EBUSY') {
    let user = ''
    try { user = native().lineInfo(chipPath(pin), pin.line).consumer } catch (e) { /* the first error matters */ }
    text = `pin ${pin.id} is already in use${user ? ` by "${user}"` : ''}`
  } else if (err.code === 'EACCES' || err.code === 'EPERM') {
    text = `no permission to open ${chipPath(pin)}: add the Node-RED user to its group`
  } else if (err.code === 'ENOENT') {
    text = `${chipPath(pin)} does not exist`
  } else {
    text = `pin ${pin.id} (${pin.name}): ${err.message}`
  }
  const out = new Error(text)
  out.code = err.code
  return out
}

class Input {
  // onChange(value) is called with every change of the debounced level.
  constructor (pin, { bias = 'as-is', activeLow = false, debounceMs = 0, onChange }) {
    this.pin = pin
    this.debounceMs = Math.max(0, Number(debounceMs) || 0)
    this.onChange = onChange
    this.flags = FLAG.INPUT | pick(BIAS, bias, 'pull setting') | (activeLow ? FLAG.ACTIVE_LOW : 0)
    const debounceUs = Math.min(MAX_DEBOUNCE_US, Math.round(this.debounceMs * 1000))
    const n = native()
    try {
      this.handle = n.request(chipPath(pin), pin.line, this.flags | FLAG.EDGE_RISING | FLAG.EDGE_FALLING,
        debounceUs, 0, CONSUMER, value => this._level(value))
      this.polling = false
    } catch (err) {
      if (['EBUSY', 'EACCES', 'EPERM', 'ENOENT'].includes(err.code)) throw explain(err, pin)
      // No interrupt for this pin, or none left: watch the level instead.
      try {
        this.handle = n.request(chipPath(pin), pin.line, this.flags, 0, 0, CONSUMER, null)
      } catch (err2) {
        throw explain(err2, pin)
      }
      this.polling = true
      this.edgeError = err.code
    }
    try {
      this.value = n.get(this.handle)
    } catch (err) {
      this.close()
      throw explain(err, pin)
    }
    if (this.polling) this._startPolling()
  }

  _level (value) {
    if (!this.handle || value === this.value) return
    this.value = value
    this.onChange(value)
  }

  _startPolling () {
    let candidate = this.value
    let since = performance.now()
    this.timer = setInterval(() => {
      const now = performance.now()
      let v
      try {
        v = native().get(this.handle)
      } catch (e) {
        return
      }
      if (v !== candidate) {
        candidate = v
        since = now
      }
      if (now - since >= this.debounceMs) this._level(candidate)
    }, POLL_MS)
  }

  read () {
    return native().get(this.handle)
  }

  close () {
    if (!this.handle) return
    clearInterval(this.timer)
    const h = this.handle
    this.handle = null
    native().close(h)
  }
}

class Output {
  constructor (pin, { initial = 0, activeLow = false, drive = 'push-pull' }) {
    this.pin = pin
    const flags = FLAG.OUTPUT | pick(DRIVE, drive, 'drive setting') | (activeLow ? FLAG.ACTIVE_LOW : 0)
    try {
      this.handle = native().request(chipPath(pin), pin.line, flags, 0, initial ? 1 : 0, CONSUMER, null)
    } catch (err) {
      throw explain(err, pin)
    }
  }

  write (value) {
    native().set(this.handle, value ? 1 : 0)
  }

  // The level on the pin, which a short or an open drain can hold away from the one written.
  read () {
    return native().get(this.handle)
  }

  close () {
    if (!this.handle) return
    const h = this.handle
    this.handle = null
    native().close(h)
  }
}

// 0 or 1 for the payloads people send to a switch, otherwise null.
function toLevel (payload) {
  if (typeof payload === 'boolean') return payload ? 1 : 0
  if (payload === 0 || payload === 1) return payload
  if (typeof payload === 'string') {
    const s = payload.trim().toLowerCase()
    if (['1', 'on', 'true', 'high'].includes(s)) return 1
    if (['0', 'off', 'false', 'low'].includes(s)) return 0
  }
  return null
}

module.exports = {
  FLAG,
  Input,
  Output,
  toLevel,
  setBinding (b) { binding = b } // tests
}
