// Title badge + Notification API wiring for the coordinator inbox (bd-9bm07g).
//
//   node --test apps/wardmast_web/test/js/attention_notifier_test.mjs

import test from "node:test"
import assert from "node:assert/strict"

import {
  AttentionNotifier,
  applyTitleBadge,
  parseItems,
  permissionState
} from "../../assets/js/attention_notifier.mjs"

function fakeEnv({hidden = true, permission = "default"} = {}) {
  const notes = []
  const favicons = []
  const doc = {
    hidden,
    title: "Wardmast",
    listeners: {},
    addEventListener(n, f) {
      this.listeners[n] = f
    },
    removeEventListener(n) {
      delete this.listeners[n]
    }
  }
  class FakeNotification {
    static permission = permission
    static requested = 0
    static requestPermission() {
      FakeNotification.requested++
      FakeNotification.permission = "granted"
      return Promise.resolve("granted")
    }
    constructor(title, opts) {
      notes.push({title, opts})
    }
  }
  const env = {doc, Notification: FakeNotification, setFavicon: (b) => favicons.push(b)}
  return {env, doc, notes, favicons, FakeNotification}
}

function mount(env, items, extra = {}) {
  const el = {
    dataset: {items: JSON.stringify(items), loaded: "true"},
    querySelector: () => null,
    ...extra
  }
  const hook = Object.create(AttentionNotifier)
  hook.el = el
  hook.env = env
  hook.mounted()
  return {hook, el}
}

test("applyTitleBadge prefixes and strips idempotently", () => {
  const doc = {title: "Board"}
  applyTitleBadge(doc, 3)
  assert.equal(doc.title, "(3) Board")
  applyTitleBadge(doc, 4)
  assert.equal(doc.title, "(4) Board")
  applyTitleBadge(doc, 0)
  assert.equal(doc.title, "Board")
})

test("parseItems tolerates garbage; permissionState tolerates no API", () => {
  assert.deepEqual(parseItems("nope"), [])
  assert.deepEqual(parseItems(undefined), [])
  assert.equal(permissionState(undefined), "unsupported")
})

test("hidden tab + new item: badge and, when granted, a notification", () => {
  const t = fakeEnv({hidden: true, permission: "granted"})
  const {hook, el} = mount(t.env, [])
  el.dataset.items = JSON.stringify([{id: "1", title: "Review gate ready"}])
  hook.updated()
  assert.equal(t.doc.title, "(1) Wardmast")
  assert.equal(t.notes.length, 1)
  assert.match(t.notes[0].title, /Review gate ready/)
  assert.deepEqual(t.favicons.at(-1), 1)
})

test("never notifies without permission, but still badges", () => {
  const t = fakeEnv({hidden: true, permission: "default"})
  const {hook, el} = mount(t.env, [])
  el.dataset.items = JSON.stringify([{id: "1", title: "x"}])
  hook.updated()
  assert.equal(t.notes.length, 0)
  assert.equal(t.doc.title, "(1) Wardmast")
  assert.equal(t.FakeNotification.requested, 0)
})

test("visible tab: no badge, no notification", () => {
  const t = fakeEnv({hidden: false, permission: "granted"})
  const {hook, el} = mount(t.env, [])
  el.dataset.items = JSON.stringify([{id: "1", title: "x"}])
  hook.updated()
  assert.equal(t.notes.length, 0)
  assert.equal(t.doc.title, "Wardmast")
})

test("already-seen items do not re-notify; becoming visible clears badge", () => {
  const t = fakeEnv({hidden: true, permission: "granted"})
  const {hook, el} = mount(t.env, [{id: "1", title: "a"}])
  hook.updated()
  assert.equal(t.notes.length, 0)
  el.dataset.items = JSON.stringify([{id: "1", title: "a"}, {id: "2", title: "b"}])
  hook.updated()
  assert.equal(t.notes.length, 1)
  t.doc.hidden = false
  t.doc.listeners.visibilitychange()
  assert.equal(t.doc.title, "Wardmast")
  assert.deepEqual(t.favicons.at(-1), 0)
})

test("permission is requested only from the explicit enable click", () => {
  const t = fakeEnv({hidden: true, permission: "default"})
  let clickHandler
  const button = {addEventListener: (_n, f) => (clickHandler = f)}
  mount(t.env, [], {querySelector: () => button})
  assert.equal(t.FakeNotification.requested, 0)
  clickHandler({preventDefault() {}})
  assert.equal(t.FakeNotification.requested, 1)
})

test("first loaded snapshot is the baseline, not news", () => {
  const t = fakeEnv({hidden: true, permission: "granted"})
  const el = {dataset: {items: "[]", loaded: "false"}, querySelector: () => null}
  const hook = Object.create(AttentionNotifier)
  hook.el = el
  hook.env = t.env
  hook.mounted()
  el.dataset.loaded = "true"
  el.dataset.items = JSON.stringify([{id: "a", title: "a"}, {id: "b", title: "b"}])
  hook.updated()
  assert.equal(t.notes.length, 0)
  assert.equal(t.doc.title, "Wardmast")
  el.dataset.items = JSON.stringify([
    {id: "a", title: "a"},
    {id: "b", title: "b"},
    {id: "c", title: "c"}
  ])
  hook.updated()
  assert.equal(t.notes.length, 1)
  assert.equal(t.doc.title, "(1) Wardmast")
})

test("enable click does nothing once permission is decided", () => {
  const t = fakeEnv({hidden: true, permission: "granted"})
  let clickHandler
  const button = {addEventListener: (_n, f) => (clickHandler = f), setAttribute() {}}
  mount(t.env, [], {querySelector: () => button})
  clickHandler({preventDefault() {}})
  assert.equal(t.FakeNotification.requested, 0)
})
