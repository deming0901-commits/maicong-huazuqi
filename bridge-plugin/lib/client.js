/**
 * Browser half of the wheel -> "滑动变祖" bridge.
 *
 * The host plugin exposes a tiny same-origin JSON route with the latest wheel
 * gesture. The skin renders a native range input whose `onInput` only previews
 * (it commits on pointerup), so this module can drive the portrait through the
 * intermediate frames and let the skin's own commit settle on the nearest real
 * effort.
 */
export const name = 'harness-light-bridge-client'
export const inject = []

const ROUTE = '/harness-light/wheel-anim'
const MAX_FRAME = 240
const POLL_MS = 40
const VALIDATE_MS = 90

export function apply(ctx) {
  if (globalThis.__harnessLightWheelBridge) return
  globalThis.__harnessLightWheelBridge = 'plugin'
  void fetch(ROUTE + '?loaded=plugin').catch(() => {})
  let seq = 0
  let raf = 0
  let timer = 0
  let settle = 0

  // The skin swaps a single <img> with no cross-fade; fade the previous one out
  // over the new one so the wheel-driven sequence reads as a smooth dissolve.
  const installCrossfade = () => {
    if (globalThis.__harnessLightCrossfade) return
    globalThis.__harnessLightCrossfade = true
    let backdrop = null
    let observer = null
    let current = null
    const attach = (el) => {
      if (observer) observer.disconnect()
      backdrop = el
      current = el.querySelector('img.liang-skin-sequence-frame')
      observer = new MutationObserver(() => {
        const img = el.querySelector('img.liang-skin-sequence-frame')
        if (!img || img === current) return
        const previous = current
        current = img
        if (!previous || !previous.src || previous.src === img.src) return
        const ghost = previous.cloneNode(true)
        ghost.style.transition = 'opacity 160ms linear'
        ghost.style.opacity = '1'
        ghost.style.pointerEvents = 'none'
        el.appendChild(ghost)
        requestAnimationFrame(() => { ghost.style.opacity = '0' })
        setTimeout(() => ghost.remove(), 220)
      })
      observer.observe(el, { childList: true })
    }
    const scan = () => {
      const el = document.querySelector('.liang-skin-backdrop')
      if (el && el !== backdrop) attach(el)
    }
    const scanTimer = setInterval(scan, 500)
    scan()
    globalThis.addEventListener('beforeunload', () => {
      clearInterval(scanTimer)
      if (observer) observer.disconnect()
    })
  }

  const findInput = () => document.querySelector('input.liang-effort-control__range')

  const setNativeValue = (el, value) => {
    const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')?.set
    if (setter) setter.call(el, String(value))
    else el.value = String(value)
    el.dispatchEvent(new Event('input', { bubbles: true }))
  }


  const animate = (anim) => {
    const el = findInput()
    if (!el) return
    const from = Number(anim.from) || 0
    const to = Number(anim.to) || 0
    const duration = Math.max(120, Number(anim.durationMs) || 420)
    const startedAt = performance.now()
    cancelAnimationFrame(raf)
    clearTimeout(settle)

    const step = (now) => {
      const t = Math.min(1, (now - startedAt) / duration)
      const value = Math.round(from + (to - from) * t)
      setNativeValue(el, Math.max(0, Math.min(MAX_FRAME, value)))
      if (t < 1) {
        raf = requestAnimationFrame(step)
      } else {
        setNativeValue(el, to)
        // Let the host's selection projection catch up, then end the synthetic
        // drag: the skin commits the nearest effort (usually a no-op) and
        // resumes following the host.
        settle = setTimeout(() => {
          try {
            el.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, pointerId: 1 }))
          } catch {}
        }, VALIDATE_MS)
      }
    }
    raf = requestAnimationFrame(step)
  }

  const poll = async () => {
    try {
      const response = await fetch(ROUTE, { cache: 'no-store' })
      if (!response.ok) return
      const anim = await response.json()
      if (!anim || !anim.seq || anim.seq === seq) return
      seq = anim.seq
      animate(anim)
    } catch {}
  }

  installCrossfade()
  timer = setInterval(poll, POLL_MS)
  void poll()

  ctx?.effect?.(() => () => {
    clearInterval(timer)
    cancelAnimationFrame(raf)
    clearTimeout(settle)
  })
}
