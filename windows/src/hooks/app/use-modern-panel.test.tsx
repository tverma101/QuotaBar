import { act, fireEvent, render, renderHook, screen } from "@testing-library/react"
import { createRef, useRef } from "react"
import { beforeEach, expect, it, vi } from "vitest"
import { useModernPanel } from "@/hooks/app/use-modern-panel"

const { invokeMock, isTauriMock, listenMock } = vi.hoisted(() => ({
  invokeMock: vi.fn(),
  isTauriMock: vi.fn(),
  listenMock: vi.fn(),
}))

vi.mock("@tauri-apps/api/core", () => ({ isTauri: isTauriMock, invoke: invokeMock }))
vi.mock("@tauri-apps/api/event", () => ({ listen: listenMock }))

beforeEach(() => {
  isTauriMock.mockReturnValue(false)
  listenMock.mockResolvedValue(vi.fn())
  invokeMock.mockResolvedValue(undefined)
})

it("provides Customize and undo shortcuts without overriding input or dialog controls", () => {
  const onUndo = vi.fn()
  const onCustomizeShortcut = vi.fn()
  const onBack = vi.fn()
  const onHome = vi.fn()
  const onOpenHistory = vi.fn()
  const onOpenSpeed = vi.fn()
  const onRefresh = vi.fn()
  const onQuickActions = vi.fn()
  renderHook(() => useModernPanel({
    panelRef: createRef(), contentRef: createRef(), screenKey: "customize",
    canGoBack: true, showAbout: false, onBack, onHome, onOpenHistory, onOpenSpeed, onRefresh, onQuickActions, onOpenSettings: vi.fn(),
    onShowAbout: vi.fn(), onUndo, onCustomizeShortcut,
  }))
  render(<><input aria-label="Account Label" /><button type="button">Open Provider</button>
    <div role="alertdialog"><button type="button">Cancel</button></div></>)

  fireEvent.keyDown(document.body, { key: "Enter" })
  fireEvent.keyDown(document.body, { key: "z", ctrlKey: true })
  expect(onCustomizeShortcut).toHaveBeenCalledTimes(1)
  expect(onUndo).toHaveBeenCalledTimes(1)

  fireEvent.keyDown(screen.getByRole("textbox"), { key: "z", ctrlKey: true })
  fireEvent.keyDown(screen.getByRole("button", { name: "Open Provider" }), { key: "Enter" })
  fireEvent.keyDown(screen.getByRole("button", { name: "Cancel" }), { key: "Escape" })
  expect(onUndo).toHaveBeenCalledTimes(1)
  expect(onCustomizeShortcut).toHaveBeenCalledTimes(1)
  expect(onBack).not.toHaveBeenCalled()

  fireEvent.keyDown(screen.getByRole("textbox"), { key: "k", ctrlKey: true })
  fireEvent.keyDown(document.body, { key: "k", ctrlKey: true, shiftKey: true })
  fireEvent.keyDown(document.body, { key: "k", ctrlKey: true, isComposing: true })
  expect(onQuickActions).not.toHaveBeenCalled()
  fireEvent.keyDown(document.body, { key: "k", ctrlKey: true })
  expect(onQuickActions).toHaveBeenCalledOnce()
  for (const key of ["1", "2", "3", "r"]) fireEvent.keyDown(document.body, { key, ctrlKey: true })
  expect(onHome).toHaveBeenCalledTimes(1)
  expect(onOpenHistory).toHaveBeenCalledTimes(1)
  expect(onOpenSpeed).toHaveBeenCalledTimes(1)
  expect(onRefresh).toHaveBeenCalledTimes(1)
  fireEvent.keyDown(screen.getByRole("textbox"), { key: "3", ctrlKey: true })
  expect(onOpenSpeed).toHaveBeenCalledTimes(1)

  fireEvent.keyDown(document.body, { key: "Escape" })
  expect(onBack).toHaveBeenCalledTimes(1)
})

it("focuses the incoming heading and restores the opener when navigating back", () => {
  function Panel({ screenKey, depth }: { screenKey: string; depth: number }) {
    const panelRef = useRef<HTMLDivElement>(null)
    const contentRef = useRef<HTMLDivElement>(null)
    useModernPanel({
      panelRef, contentRef, screenKey, navigationDepth: depth,
      canGoBack: depth > 0, showAbout: false, onBack: vi.fn(), onHome: vi.fn(),
      onOpenSettings: vi.fn(), onShowAbout: vi.fn(), onUndo: vi.fn(), onCustomizeShortcut: vi.fn(),
    })
    return <div ref={panelRef}>
      {depth ? <h2 data-panel-screen-title tabIndex={-1}>Customize</h2> : null}
      <div><div key={screenKey} ref={contentRef} tabIndex={-1}>
        {!depth ? <button data-panel-focus-key="options">Options</button> : null}
      </div></div>
    </div>
  }
  const view = render(<Panel screenKey="dashboard" depth={0} />)
  screen.getByRole("button", { name: "Options" }).focus()
  view.rerender(<Panel screenKey="customize" depth={1} />)
  expect(screen.getByRole("heading", { name: "Customize" })).toHaveFocus()
  view.rerender(<Panel screenKey="dashboard" depth={0} />)
  expect(screen.getByRole("button", { name: "Options" })).toHaveFocus()
})

// The jsdom ResizeObserver in test/setup.ts never calls back, which hides the
// pairing of the effect's initial frame with the observer's first delivery
// measuring the same layout. This mock follows the browser contract.
class FaithfulResizeObserver {
  static latest: FaithfulResizeObserver | null = null
  private targets = new Set<Element>()

  constructor(private callback: ResizeObserverCallback) {
    FaithfulResizeObserver.latest = this
  }

  observe(target: Element) {
    this.targets.add(target)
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

it("sends one native resize per distinct height within an effect run", async () => {
  const OriginalResizeObserver = globalThis.ResizeObserver
  globalThis.ResizeObserver = FaithfulResizeObserver as unknown as typeof ResizeObserver
  FaithfulResizeObserver.latest = null

  const rafCallbacks = new Map<number, FrameRequestCallback>()
  let rafId = 0
  vi.spyOn(window, "requestAnimationFrame").mockImplementation((callback) => {
    rafId += 1
    rafCallbacks.set(rafId, callback)
    return rafId
  })
  vi.spyOn(window, "cancelAnimationFrame").mockImplementation((id) => {
    rafCallbacks.delete(id)
  })

  isTauriMock.mockReturnValue(true)
  invokeMock.mockImplementation(async (cmd: string) => {
    if (cmd === "get_platform") return "windows"
    if (cmd === "resize_panel") return 560
    return undefined
  })
  const resizeCalls = () =>
    invokeMock.mock.calls.filter(([cmd]) => cmd === "resize_panel")

  // chrome = panel.offsetHeight (200) - scroll.offsetHeight (160) = 40,
  // so the sent height is 40 + content.offsetHeight + 2.
  const panel = document.createElement("div")
  const scroll = document.createElement("div")
  const content = document.createElement("div")
  scroll.append(content)
  panel.append(scroll)
  scroll.scrollTo = vi.fn()
  Object.defineProperty(panel, "offsetHeight", { configurable: true, value: 200 })
  Object.defineProperty(scroll, "offsetHeight", { configurable: true, value: 160 })
  Object.defineProperty(content, "offsetHeight", { configurable: true, writable: true, value: 100 })
  document.body.append(panel)

  const panelRef = createRef<HTMLDivElement>()
  const contentRef = createRef<HTMLDivElement>()
  panelRef.current = panel
  contentRef.current = content

  const flushFrames = () => {
    const callbacks = [...rafCallbacks.values()]
    rafCallbacks.clear()
    for (const callback of callbacks) callback(0)
  }
  const flushAsync = async () => {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0))
    })
  }

  try {
    renderHook(() =>
      useModernPanel({
        panelRef, contentRef, screenKey: "home",
        canGoBack: false, showAbout: false, onBack: vi.fn(), onHome: vi.fn(),
        onOpenSettings: vi.fn(), onShowAbout: vi.fn(), onUndo: vi.fn(),
        onCustomizeShortcut: vi.fn(),
      })
    )

    // Initial scheduled frame sends the first size.
    flushFrames()
    await flushAsync()
    expect(resizeCalls()).toEqual([["resize_panel", { height: 142 }]])

    // Observer delivery at the same layout must not re-send.
    FaithfulResizeObserver.latest?.deliverNow()
    flushFrames()
    await flushAsync()
    expect(resizeCalls()).toHaveLength(1)

    // A real height change sends again.
    Object.defineProperty(content, "offsetHeight", { configurable: true, writable: true, value: 150 })
    FaithfulResizeObserver.latest?.deliverNow()
    flushFrames()
    await flushAsync()
    expect(resizeCalls()).toEqual([
      ["resize_panel", { height: 142 }],
      ["resize_panel", { height: 192 }],
    ])
  } finally {
    globalThis.ResizeObserver = OriginalResizeObserver
    panel.remove()
    vi.restoreAllMocks()
  }
})
