import { act, renderHook, waitFor } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"

const {
  currentMonitorMock,
  getCurrentWindowMock,
  invokeMock,
  isTauriMock,
  listenMock,
} = vi.hoisted(() => ({
  invokeMock: vi.fn(),
  isTauriMock: vi.fn(),
  listenMock: vi.fn(),
  getCurrentWindowMock: vi.fn(),
  currentMonitorMock: vi.fn(),
}))

vi.mock("@tauri-apps/api/core", () => ({
  invoke: invokeMock,
  isTauri: isTauriMock,
}))

vi.mock("@tauri-apps/api/event", () => ({
  listen: listenMock,
}))

vi.mock("@tauri-apps/api/window", () => ({
  getCurrentWindow: getCurrentWindowMock,
  currentMonitor: currentMonitorMock,
  PhysicalSize: class PhysicalSize {
    width: number
    height: number

    constructor(width: number, height: number) {
      this.width = width
      this.height = height
    }
  },
}))

import { naturalContentHeight, usePanel } from "@/hooks/app/use-panel"

describe("usePanel", () => {
  beforeEach(() => {
    invokeMock.mockReset()
    isTauriMock.mockReset()
    listenMock.mockReset()
    getCurrentWindowMock.mockReset()
    currentMonitorMock.mockReset()

    isTauriMock.mockReturnValue(true)
    invokeMock.mockResolvedValue(undefined)
    listenMock.mockResolvedValue(vi.fn())
    currentMonitorMock.mockResolvedValue(null)
    getCurrentWindowMock.mockReturnValue({ setSize: vi.fn().mockResolvedValue(undefined) })
  })

  it("handles tray show-about event", async () => {
    const setShowAbout = vi.fn()
    const callbacks = new Map<string, (event: { payload: unknown }) => void>()

    listenMock.mockImplementation(async (event: string, callback: (event: { payload: unknown }) => void) => {
      callbacks.set(event, callback)
      return vi.fn()
    })

    renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView: vi.fn(),
        showAbout: false,
        setShowAbout,
        displayPlugins: [],
      })
    )

    await waitFor(() => {
      expect(listenMock).toHaveBeenCalledTimes(3)
    })

    act(() => {
      callbacks.get("tray:show-about")?.({ payload: null })
    })

    expect(setShowAbout).toHaveBeenCalledWith(true)
  })

  it("cleans first listener if hook unmounts before setup resolves", async () => {
    const unlistenNavigate = vi.fn()
    let resolveNavigate: ((value: () => void) => void) | null = null

    listenMock
      .mockImplementationOnce(
        () =>
          new Promise((resolve) => {
            resolveNavigate = resolve
          })
      )
      .mockResolvedValue(vi.fn())

    const { unmount } = renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView: vi.fn(),
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [],
      })
    )

    unmount()
    resolveNavigate?.(unlistenNavigate)

    await waitFor(() => {
      expect(unlistenNavigate).toHaveBeenCalledTimes(1)
    })
  })

  it("cleans second listener if hook unmounts between listener registrations", async () => {
    const unlistenNavigate = vi.fn()
    const unlistenShowAbout = vi.fn()
    let resolveShowAbout: ((value: () => void) => void) | null = null

    listenMock
      .mockResolvedValueOnce(unlistenNavigate)
      .mockImplementationOnce(
        () =>
          new Promise((resolve) => {
            resolveShowAbout = resolve
          })
      )

    const { unmount } = renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView: vi.fn(),
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [],
      })
    )

    await waitFor(() => {
      expect(listenMock).toHaveBeenCalledTimes(2)
    })

    unmount()
    resolveShowAbout?.(unlistenShowAbout)

    await waitFor(() => {
      expect(unlistenShowAbout).toHaveBeenCalledTimes(1)
    })
  })

  it("logs a listener registration failure instead of rejecting", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    listenMock
      .mockResolvedValueOnce(vi.fn())
      .mockRejectedValueOnce(new Error("listeners unavailable"))

    renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView: vi.fn(),
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [],
      })
    )

    await waitFor(() => {
      expect(errorSpy).toHaveBeenCalledWith(
        "Failed to register panel listeners:",
        expect.any(Error),
      )
    })
    errorSpy.mockRestore()
  })

  it("switches views with Cmd+Arrow navigation", () => {
    const setActiveView = vi.fn()

    const firstHook = renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView,
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [
          {
            meta: { id: "a" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
          {
            meta: { id: "b" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
        ],
      })
    )

    act(() => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", metaKey: true }))
    })

    expect(setActiveView).toHaveBeenCalledWith("a")

    firstHook.unmount()
    setActiveView.mockClear()

    const secondHook = renderHook(() =>
      usePanel({
        activeView: "b",
        setActiveView,
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [
          {
            meta: { id: "a" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
          {
            meta: { id: "b" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
        ],
      })
    )

    act(() => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", metaKey: true }))
    })

    expect(setActiveView).toHaveBeenCalledWith("home")
    secondHook.unmount()
  })

  it("ignores Cmd+Arrow navigation from editable targets", () => {
    const setActiveView = vi.fn()
    const { result } = renderHook(() =>
      usePanel({
        activeView: "a",
        setActiveView,
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [
          {
            meta: { id: "a" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
        ],
      })
    )

    const textbox = document.createElement("div")
    textbox.setAttribute("role", "textbox")
    document.body.appendChild(textbox)

    act(() => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", metaKey: true, bubbles: true }))
    })

    expect(setActiveView).toHaveBeenCalledWith("home")

    setActiveView.mockClear()

    act(() => {
      textbox.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", metaKey: true, bubbles: true }))
    })

    expect(setActiveView).not.toHaveBeenCalled()
    document.body.removeChild(textbox)
    expect(result.current.containerRef.current).toBeNull()
  })

  it("skips settings when navigating with Cmd+Arrow", () => {
    const setActiveView = vi.fn()

    renderHook(() =>
      usePanel({
        activeView: "settings",
        setActiveView,
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [
          {
            meta: { id: "a" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
          {
            meta: { id: "b" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
        ],
      })
    )

    act(() => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", metaKey: true }))
    })

    expect(setActiveView).toHaveBeenCalledWith("home")

    setActiveView.mockClear()

    act(() => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowUp", metaKey: true }))
    })

    expect(setActiveView).toHaveBeenCalledWith("b")
  })

  it("navigates providers with Ctrl+Arrow on Windows-style keyboards", () => {
    const setActiveView = vi.fn()
    renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView,
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [
          {
            meta: { id: "a" },
            data: null,
            loading: false,
            error: null,
            lastManualRefreshAt: null,
          } as any,
        ],
      })
    )

    act(() => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", ctrlKey: true }))
    })
    expect(setActiveView).toHaveBeenCalledWith("a")

    setActiveView.mockClear()
    act(() => {
      window.dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowDown", ctrlKey: true, metaKey: true })
      )
    })
    expect(setActiveView).not.toHaveBeenCalled()
  })

  it("focuses the panel container when the window regains focus", () => {
    const requestAnimationFrameSpy = vi
      .spyOn(window, "requestAnimationFrame")
      .mockImplementation((callback: FrameRequestCallback) => {
        callback(0)
        return 0
      })

    const { result } = renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView: vi.fn(),
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins: [],
      })
    )

    const container = document.createElement("div")
    container.tabIndex = -1
    document.body.appendChild(container)

    act(() => {
      result.current.containerRef.current = container
    })

    act(() => {
      window.dispatchEvent(new Event("focus"))
    })

    expect(container).toHaveFocus()

    document.body.removeChild(container)
    requestAnimationFrameSpy.mockRestore()
  })
})

describe("naturalContentHeight", () => {
  const rect = (top: number, bottom: number) => ({ top, bottom }) as DOMRect

  it("measures the content, not the stretched scroll viewport", () => {
    const scroll = document.createElement("div")
    const wrapper = document.createElement("div")
    const a = document.createElement("section")
    const b = document.createElement("section")
    wrapper.append(a, b)
    scroll.append(wrapper)
    Object.defineProperty(scroll, "scrollHeight", { value: 900 })
    wrapper.getBoundingClientRect = () => rect(40, 940)
    a.getBoundingClientRect = () => rect(40, 140)
    b.getBoundingClientRect = () => rect(140, 260.4)

    expect(naturalContentHeight(scroll)).toBe(221)
  })

  it("falls back to scrollHeight without a content wrapper", () => {
    const scroll = document.createElement("div")
    Object.defineProperty(scroll, "scrollHeight", { value: 512 })
    expect(naturalContentHeight(scroll)).toBe(512)
  })
})

// The jsdom ResizeObserver in test/setup.ts never calls back, which hides the
// pairing of the effect's explicit resize with the observer's initial
// delivery. This mock follows the browser contract: observe() queues one
// batched initial delivery, deliverNow() models a later size-change delivery.
class FaithfulResizeObserver {
  static latest: FaithfulResizeObserver | null = null
  private targets = new Set<Element>()
  private scheduled = false

  constructor(private callback: ResizeObserverCallback) {
    FaithfulResizeObserver.latest = this
  }

  observe(target: Element) {
    this.targets.add(target)
    if (!this.scheduled) {
      this.scheduled = true
      queueMicrotask(() => {
        this.scheduled = false
        if (this.targets.size > 0) {
          this.callback([], this as unknown as ResizeObserver)
        }
      })
    }
  }

  unobserve(target: Element) {
    this.targets.delete(target)
  }

  disconnect() {
    this.targets.clear()
  }

  deliverNow() {
    if (this.targets.size > 0) {
      this.callback([], this as unknown as ResizeObserver)
    }
  }
}

describe("usePanel resize coalescing", () => {
  const OriginalResizeObserver = globalThis.ResizeObserver
  let platform = "windows"
  const setSizeMock = vi.fn()
  const rafCallbacks = new Map<number, FrameRequestCallback>()
  let rafId = 0

  beforeEach(() => {
    platform = "windows"
    FaithfulResizeObserver.latest = null
    globalThis.ResizeObserver = FaithfulResizeObserver as unknown as typeof ResizeObserver
    rafCallbacks.clear()
    rafId = 0
    vi.spyOn(window, "requestAnimationFrame").mockImplementation((callback) => {
      rafId += 1
      rafCallbacks.set(rafId, callback)
      return rafId
    })
    vi.spyOn(window, "cancelAnimationFrame").mockImplementation((id) => {
      rafCallbacks.delete(id)
    })

    isTauriMock.mockReturnValue(true)
    listenMock.mockResolvedValue(vi.fn())
    currentMonitorMock.mockResolvedValue({ size: { width: 1440, height: 1000 } } as any)
    setSizeMock.mockReset()
    setSizeMock.mockResolvedValue(undefined)
    getCurrentWindowMock.mockReturnValue({ setSize: setSizeMock })
    invokeMock.mockImplementation(async (cmd: string) => {
      if (cmd === "get_platform") return platform
      if (cmd === "resize_panel") return 560
      return undefined
    })
  })

  afterEach(() => {
    globalThis.ResizeObserver = OriginalResizeObserver
    document.body.innerHTML = ""
  })

  function flushFrames() {
    const callbacks = [...rafCallbacks.values()]
    rafCallbacks.clear()
    for (const callback of callbacks) callback(0)
  }

  async function flushAsync() {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0))
    })
  }

  // chrome = container.offsetHeight (200) - scroll.offsetHeight (160) = 40,
  // so contentHeight = 40 + naturalContentHeight + 2.
  function buildFixture(childBottoms: number[]) {
    const container = document.createElement("div")
    const scroll = document.createElement("div")
    const wrapper = document.createElement("div")
    const children = childBottoms.map((bottom) => {
      const child = document.createElement("section")
      child.getBoundingClientRect = () => ({ top: 0, bottom }) as DOMRect
      return child
    })
    wrapper.append(...children)
    wrapper.getBoundingClientRect = () =>
      ({ top: 0, bottom: childBottoms[childBottoms.length - 1] ?? 0 }) as DOMRect
    scroll.append(wrapper)
    Object.defineProperty(container, "offsetHeight", { configurable: true, value: 200 })
    Object.defineProperty(container, "scrollHeight", { configurable: true, value: 200 })
    Object.defineProperty(scroll, "offsetHeight", { configurable: true, value: 160 })
    document.body.append(container)
    return { container, scroll, children }
  }

  // Mount with empty plugins, attach refs, then rebuild with a new
  // displayPlugins identity at the same layout — the resize effect re-runs.
  async function mountAndRebuild(container: HTMLElement, scroll: HTMLElement) {
    let displayPlugins: any[] = []
    const hook = renderHook(() =>
      usePanel({
        activeView: "home",
        setActiveView: vi.fn(),
        showAbout: false,
        setShowAbout: vi.fn(),
        displayPlugins,
      })
    )
    hook.result.current.containerRef.current = container as any
    hook.result.current.scrollRef.current = scroll as any
    displayPlugins = [{ meta: { id: "a" } }]
    hook.rerender()
    await flushAsync()
    flushFrames()
    await flushAsync()
    return hook
  }

  function resizePanelHeights(): number[] {
    return invokeMock.mock.calls
      .filter((call: any[]) => call[0] === "resize_panel")
      .map((call: any[]) => call[1].height)
  }

  it("sends one resize_panel per effect run on Windows, not explicit plus initial delivery", async () => {
    const { container, scroll, children } = buildFixture([100, 180])
    await mountAndRebuild(container, scroll)

    // Explicit resize + observer initial delivery measure the same layout
    // (chrome 40 + natural 180 + 2): exactly one native resize.
    expect(resizePanelHeights()).toEqual([222])

    // A later delivery at the same height sends nothing new.
    await act(async () => {
      FaithfulResizeObserver.latest?.deliverNow()
    })
    flushFrames()
    await flushAsync()
    expect(resizePanelHeights()).toEqual([222])

    // A real height change (child grows 180 -> 260) still resizes once.
    children[1]!.getBoundingClientRect = () => ({ top: 0, bottom: 260 }) as DOMRect
    await act(async () => {
      FaithfulResizeObserver.latest?.deliverNow()
    })
    flushFrames()
    await flushAsync()
    expect(resizePanelHeights()).toEqual([222, 302])
  })

  it("sends one setSize per effect run on macOS, and resends when the height changes", async () => {
    platform = "macos"
    const { container, scroll } = buildFixture([100, 180])
    await mountAndRebuild(container, scroll)

    expect(setSizeMock).toHaveBeenCalledTimes(1)
    expect(setSizeMock.mock.calls[0]![0]).toMatchObject({ width: 320, height: 200 })

    Object.defineProperty(container, "scrollHeight", { configurable: true, value: 300 })
    await act(async () => {
      FaithfulResizeObserver.latest?.deliverNow()
    })
    flushFrames()
    await flushAsync()
    expect(setSizeMock).toHaveBeenCalledTimes(2)
    expect(setSizeMock.mock.calls[1]![0]).toMatchObject({ width: 320, height: 300 })
  })

  it("does not resize the native window on Linux", async () => {
    platform = "linux"
    const { container, scroll } = buildFixture([100, 180])
    await mountAndRebuild(container, scroll)

    expect(resizePanelHeights()).toEqual([])
    expect(setSizeMock).not.toHaveBeenCalled()
  })
})
