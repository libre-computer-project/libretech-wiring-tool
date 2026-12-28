// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Libre Computer Project contributors
'use strict'

const board = require('../lib/board')
const gpio = require('../lib/gpio')

module.exports = function (RED) {
  let map = null
  let mapError = null
  try {
    map = board.load()
  } catch (e) {
    mapError = e
    RED.log.warn(`libre-computer gpio: ${e.message}`)
  }

  function pinFor (id) {
    if (mapError) throw mapError
    if (!id) throw new Error('no pin selected')
    return board.findPin(map, id)
  }

  function fail (node, err) {
    node.status({ fill: 'red', shape: 'ring', text: err.message })
    node.error(err.message)
  }

  function show (node, value, note) {
    node.status({ fill: value ? 'green' : 'grey', shape: 'dot', text: note ? `${value} (${note})` : String(value) })
  }

  function GpioIn (config) {
    RED.nodes.createNode(this, config)
    const node = this
    let line = null

    const send = value => {
      show(node, value, line && line.polling ? 'polling' : '')
      node.send({ topic: `gpio/${config.pin}`, payload: value })
    }
    try {
      line = new gpio.Input(pinFor(config.pin), {
        bias: config.bias || 'as-is',
        activeLow: !!config.activeLow,
        debounceMs: Math.max(0, Number(config.debounce) || 0),
        onChange: send
      })
      if (line.polling) node.log(`pin ${config.pin}: no interrupt (${line.edgeError}), polling`)
      show(node, line.value, line.polling ? 'polling' : '')
      if (config.initial) setImmediate(() => { if (line) send(line.value) })
    } catch (err) {
      fail(node, err)
    }
    node.on('close', () => {
      if (line) line.close()
      line = null
    })
  }

  function GpioOut (config) {
    RED.nodes.createNode(this, config)
    const node = this
    let line = null

    const open = level => {
      line = new gpio.Output(pinFor(config.pin), {
        initial: level,
        activeLow: !!config.activeLow,
        drive: config.drive || 'push-pull'
      })
      show(node, level)
    }
    // Without a start level the pin is left alone until the first message.
    if (config.initial === '0' || config.initial === '1') {
      try { open(Number(config.initial)) } catch (err) { fail(node, err) }
    } else {
      try { pinFor(config.pin) } catch (err) { fail(node, err) }
    }
    node.on('input', (msg, send, done) => {
      const level = gpio.toLevel(msg.payload)
      if (level === null) return done(new Error('payload must be 0, 1, true, false, "on" or "off"'))
      try {
        if (line) line.write(level)
        else open(level)
        show(node, level)
        done()
      } catch (err) {
        node.status({ fill: 'red', shape: 'ring', text: err.message })
        done(err)
      }
    })
    node.on('close', () => {
      if (line) line.close()
      line = null
    })
  }

  RED.nodes.registerType('lc-gpio-in', GpioIn)
  RED.nodes.registerType('lc-gpio-out', GpioOut)

  RED.httpAdmin.get('/libre-computer/pins', RED.auth.needsPermission('lc-gpio.read'), (req, res) => {
    if (mapError) return res.json({ error: mapError.message, pins: [] })
    res.json({ board: map.board, rpiHeader: map.rpiHeader, pins: map.pins })
  })
}
