#!/usr/bin/env node
/**
 * Adds the wheel -> "滑动变祖" skin bridge to an installed copy of
 * @leon___/dsh-client-liang-intensity-skin.
 *
 * The skin swaps a single <img> at each portrait anchor level and has no
 * cross-fade, so a continuously driven slider still shows hard image swaps.
 * This snippet (a) drives the native range input through the wheel gesture and
 * (b) keeps the previous portrait as a fading overlay for a soft cross-fade.
 *
 * Idempotent. Re-run after a skin update.
 */
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'

const MARKER = '/* harness-light-wheel-bridge:patch:v2 */'

const SNIPPET = `
;(function () {
  ${MARKER}
  if (globalThis.__harnessLightWheelBridge) return
  globalThis.__harnessLightWheelBridge = 'patch'
  var ROUTE = '/harness-light/wheel-anim'
  var MAX_FRAME = 240
  var POLL_MS = 40
  var VALIDATE_MS = 90
  var seq = 0
  var raf = 0
  var timer = 0
  var settle = 0

  // The skin has no cross-fade: keep the previous portrait as an overlay and
  // fade it out over the newly inserted one.
  function installCrossfade() {
    if (globalThis.__harnessLightCrossfade) return
    globalThis.__harnessLightCrossfade = true
    var backdrop = null
    var observer = null
    var current = null
    function attach(el) {
      if (observer) observer.disconnect()
      backdrop = el
      current = el.querySelector('img.liang-skin-sequence-frame')
      observer = new MutationObserver(function () {
        var img = el.querySelector('img.liang-skin-sequence-frame')
        if (!img || img === current) return
        var previous = current
        current = img
        if (!previous || !previous.src || previous.src === img.src) return
        var ghost = previous.cloneNode(true)
        ghost.style.transition = 'opacity 160ms linear'
        ghost.style.opacity = '1'
        ghost.style.pointerEvents = 'none'
        el.appendChild(ghost)
        requestAnimationFrame(function () { ghost.style.opacity = '0' })
        setTimeout(function () { ghost.remove() }, 220)
      })
      observer.observe(el, { childList: true })
    }
    function scan() {
      var el = document.querySelector('.liang-skin-backdrop')
      if (el && el !== backdrop) attach(el)
    }
    var scanTimer = setInterval(scan, 500)
    scan()
    globalThis.addEventListener('beforeunload', function () {
      clearInterval(scanTimer)
      if (observer) observer.disconnect()
    })
  }

  function findInput() {
    return document.querySelector('input.liang-effort-control__range')
  }
  function setNativeValue(el, value) {
    var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')
    if (setter && setter.set) setter.set.call(el, String(value))
    else el.value = String(value)
    el.dispatchEvent(new Event('input', { bubbles: true }))
  }
  function animate(anim) {
    var el = findInput()
    if (!el) return
    var from = Number(anim.from) || 0
    var to = Number(anim.to) || 0
    var duration = Math.max(200, Number(anim.durationMs) || 800)
    var startedAt = performance.now()
    cancelAnimationFrame(raf)
    clearTimeout(settle)
    function step(now) {
      var t = Math.min(1, (now - startedAt) / duration)
      // Linear on purpose: an eased curve makes the middle frames bunch up.
      var value = Math.round(from + (to - from) * t)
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
  installCrossfade()
  timer = setInterval(poll, POLL_MS)
  fetch(ROUTE + '?loaded=patch').catch(function () {})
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
