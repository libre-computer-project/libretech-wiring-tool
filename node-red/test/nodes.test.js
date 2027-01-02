// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Libre Computer Project contributors
'use strict'

const test = require('node:test')
const assert = require('node:assert')
const { EventEmitter } = require('node:events')
const { execFileSync } = require('node:child_process')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')

const board = require('../lib/board')
const gpio = require('../lib/gpio')
const overlays = require('../lib/overlays')

const LWT = path.join(__dirname, '..', '..')
const BOARDS = fs.readdirSync(path.join(LWT, 'libre-computer'))
  .filter(b => fs.existsSync(path.join(LWT, 'libre-computer', b, 'gpio.map')))
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

// The kernel side of the binding: lines keyed by chip and offset.
function fakeKernel ({ edges = null } = {}) {
  const held = new Map()
  const key = (p, o) => `${p}:${o}`
  const fault = code => Object.assign(new Error(code), { code })
  return {
    held,
    requests: [],
    lineInfo: (p, o) => ({ name: '', consumer: held.has(key(p, o)) ? 'other' : '', flags: 0 }),
    request (p, o, flags, debounce, value, consumer, cb) {
      this.requests.push({ p, o, flags, debounce, value })
      if (held.has(key(p, o))) throw fault('EBUSY')
      if (edges && flags & (gpio.FLAG.EDGE_RISING | gpio.FLAG.EDGE_FALLING)) throw fault(edges)
      const h = { k: key(p, o), value, cb }
      held.set(h.k, h)
      return h
    },
    get: h => h.value,
    set (h, v) { h.value = v },
    close (h) { held.delete(h.k) }
  }
}

function fakeRed () {
  const types = {}
  const routes = {}
  return {
    types,
    routes,
    log: { warn () {} },
    auth: { needsPermission: () => null },
    httpAdmin: { get (url, perm, fn) { routes[url] = fn } },
    nodes: {
      createNode () {},
      registerType (name, fn) { types[name] = fn }
    }
  }
}

function makeNode (Type, config) {
  const node = new EventEmitter()
  node.sent = []
  node.errors = []
  node.status = s => { node.last = s }
  node.error = e => node.errors.push(e)
  node.warnings = []
  node.warn = w => node.warnings.push(w)
  node.log = () => {}
  node.send = m => node.sent.push(m)
  Type.call(node, config)
  node.input = payload => new Promise(resolve => node.emit('input', { payload }, () => {}, resolve))
  return node
}

function start (boardName, kernel) {
  process.env.LC_GPIO_VENDOR = 'libre-computer'
  process.env.LC_GPIO_BOARD = boardName
  gpio.setBinding(kernel)
  const RED = fakeRed()
  require('../nodes/gpio')(RED)
  return RED
}

test('every pin of every board resolves to the line lgpio uses', { concurrency: 8 }, () => {
  let checked = 0
  for (const b of BOARDS) {
    const map = board.load({ vendor: 'libre-computer', board: b })
    const rows = new Map()
    for (const row of fs.readFileSync(path.join(LWT, 'libre-computer', b, 'gpio.map'), 'utf8').split('\n')) {
      const c = row.split('\t')
      if (row.startsWith('#') || c.length < 6 || rows.has(`${c[0]}-${c[1]}`)) continue
      rows.set(`${c[0]}-${c[1]}`, `${c[2]}\t${c[3]}`)
    }
    assert.strictEqual(map.pins.length, rows.size, b)
    // The package's copy has the source's notes removed; nothing else may differ.
    const source = board.load({ vendor: 'libre-computer', board: b }, [path.join(LWT, 'libre-computer')])
    assert.deepStrictEqual([map.rpiHeader, map.pins], [source.rpiHeader, source.pins], b)
    for (const p of map.pins.filter(p => p.gpio)) {
      assert.strictEqual(`${p.chip}\t${p.line}`, rows.get(p.id), `${b} ${p.id}`)
      checked++
    }
  }
  assert.ok(checked > 400, `only ${checked} pins checked`)
  // The tool itself, on the pin with two lines and on both chips of Le Potato.
  for (const [b, header, pin] of [['roc-rk3328-cc', 'J1', 33], ['aml-s905x-cc', '7J1', 11], ['aml-s905x-cc', '7J1', 7]]) {
    const out = execFileSync(path.join(LWT, 'lgpio'), ['info', header, String(pin), 'gpiod'],
      { env: { ...process.env, VENDOR: 'libre-computer', BOARD: b }, encoding: 'utf8' }).trim()
    const p = board.findPin(board.load({ vendor: 'libre-computer', board: b }), `${header}-${pin}`)
    assert.strictEqual(`${p.chip}\t${p.line}`, out, `${b} ${header} ${pin}`)
  }
})

test('power pins, unknown pins and other boards are refused', () => {
  const map = board.load({ vendor: 'libre-computer', board: 'aml-s905x-cc' })
  assert.throws(() => board.findPin(map, '7J1-1'), /3\.3V, not a GPIO/)
  assert.throws(() => board.findPin(map, '7J1-41'), /has no pin/)
  for (const b of ['aml-s905x-cc', 'aml-s905x-cc-v2', 'aml-s905x-cc-v3']) {
    assert.throws(() => board.findPin(board.load({ vendor: 'libre-computer', board: b }), '7J1-15'), /takes the board down/)
  }
  assert.throws(() => board.load({ vendor: 'Raspberry Pi', board: 'x' }), /not a Libre Computer board/)
  assert.throws(() => board.load({ vendor: 'libre-computer', board: '../../etc' }), /not a Libre Computer board/)
})

test('without DMI the device tree names the board', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lc-gpio-'))
  t.after(() => fs.rmSync(dir, { recursive: true }))
  const file = path.join(dir, 'compatible')
  const none = () => ''
  const tree = (...names) => { fs.writeFileSync(file, names.join('\0') + '\0'); return board.detect({}, none, file) }
  assert.deepStrictEqual(tree('libretech,aml-s905d3-cc', 'amlogic,sm1'), { vendor: 'libre-computer', board: 'aml-s905d3-cc' })
  assert.strictEqual(board.load(tree('libretech,roc-rk3328-cc-v2', 'libretech,roc-rk3328-cc', 'rockchip,rk3328')).board, 'roc-rk3328-cc-v2')
  assert.throws(() => board.load(tree('raspberrypi,4-model-b', 'brcm,bcm2711')), /cannot tell which board/)
  assert.throws(() => board.load(tree('libretech,../../etc')), /not a Libre Computer board/)
  assert.throws(() => board.load(board.detect({}, none, path.join(dir, 'absent'))), /cannot tell which board/)
  // DMI, when there is one, decides: on a carrier it is the only one that knows.
  const dmi = k => ({ board_vendor: 'libre-computer', board_name: 'aml-s905x-cc' })[k]
  assert.strictEqual(board.detect({}, dmi, file).board, 'aml-s905x-cc')
})

test('input: start level, changes, repeats, close', async () => {
  const k = fakeKernel()
  const node = makeNode(start('aml-s905x-cc', k).types['lc-gpio-in'],
    { pin: '7J1-7', bias: 'up', debounce: 25, initial: true })
  assert.deepStrictEqual(
    [k.requests[0].p, k.requests[0].o, k.requests[0].debounce], ['/dev/gpiochip1', 98, 25000])
  assert.ok(k.requests[0].flags & gpio.FLAG.BIAS_PULL_UP)
  await new Promise(resolve => setImmediate(resolve)) // after the node's own, which sends the start level
  const line = [...k.held.values()][0]
  line.cb(1)
  line.cb(1)
  line.cb(0)
  assert.deepStrictEqual(node.sent.map(m => m.payload), [0, 1, 0])
  assert.strictEqual(node.sent[0].topic, 'gpio/7J1-7')
  node.emit('close')
  assert.strictEqual(k.held.size, 0)
  assert.deepStrictEqual(node.last, {}, 'input status must be cleared on close')
  line.cb(1)
  assert.strictEqual(node.sent.length, 3, 'message after close')
})

test('input: a pin with no interrupt is polled and debounced', async () => {
  const k = fakeKernel({ edges: 'ENXIO' })
  const node = makeNode(start('all-h3-cc-h3', k).types['lc-gpio-in'], { pin: '7J1-19', debounce: 40 })
  assert.match(node.last.text, /polling/)
  const line = [...k.held.values()][0]
  line.value = 1
  await sleep(15)
  line.value = 0
  await sleep(80)
  assert.strictEqual(node.sent.length, 0, 'a glitch shorter than the debounce time was sent')
  line.value = 1
  await sleep(120)
  assert.deepStrictEqual(node.sent.map(m => m.payload), [1])
  node.emit('close')
})

test('output: waits for a message, accepts switch words, refuses the rest', async () => {
  const k = fakeKernel()
  const node = makeNode(start('aml-s905x-cc', k).types['lc-gpio-out'], { pin: '7J1-11', initial: '' })
  assert.strictEqual(k.requests.length, 0, 'pin claimed before the first message')
  assert.deepStrictEqual(node.last, {}, 'empty-initial output must clear stale status on start')
  assert.strictEqual(await node.input('on'), undefined)
  assert.strictEqual(k.requests[0].value, 1, 'first level must be set as the pin turns to output')
  const line = [...k.held.values()][0]
  for (const [payload, level] of [[0, 0], [true, 1], ['off', 0], ['1', 1]]) {
    assert.strictEqual(await node.input(payload), undefined)
    assert.strictEqual(line.value, level)
  }
  for (const bad of [2, null, undefined, 'maybe', {}, '']) {
    assert.ok(await node.input(bad) instanceof Error)
    assert.strictEqual(line.value, 1)
  }
  node.emit('close')
  assert.strictEqual(k.held.size, 0)
  assert.deepStrictEqual(node.last, {}, 'status must be cleared on close')
})

test('a pin in use is named, and the flow keeps running', () => {
  const k = fakeKernel()
  const RED = start('aml-s905x-cc', k)
  makeNode(RED.types['lc-gpio-out'], { pin: '7J1-11', initial: '0' })
  const second = makeNode(RED.types['lc-gpio-in'], { pin: '7J1-11' })
  assert.match(second.errors[0], /pin 7J1-11 is already in use by "other"/)
  second.emit('close')
})

test('active overlays: enabled at runtime or merged at boot', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lc-gpio-'))
  t.after(() => fs.rmSync(dir, { recursive: true }))
  for (const [name, status] of [['i2c-ao', 'applied'], ['spi-cc-1cs', 'unapplied']]) {
    fs.mkdirSync(path.join(dir, name))
    fs.writeFileSync(path.join(dir, name, 'status'), status + '\n')
  }
  const merged = path.join(dir, 'merged')
  fs.writeFileSync(merged, 'uart-a\0w1-gpio:pin=11\0')
  const names = overlays.active({ configfs: dir, merged })
  assert.deepStrictEqual(names, ['uart-a', 'w1-gpio:pin=11', 'i2c-ao'])
  const none = path.join(dir, 'absent')
  assert.deepStrictEqual(overlays.active({ configfs: none, merged: none }), [])

  const used = overlays.users(board.load({ vendor: 'libre-computer', board: 'aml-s905x-cc' }), names)
  assert.deepStrictEqual(used.get('7J1-3'), ['i2c-ao'])
  assert.deepStrictEqual(used.get('7J1-11'), ['w1-gpio:pin=11'])
  assert.strictEqual(used.get('7J1-19'), undefined)
  // A board with no rpi-header ignores bare pin=N rather than inventing "null-N".
  const noHdr = overlays.users({ rpiHeader: null, overlayPins: new Map() }, ['w1-gpio:pin=11'])
  assert.strictEqual(noHdr.size, 0)
})

test('input: closes the handle if the initial read fails', () => {
  const k = fakeKernel()
  k.get = () => { throw Object.assign(new Error('EIO'), { code: 'EIO' }) }
  gpio.setBinding(k)
  const pin = board.findPin(board.load({ vendor: 'libre-computer', board: 'aml-s905x-cc' }), '7J1-7')
  assert.throws(() => new gpio.Input(pin, { onChange () {} }), /EIO/)
  assert.strictEqual(k.held.size, 0, 'handle leaked after get() threw')
})

test('a pin an overlay uses: named before it is taken, and still usable', async t => {
  t.mock.method(overlays, 'users', () => new Map([['7J1-3', ['i2c-ao']]]))
  const k = fakeKernel()
  const RED = start('aml-s905x-cc', k)
  const out = makeNode(RED.types['lc-gpio-out'], { pin: '7J1-3', initial: '' })
  assert.match(out.warnings[0], /7J1-3 is used by the overlay i2c-ao/)
  assert.strictEqual(k.requests.length, 0, 'pin claimed before the warning')
  assert.strictEqual(await out.input(1), undefined)
  assert.strictEqual(out.warnings.length, 1)
  assert.deepStrictEqual(out.last, { fill: 'yellow', shape: 'dot', text: '1 (overlay i2c-ao)' })
  const free = makeNode(RED.types['lc-gpio-in'], { pin: '7J1-13' })
  assert.deepStrictEqual(free.warnings, [])
  let body
  RED.routes['/libre-computer/pins']({}, { json: b => { body = b } })
  assert.deepStrictEqual(body.pins.find(p => p.id === '7J1-3').overlays, ['i2c-ao'])
  out.emit('close')
  free.emit('close')
})

test('every overlay pin is a pin of its board', () => {
  let seen = 0
  for (const b of BOARDS) {
    const map = board.load({ vendor: 'libre-computer', board: b })
    const headers = new Set(map.pins.map(p => p.header))
    for (const [name, ids] of map.overlayPins) {
      seen++
      // Revisions share overlays, so one may name a header (9J1) that this revision lacks.
      for (const id of ids.filter(id => headers.has(id.split('-')[0]))) {
        assert.ok(map.pins.some(p => p.id === id), `${b} ${name} ${id}`)
      }
    }
  }
  assert.ok(seen > 300, `only ${seen} overlays`)
})

test('the editor gets the board and its pins, or the reason there are none', () => {
  let body
  start('aml-s905x-cc', fakeKernel()).routes['/libre-computer/pins']({}, { json: b => { body = b } })
  assert.strictEqual(body.board, 'aml-s905x-cc')
  assert.ok(body.pins.some(p => p.id === '7J1-40' && p.gpio))
  start('no-such-board', fakeKernel()).routes['/libre-computer/pins']({}, { json: b => { body = b } })
  assert.match(body.error, /no pin map/)
})
