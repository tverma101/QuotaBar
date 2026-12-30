import { act, fireEvent, render } from "@testing-library/react"
import { describe, expect, it, vi } from "vitest"
import { useMotionPointer } from "@/hooks/app/use-motion-pointer"

function Probe({ enabled }: { enabled: boolean }) {
  const ref = useMotionPointer(enabled)
  return <div data-testid="host" ref={ref} />
}

describe("useMotionPointer", () => {
  it("writes --mx/--my only (no panel tilt/scale) and resets when disabled", () => {
    const { getByTestId, rerender } = render(<Probe enabled />)
    const host = getByTestId("host")
    host.getBoundingClientRect = () =>
      ({ left: 0, top: 0, width: 100, height: 100, right: 100, bottom: 100 }) as DOMRect

    fireEvent.pointerMove(host, { clientX: 80, clientY: 20 })
    expect(host.style.getPropertyValue("--mx")).toBe("0.800")
    expect(host.style.getPropertyValue("--my")).toBe("0.200")
    expect(host.style.getPropertyValue("--tilt-y")).toBe("")
    expect(host.style.getPropertyValue("--panel-scale")).toBe("")

    rerender(<Probe enabled={false} />)
    expect(host.style.getPropertyValue("--mx")).toBe("0.5")
    expect(host.style.getPropertyValue("--tilt-x")).toBe("")
  })

  it("measures the panel once across pointer moves and re-measures on enter or resize", () => {
    let resizeCallback: (() => void) | null = null
    const OriginalResizeObserver = globalThis.ResizeObserver
    globalThis.ResizeObserver = class {
      constructor(callback: ResizeObserverCallback) {
        resizeCallback = () => callback([], this as unknown as ResizeObserver)
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    } as unknown as typeof ResizeObserver

    try {
      const { getByTestId, unmount } = render(<Probe enabled />)
      const host = getByTestId("host")
      let left = 0
      const measure = vi.fn(() => ({
        left,
        top: 0,
        width: 100,
        height: 100,
        right: left + 100,
        bottom: 100,
      }) as DOMRect)
      host.getBoundingClientRect = measure

      fireEvent.pointerMove(host, { clientX: 20, clientY: 20 })
      fireEvent.pointerMove(host, { clientX: 80, clientY: 80 })
      expect(measure).toHaveBeenCalledTimes(1)
      expect(host.style.getPropertyValue("--mx")).toBe("0.800")
      expect(host.style.getPropertyValue("--my")).toBe("0.800")

      // A re-entry re-measures because the panel may have moved while closed.
      left = 50
      fireEvent.pointerEnter(host)
      fireEvent.pointerMove(host, { clientX: 100, clientY: 50 })
      expect(measure).toHaveBeenCalledTimes(2)
      expect(host.style.getPropertyValue("--mx")).toBe("0.500")

      // A resize drops the cached box.
      left = 0
      act(() => resizeCallback?.())
      fireEvent.pointerMove(host, { clientX: 30, clientY: 50 })
      expect(measure).toHaveBeenCalledTimes(3)
      expect(host.style.getPropertyValue("--mx")).toBe("0.300")
      unmount()
    } finally {
      globalThis.ResizeObserver = OriginalResizeObserver
    }
  })
})
