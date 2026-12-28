#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Libre Computer Project contributors
'use strict'

// Native module check on a real board, with NOTHING connected to the pins named:
//
//   node tools/hardware.js 7J1-7 7J1-13 ...
//
// Each pin is an input the whole time. Its own pull-up and pull-down move the
// level, so real edges reach the event path without a jumper and no pin is driven.

const path = require('path')
const board = require('../lib/board')
const { FLAG } = require('../lib/gpio')
const native = require(path.join(__dirname, '..', 'prebuilds', `${process.platform}-${process.arch}`, 'gpio.node'))

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
const EDGES = FLAG.EDGE_RISING | FLAG.EDGE_FALLING
const UP = FLAG.INPUT | EDGES | FLAG.BIAS_PULL_UP
const DOWN = FLAG.INPUT | EDGES | FLAG.BIAS_PULL_DOWN

async function check (pin) {
  const dev = `/dev/gpiochip${pin.chip}`
  const got = []
  const h = native.request(dev, pin.line, DOWN, 0, 0, 'lc-gpio-test', v => got.push(v))
  try {
    await sleep(20)
    const low = native.get(h)
    got.length = 0
    const want = []
    for (let i = 0; i < 10; i++) {
      native.configure(h, i % 2 ? DOWN : UP, 0)
      want.push(i % 2 ? 0 : 1)
      await sleep(10)
    }
    native.configure(h, UP, 0)
    want.push(1)
    await sleep(20)
    const high = native.get(h)
    let busy = 'none'
    try { native.request(dev, pin.line, FLAG.INPUT, 0, 0, 'second', null) } catch (e) { busy = e.code }
    const ok = low === 0 && high === 1 && busy === 'EBUSY' && got.join() === want.join()
    return { ok, text: `pull-down=${low} pull-up=${high} edges=${got.length}/${want.length} second-user=${busy}` }
  } finally {
    native.close(h)
  }
}

async function main () {
  const map = board.load()
  let bad = 0
  for (const id of process.argv.slice(2)) {
    const pin = board.findPin(map, id)
    let r
    try { r = await check(pin) } catch (e) { r = { ok: false, text: `${e.code} ${e.message}` } }
    if (!r.ok) bad++
    console.log(`${r.ok ? 'PASS' : 'FAIL'}  ${map.board} ${id} ${pin.name} chip${pin.chip}:${pin.line}  ${r.text}`)
  }
  process.exitCode = bad ? 1 : 0
}
main()
