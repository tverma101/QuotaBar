import { useCallback, useEffect, useState } from "react"

/** Cursor spotlight via --mx/--my. No panel tilt/scale — that warped the window. */
export function useMotionPointer(enabled: boolean) {
  const [node, setNode] = useState<HTMLDivElement | null>(null)
  const ref = useCallback((el: HTMLDivElement | null) => {
    setNode(el)
  }, [])

  useEffect(() => {
    const el = node
    if (!el) return

    const reset = () => {
      el.style.setProperty("--mx", "0.5")
      el.style.setProperty("--my", "0.5")
      el.style.removeProperty("--tilt-x")
      el.style.removeProperty("--tilt-y")
      el.style.removeProperty("--panel-scale")
    }

    if (!enabled) {
      reset()
      return
    }

    // The pointer glow fires on every pointer move. Reading layout each time
    // forces a synchronous layout flush, so measure once until the panel
    // resizes or the pointer re-enters after a leave.
    let box: DOMRect | null = null
    const invalidateBox = () => {
      box = null
    }
    const onMove = (event: PointerEvent) => {
      box ??= el.getBoundingClientRect()
      if (box.width <= 0 || box.height <= 0) return
      const x = Math.min(1, Math.max(0, (event.clientX - box.left) / box.width))
      const y = Math.min(1, Math.max(0, (event.clientY - box.top) / box.height))
      el.style.setProperty("--mx", x.toFixed(3))
      el.style.setProperty("--my", y.toFixed(3))
    }
    const onLeave = () => {
      invalidateBox()
      reset()
    }

    el.addEventListener("pointermove", onMove)
    el.addEventListener("pointerleave", onLeave)
    el.addEventListener("pointerenter", invalidateBox)
    const observer = typeof ResizeObserver !== "undefined" ? new ResizeObserver(invalidateBox) : null
    observer?.observe(el)
    reset()
    return () => {
      observer?.disconnect()
      el.removeEventListener("pointermove", onMove)
      el.removeEventListener("pointerleave", onLeave)
      el.removeEventListener("pointerenter", invalidateBox)
      reset()
    }
  }, [enabled, node])

  return ref
}
