#!/usr/bin/env node
/**
 * Adds the wheel -> "滑动变祖" skin bridge to an installed copy of
 * @leon___/dsh-client-liang-intensity-skin.
 *
 * The skin renders a native <input type="range">; its `onInput` only previews
 * and commits on pointerup. The host plugin exposes a tiny JSON route with the
 * latest wheel gesture, and this snippet drives that input through the
 * intermediate frames.
 *
 * Idempotent. The skin bundle is re-appended after a skin update; rerun this.
 */
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'

const MARKER = '/* harness-light-wheel-bridge:patch */'

const SNIPPET = `
;(function () {
  ${MARKER}
  if (globalThis.__harnessLightWheelBridge) return
  globalThis.__harnessLightWheelBridge = 'patch'
  fetch(ROUTE + '?loaded=patch').catch(function () {})
  var ROUTE = '/harness-light/wheel-anim'
  var MAX_FRAME = 240
  var POLL_MS = 40
  var VALIDATE_MS = 90
  var seq = 0
  var raf = 0
  var timer = 0
  var settle = 0
  function findInput() {
    return document.querySelector('input.liang-effort-control__range')
  }
  function setNativeValue(el, value) {
    var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')
    if (setter && setter.set) setter.set.call(el, String(value))
    else el.value = String(value)
    el.dispatchEvent(new Event('input', { bubbles: true }))
  }
  function easeInOut(t) {
    return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2
  }
  function animate(anim) {
    var el = findInput()
    if (!el) return
    var from = Number(anim.from) || 0
    var to = Number(anim.to) || 0
    var duration = Math.max(120, Number(anim.durationMs) || 420)
    var startedAt = performance.now()
    cancelAnimationFrame(raf)
    clearTimeout(settle)
    function step(now) {
      var t = Math.min(1, (now - startedAt) / duration)
      var value = Math.round(from + (to - from) * easeInOut(t))
      setNativeValue(el, Math.max(0, Math.min(MAX_FRAME, value)))
      if (t < 1) {
        raf = requestAnimationFrame(step)
      } else {
        setNativeValue(el, to)
        settle = setTimeout(function () {
          try {
            el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, pointerId: 1 }))
          } catch (_) {}
        }, VALIDATE_MS)
      }
    }
    raf = requestAnimationFrame(step)
  }
  function poll() {
    fetch(ROUTE, { cache: 'no-store' })
      .then(function (response) { return response.ok ? response.json() : null })
      .then(function (anim) {
        if (!anim || !anim.seq || anim.seq === seq) return
        seq = anim.seq
        animate(anim)
      })
      .catch(function () {})
  }
  timer = setInterval(poll, POLL_MS)
  poll()
  globalThis.addEventListener('beforeunload', function () {
    clearInterval(timer)
    cancelAnimationFrame(raf)
    clearTimeout(settle)
  })
})();
`

function defaultSkinPath() {
  const profile = path.join(os.homedir(), '.dsh', 'profiles', 'desktop')
  return path.join(profile, 'node_modules', '@leon___', 'dsh-client-liang-intensity-skin', 'lib', 'client.js')
}

const target = process.argv[2] ?? defaultSkinPath()
if (!fs.existsSync(target)) {
  console.error(`skin client not found: ${target}`)
  process.exit(1)
}
const source = fs.readFileSync(target, 'utf8')
if (source.includes(MARKER)) {
  console.log(`already patched: ${target}`)
  process.exit(0)
}
const backup = `${target}.bak-harness-light`
if (!fs.existsSync(backup)) fs.copyFileSync(target, backup)
fs.writeFileSync(target, `${source}\n${SNIPPET}`)
console.log(`patched: ${target}`)
console.log(`backup:  ${backup}`)
