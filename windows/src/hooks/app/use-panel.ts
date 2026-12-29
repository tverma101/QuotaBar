import { useCallback, useEffect, useRef, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { listen } from "@tauri-apps/api/event"
import { getCurrentWindow, PhysicalSize, currentMonitor } from "@tauri-apps/api/window"
import type { ActiveView } from "@/components/side-nav"
import type { DisplayPluginState } from "@/hooks/app/use-app-plugin-views"

const PANEL_WIDTH = 320
const MAX_HEIGHT_FALLBACK_PX = 560
const MAX_HEIGHT_FRACTION_OF_MONITOR = 0.76

type UsePanelArgs = {
  activeView: ActiveView
  setActiveView: (view: ActiveView) => void
  showAbout: boolean
  setShowAbout: (value: boolean) => void
  displayPlugins: DisplayPluginState[]
}

function isEditableTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false

  if (target.isContentEditable) return true
  if (target.closest("input, textarea, select, [contenteditable='true'], [role='textbox']")) {
    return true
  }

  return false
}

/**
 * Height the scroll region's content needs, ignoring the min-height stretch of
 * its wrapper (scrollHeight never drops below the current viewport).
 */
export function naturalContentHeight(scroll: HTMLElement): number {
  const wrapper = scroll.firstElementChild
  if (!wrapper) return scroll.scrollHeight
  const top = wrapper.getBoundingClientRect().top
  let bottom = 0
  for (const child of Array.from(wrapper.children)) {
    bottom = Math.max(bottom, child.getBoundingClientRect().bottom - top)
  }
  return Math.ceil(bottom)
}

export function usePanel({
  activeView,
  setActiveView,
  showAbout,
  setShowAbout,
  displayPlugins,
}: UsePanelArgs) {
  const containerRef = useRef<HTMLDivElement>(null)
  const scrollRef = useRef<HTMLDivElement>(null)
  const [maxPanelHeightPx, setMaxPanelHeightPx] = useState<number | null>(null)
  const maxPanelHeightPxRef = useRef<number | null>(null)
  const focusContainer = useCallback(() => {
    window.requestAnimationFrame(() => {
      containerRef.current?.focus({ preventScroll: true })
    })
  }, [])

  useEffect(() => {
    const handleVisibilityChange = () => {
      if (!document.hidden) {
        focusContainer()
      }
    }

    window.addEventListener("focus", focusContainer)
    document.addEventListener("visibilitychange", handleVisibilityChange)

    return () => {
      window.removeEventListener("focus", focusContainer)
      document.removeEventListener("visibilitychange", handleVisibilityChange)
    }
  }, [focusContainer])

  useEffect(() => {
    if (!isTauri()) return
    invoke("init_panel").catch(console.error)
  }, [])

  useEffect(() => {
    if (!isTauri()) return
    if (showAbout) return

    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        invoke("hide_panel")
      }
    }

    document.addEventListener("keydown", handleKeyDown)
    return () => document.removeEventListener("keydown", handleKeyDown)
  }, [showAbout])

  useEffect(() => {
    if (!isTauri()) return
    let cancelled = false
    const unlisteners: (() => void)[] = []

    async function setup() {
      try {
        const u1 = await listen<string>("tray:navigate", (event) => {
          setActiveView(event.payload as ActiveView)
          focusContainer()
        })
        if (cancelled) {
          u1()
          return
        }
        unlisteners.push(u1)

        const u2 = await listen("tray:show-about", () => {
          setShowAbout(true)
          focusContainer()
        })
        if (cancelled) {
          u2()
          return
        }
        unlisteners.push(u2)

        // View and scroll reset on hide is shared by both layouts (usePanelHideReset).
        const u3 = await listen("panel:did-hide", () => {
          setShowAbout(false)
        })
        if (cancelled) {
          u3()
          return
        }
        unlisteners.push(u3)
      } catch (error) {
        console.error("Failed to register panel listeners:", error)
      }
    }

    void setup()

    return () => {
      cancelled = true
      for (const fn of unlisteners) fn()
    }
  }, [focusContainer, setActiveView, setShowAbout])

  useEffect(() => {
    if (showAbout) return

    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented) return
      // Cmd+Arrow on macOS, Ctrl+Arrow on Windows/Linux. The Windows key is
      // reserved by the OS, so accepting Ctrl keeps keyboard navigation usable.
      if ((!event.metaKey && !event.ctrlKey) || (event.metaKey && event.ctrlKey)) return
      if (event.altKey || event.shiftKey) return
      if (event.key !== "ArrowUp" && event.key !== "ArrowDown") return
      if (isEditableTarget(event.target)) return

      const views: ActiveView[] = ["home", ...displayPlugins.map((plugin) => plugin.meta.id)]
      if (views.length === 0) return

      let nextView: ActiveView | undefined

      if (activeView === "settings") {
        nextView = event.key === "ArrowUp" ? views[views.length - 1] : views[0]
      } else {
        const currentIndex = views.indexOf(activeView)
        if (currentIndex === -1) return
        const offset = event.key === "ArrowUp" ? -1 : 1
        nextView = views[(currentIndex + offset + views.length) % views.length]
      }

      if (!nextView || nextView === activeView) return

      event.preventDefault()
      setActiveView(nextView)
    }

    window.addEventListener("keydown", handleKeyDown)
    return () => window.removeEventListener("keydown", handleKeyDown)
  }, [activeView, displayPlugins, setActiveView, showAbout])

  useEffect(() => {
    if (!isTauri()) return
    const container = containerRef.current
    if (!container) return

    /** Linux/Windows: native resizable window — do not force outer `setSize` (it blocks user resize). */
    const platformRef = { current: null as string | null }
    let cancelled = false
    let frame = 0
    // Last sizes handed to the native window in this effect run. The explicit
    // resize below and the observer's initial delivery measure the same
    // layout, so a second same-size call is redundant native resize work.
    // Scoped to the run: the next run (view or plugin change) always sends
    // again, refreshing the backend height clamp and tray anchoring.
    let lastWindowsHeight: number | null = null
    let lastMacOSSize: { width: number; height: number } | null = null

    const resizeWindow = async () => {
      const factor = window.devicePixelRatio
      const width = Math.ceil(PANEL_WIDTH * factor)
      const desiredHeightLogical = Math.max(1, container.scrollHeight)

      if (platformRef.current === null) {
        try {
          platformRef.current = await invoke<string>("get_platform")
        } catch {
          platformRef.current = ""
        }
      }

      if (cancelled) return

      if (platformRef.current === "windows") {
        // Natural content height = fixed chrome (top bar + footer + padding) +
        // the scroll region's full content height. The backend clamps it with the
        // macOS panel rules, keeps the tray-side edge anchored and returns the
        // tallest height the work area allows.
        const scroll = scrollRef.current
        const chrome = container.offsetHeight - (scroll ? scroll.offsetHeight : 0)
        const contentHeight =
          chrome + (scroll ? naturalContentHeight(scroll) : container.scrollHeight) + 2
        if (contentHeight === lastWindowsHeight) return
        lastWindowsHeight = contentHeight
        try {
          const maxHeight = await invoke<number | null>("resize_panel", { height: contentHeight })
          if (typeof maxHeight === "number" && maxPanelHeightPxRef.current !== maxHeight) {
            maxPanelHeightPxRef.current = maxHeight
            setMaxPanelHeightPx(maxHeight)
          }
        } catch (error) {
          if (lastWindowsHeight === contentHeight) lastWindowsHeight = null
          console.error(error)
        }
        return
      }

      let maxHeightPhysical: number | null = null
      let maxHeightLogical: number | null = null

      try {
        const monitor = await currentMonitor()
        if (monitor) {
          maxHeightPhysical = Math.floor(monitor.size.height * MAX_HEIGHT_FRACTION_OF_MONITOR)
          maxHeightLogical = Math.floor(maxHeightPhysical / factor)
        }
      } catch {
        // fall through to fallback
      }

      if (maxHeightLogical === null) {
        const screenAvailHeight = Number(window.screen?.availHeight) || MAX_HEIGHT_FALLBACK_PX
        maxHeightLogical = Math.floor(screenAvailHeight * MAX_HEIGHT_FRACTION_OF_MONITOR)
        maxHeightPhysical = Math.floor(maxHeightLogical * factor)
      }

      if (cancelled) return

      if (maxPanelHeightPxRef.current !== maxHeightLogical) {
        maxPanelHeightPxRef.current = maxHeightLogical
        setMaxPanelHeightPx(maxHeightLogical)
      }

      // macOS undecorated popover: keep syncing outer window to content height + fixed width.
      if (platformRef.current !== "macos") {
        return
      }

      const desiredHeightPhysical = Math.ceil(desiredHeightLogical * factor)
      const height = Math.ceil(Math.min(desiredHeightPhysical, maxHeightPhysical!))

      if (lastMacOSSize?.width === width && lastMacOSSize.height === height) return
      const sentSize = { width, height }
      lastMacOSSize = sentSize

      try {
        const currentWindow = getCurrentWindow()
        await currentWindow.setSize(new PhysicalSize(width, height))
      } catch (e) {
        if (lastMacOSSize === sentSize) lastMacOSSize = null
        console.error("Failed to resize window:", e)
      }
    }

    resizeWindow()

    // Coalesce observer bursts into one resize per frame (same pattern as
    // useModernPanel); the explicit call above stays immediate so a hidden
    // panel is still sized before it is shown.
    const schedule = () => {
      cancelAnimationFrame(frame)
      frame = requestAnimationFrame(() => void resizeWindow())
    }
    const observer = new ResizeObserver(schedule)
    observer.observe(container)
    // The scroll region stretches to the window, so watch the content itself to
    // also catch it shrinking.
    const content = scrollRef.current?.firstElementChild
    if (content) {
      for (const child of Array.from(content.children)) observer.observe(child)
    }

    return () => {
      cancelled = true
      cancelAnimationFrame(frame)
      observer.disconnect()
    }
  }, [activeView, displayPlugins])

  return {
    containerRef,
    scrollRef,
    maxPanelHeightPx,
  }
}
