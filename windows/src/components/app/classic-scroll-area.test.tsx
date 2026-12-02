import { act, fireEvent, render } from "@testing-library/react"
import { createRef } from "react"
import { afterEach, expect, it, vi } from "vitest"
import { ClassicScrollArea } from "@/components/app/classic-scroll-area"

afterEach(() => vi.unstubAllGlobals())

it("changes only the fade at the scroll edge without reading scroll metrics", () => {
  const observe = vi.fn()
  const disconnect = vi.fn()
  let notify = (_ratio: number) => {}
  const Observer = vi.fn(function (callback: IntersectionObserverCallback) {
    const observer = { observe, disconnect }
    notify = (ratio) => callback(
      [{ intersectionRatio: ratio } as IntersectionObserverEntry],
      observer as unknown as IntersectionObserver,
    )
    return observer
  })
  vi.stubGlobal("IntersectionObserver", Observer)
  const ScrollContent = vi.fn(() => <article>Provider</article>)
  const scrollRef = createRef<HTMLDivElement>()
  const { container, unmount } = render(
    <ClassicScrollArea scrollRef={scrollRef}>
      <ScrollContent />
    </ClassicScrollArea>,
  )
  const scroll = scrollRef.current!
  const fade = container.querySelector(".app-scroll-fade")
  expect(Observer).toHaveBeenCalledWith(expect.any(Function), {
    root: scroll, threshold: 1, rootMargin: "0px 0px 1px",
  })
  expect(observe).toHaveBeenCalledWith(scroll.lastElementChild)
  const metrics = vi.fn(() => 500)
  for (const key of ["scrollHeight", "clientHeight", "scrollTop"]) {
    Object.defineProperty(scroll, key, { get: metrics })
  }

  act(() => notify(0))
  expect(fade).toHaveClass("opacity-100")
  for (let step = 0; step < 8; step += 1) fireEvent.scroll(scroll)
  act(() => notify(1))
  expect(fade).toHaveClass("opacity-0")
  expect(ScrollContent).toHaveBeenCalledTimes(1)
  expect(metrics).toHaveBeenCalledTimes(0)

  unmount()
  expect(disconnect).toHaveBeenCalledTimes(1)
})
