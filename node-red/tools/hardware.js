#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Libre Computer Project contributors
'use strict'

// Native module check on a real board, with NOTHING connected to the pins named:
//
//   node tools/hardware.js 7J1-7 7J1-13 ...
//
// Each pin is an input the whole time. Its own pull-up and pull-down move the
// level, so real changes reach the nodes' code without a jumper and no pin is driven.
//
//   PASS  both levels read, every change reported (by interrupt, or by polling where the pin has none)
//   PART  both levels read, but no interrupt came. On Allwinner that is expected here and proves
//         nothing: the kernel drops a held pin's interrupt mode when its pull is changed, which the
//         nodes never do. Only a signal from outside can show whether its interrupts work.
//   FIXED the level does not follow the pulls: something outside holds it (a pull-up on the board?)
//   FAIL  anything else

const path = require('path')
const board = require('../lib/board')
const { FLAG, Input } = require('../lib/gpio')
const native = require(path.join(__dirname, '..', 'prebuilds', `${process.platform}-${process.arch}`, 'gpio.node'))

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
const EDGES = FLAG.EDGE_RISING | FLAG.EDGE_FALLING

function secondUser (pin) {
  try {
    const h = native.request(`/dev/gpiochip${pin.chip}`, pin.line, FLAG.INPUT, 0, 0, 'second', null)
    native.close(h)
  } catch (e) { return e.code }
  return 'none'
}

async function check (pin) {
  const got = []
  const input = new Input(pin, { bias: 'down', onChange: v => got.push(v) })
  const edges = input.polling ? 0 : EDGES
  const step = input.polling ? 40 : 10
  try {
    await sleep(step)
    const low = input.read()
    got.length = 0
    const want = []
    for (let i = 0; i < 11; i++) {
      native.configure(input.handle, FLAG.INPUT | edges | (i % 2 ? FLAG.BIAS_PULL_DOWN : FLAG.BIAS_PULL_UP), 0)
      want.push(i % 2 ? 0 : 1)
      await sleep(step)
    }
    const high = input.read()
    const busy = secondUser(pin)
    let result = 'FAIL'
    if (busy === 'EBUSY') {
      if (low === high && !got.length) result = 'FIXED'
      else if (low === 0 && high === 1) result = got.join() === want.join() ? 'PASS' : got.length ? 'FAIL' : 'PART'
    }
    const how = input.polling ? `polled (${input.edgeError})` : 'interrupt'
    return { result, text: `pull-down=${low} pull-up=${high} changes=${got.length}/${want.length} ${how} second-user=${busy}` }
  } finally {
    input.close()
  }
}

async function main () {
  const map = board.load()
  const count = {}
  for (const id of process.argv.slice(2)) {
    const pin = board.findPin(map, id)
    let r
    try { r = await check(pin) } catch (e) { r = { result: 'FAIL', text: `${e.code || ''} ${e.message}` } }
    count[r.result] = (count[r.result] || 0) + 1
    console.log(`${r.result.padEnd(5)} ${map.board} ${id} ${pin.name} chip${pin.chip}:${pin.line}  ${r.text}`)
  }
  console.log(Object.entries(count).map(([k, v]) => `${k}=${v}`).join(' '))
  process.exitCode = count.FAIL ? 1 : 0
}
main()
