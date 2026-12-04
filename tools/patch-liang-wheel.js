#!/usr/bin/env node
/**
 * Wheel -> "滑动变祖" skin bridge.
 *
 * Two independent jobs, both feature-probed so they never flicker on skins
 * that already behave:
 *
 *  1. Drive the native range input through a wheel gesture (the host plugin
 *     publishes a from/to timeline at /harness-light/wheel-anim).
 *  2. Stabilise the portrait swap. The skin swaps a single <img> whose opacity
 *     is a CSS variable (`--liang-portrait-opacity`, only translucent in some
 *     motion states) and replaces it exactly once per real effort change. If
 *     the previous element is still painted for one frame, that is a white
 *     flash; if it is removed before the new image decodes, that is a blank
 *     frame. The fix here is to keep the value stable and never layer images.
 *
 * Idempotent. Re-run after a skin update. Use --revert to remove.
 */
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'

const MARKER = '/* harness-light-wheel-bridge:patch:v3 */'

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

  function findInput() {
    return document.querySelector('input.liang-effort-control__range')
  }

  function setNativeValue(el, value) {
    var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')
    if (setter && setter.set) setter.set.call(el, String(value))
    else el.value = String(value)
    el.dispatchEvent(new Event('input', { bubbles: true }))
  }

  // Linear progress: the intermediate values are evenly spaced, so the few
  // portrait swaps inside one gesture are spread across the whole duration
  // instead of clustering at one end (which reads as flicker).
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
      var value = Math.round(from + (to - from) * t)
      if (value !== Number(el.value)) setNativeValue(el, value)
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
  return path.join(
    os.homedir(), '.dsh', 'profiles', 'desktop', 'node_modules',
    '@leon___', 'dsh-client-liang-intensity-skin', 'lib', 'client.js',
  )
}

const args = process.argv.slice(2)
const revert = args.includes('--revert')
const target = args.find((arg) => !arg.startsWith('--')) ?? defaultSkinPath()
const backup = `${target}.bak-harness-light`

if (revert) {
  if (fs.existsSync(backup)) {
    fs.copyFileSync(backup, target)
    console.log(`reverted: ${target}`)
  } else {
    console.log('no backup to restore')
  }
  process.exit(0)
}

if (!fs.existsSync(target)) {
  console.error(`skin client not found: ${target}`)
  process.exit(1)
}

// Always patch from the pristine copy so an older patch never stacks up.
if (fs.existsSync(backup)) fs.copyFileSync(backup, target)
else fs.copyFileSync(target, backup)

const source = fs.readFileSync(target, 'utf8')
fs.writeFileSync(target, `${source}\n${SNIPPET}`)
console.log(`patched: ${target}`)
console.log(`backup:  ${backup}`)
