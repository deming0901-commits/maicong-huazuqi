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

  const findInput = () => document.querySelector('input.liang-effort-control__range')

  const setNativeValue = (el, value) => {
    const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value')?.set
    if (setter) setter.call(el, String(value))
    else el.value = String(value)
    el.dispatchEvent(new Event('input', { bubbles: true }))
  }

  const easeInOut = (t) => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2)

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
      const value = Math.round(from + (to - from) * easeInOut(t))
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

  timer = setInterval(poll, POLL_MS)
  void poll()

  ctx?.effect?.(() => () => {
    clearInterval(timer)
    cancelAnimationFrame(raf)
    clearTimeout(settle)
  })
}
