import { useAppUiStore } from "@/stores/app-ui-store"
import { useEffect, useRef, type RefObject } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { listen } from "@tauri-apps/api/event"

type UseModernPanelArgs = {
  panelRef: RefObject<HTMLDivElement | null>
  contentRef: RefObject<HTMLDivElement | null>
  /** Changes whenever the visible screen changes (resets scroll, re-measures). */
  screenKey: string
  canGoBack: boolean
  navigationDepth?: number
  showAbout: boolean
  onBack: () => void
  onHome: () => void
  onOpenHistory?: () => void
  onOpenSpeed?: () => void
  onQuickActions?: () => void
  quickActionsOpen?: boolean
  onRefresh?: () => void
  onOpenSettings: () => void
  onShowAbout: (show: boolean) => void
  onUndo: () => void
  onCustomizeShortcut: () => void
}

function isEditableTarget(target: EventTarget | null): boolean {
  return (
    target instanceof HTMLElement &&
    (target.isContentEditable || Boolean(target.closest("input, textarea, select, [contenteditable='true']")))
  )
}

/**
 * Panel behavior for the Modern layout, mirroring the macOS panel: Esc steps back
 * (then hides), Ctrl+, opens Settings, Ctrl+Q quits, closing returns to the
 * dashboard, and on Windows the window height follows the content.
 */
export function useModernPanel({
  panelRef,
  contentRef,
  screenKey,
  canGoBack,
  navigationDepth,
  showAbout,
  onBack,
  onHome,
  onOpenHistory,
  onOpenSpeed,
  onQuickActions,
  quickActionsOpen = false,
  onRefresh,
  onOpenSettings,
  onShowAbout,
  onUndo,
  onCustomizeShortcut,
}: UseModernPanelArgs) {
  const priorScreen = useRef({ key: screenKey, depth: navigationDepth ?? 0 })
  const focusByScreen = useRef(new Map<string, string>())
  const handlers = useRef({ onBack, onHome, onOpenSettings, onShowAbout, onUndo, onCustomizeShortcut, onOpenHistory, onOpenSpeed, onQuickActions, onRefresh })
  handlers.current = { onBack, onHome, onOpenSettings, onShowAbout, onUndo, onCustomizeShortcut, onOpenHistory, onOpenSpeed, onQuickActions, onRefresh }

  useEffect(() => {
    if (!isTauri()) return
    invoke("init_panel").catch(console.error)
  }, [])

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || showAbout || quickActionsOpen ||
          (event.target instanceof HTMLElement && event.target.closest("[role='menu'], [role='alertdialog'], [role='dialog']"))) return
      if (event.key === "Escape") {
        event.preventDefault()
        if (canGoBack) handlers.current.onBack()
        else if (isTauri()) invoke("hide_panel").catch(console.error)
        return
      }
      if (isEditableTarget(event.target)) return
      if (event.key === "Enter" && !event.ctrlKey && !event.altKey && !event.metaKey &&
          !(event.target instanceof HTMLElement && event.target.closest("button, a, [role='button']"))) {
        event.preventDefault()
        handlers.current.onCustomizeShortcut()
        return
      }
      if (!event.ctrlKey || event.altKey || event.metaKey) return
      const key = event.key.toLowerCase()
      const shortcuts: Record<string, (() => void) | undefined> = {
        "1": handlers.current.onHome,
        "2": handlers.current.onOpenHistory,
        "3": handlers.current.onOpenSpeed,
        r: handlers.current.onRefresh,
        k: handlers.current.onQuickActions,
      }
      const shortcut = Object.prototype.hasOwnProperty.call(shortcuts, key) ? shortcuts[key] : undefined
      if (!event.shiftKey && shortcut) {
        event.preventDefault()
        shortcut()
      } else if (event.key === ",") {
        event.preventDefault()
        handlers.current.onOpenSettings()
      } else if (event.key.toLowerCase() === "z" && !event.shiftKey) {
        event.preventDefault()
        handlers.current.onUndo()
      } else if (event.key.toLowerCase() === "q" && isTauri()) {
        event.preventDefault()
        invoke("quit_app").catch(console.error)
      }
    }
    document.addEventListener("keydown", onKeyDown)
    return () => document.removeEventListener("keydown", onKeyDown)
  }, [canGoBack, showAbout, quickActionsOpen])

  useEffect(() => {
    if (!isTauri()) return
    let cancelled = false
    const unlisteners: (() => void)[] = []
    const add = (promise: Promise<() => void>) =>
      promise
        .then((unlisten) => (cancelled ? unlisten() : unlisteners.push(unlisten)))
        .catch(console.error)

    add(
      listen<string>("tray:navigate", (event) => {
        if (event.payload === "settings") handlers.current.onOpenSettings()
        else handlers.current.onHome()
      }),
    )
    add(listen("tray:show-about", () => handlers.current.onShowAbout(true)))
    add(
      listen("panel:did-hide", () => {
        handlers.current.onShowAbout(false)
        if (useAppUiStore.getState().viewHolds === 0) handlers.current.onHome()
      }),
    )
    return () => {
      cancelled = true
      for (const unlisten of unlisteners) unlisten()
    }
  }, [])

  useEffect(() => {
    const content = contentRef.current
    if (content?.parentElement) content.parentElement.scrollTop = 0
    const panel = panelRef.current
    const depth = navigationDepth ?? 0
    const previous = priorScreen.current
    priorScreen.current = { key: screenKey, depth }
    if (!panel || previous.key === screenKey) return
    const restore = depth < previous.depth ? focusByScreen.current.get(screenKey) : undefined
    const opener = restore
      ? Array.from(panel.querySelectorAll<HTMLButtonElement>("button[data-panel-focus-key]"))
        .find((button) => button.dataset.panelFocusKey === restore && !button.disabled)
      : undefined
    if (opener) {
      // The prior control can be below the fold in a long provider list.
      opener.focus()
      return
    }
    // Switching views leaves focus on the tab that was pressed.
    if (document.activeElement?.closest('[aria-current="page"]')) return
    const destination = panel.querySelector<HTMLElement>("[data-panel-screen-title]") ?? content
    destination?.focus({ preventScroll: true })
  }, [screenKey, contentRef, panelRef, navigationDepth])

  useEffect(() => {
    const panel = panelRef.current
    if (!panel) return
    const remember = (event: FocusEvent) => {
      const marker = event.target instanceof HTMLElement
        ? event.target.closest<HTMLElement>("[data-panel-focus-key]")?.dataset.panelFocusKey
        : undefined
      if (marker) focusByScreen.current.set(screenKey, marker)
    }
    panel.addEventListener("focusin", remember)
    return () => panel.removeEventListener("focusin", remember)
  }, [panelRef, screenKey])

  useEffect(() => {
    if (!isTauri()) return
    const panel = panelRef.current
    const content = contentRef.current
    if (!panel || !content) return
    let platform: string | null = null
    let frame = 0
    let cancelled = false
    // Last height handed to the native window in this effect run. The
    // scheduled frame and the observer's initial delivery measure the same
    // layout, so a second same-height call is redundant native resize work
    // (mirrors usePanel). Scoped to the run: a screen change re-sends,
    // refreshing the backend height clamp and tray anchoring.
    let lastHeight: number | null = null

    const resize = async () => {
      platform ??= await invoke<string>("get_platform").catch((error) => {
        console.error("Get panel platform:", error)
        return ""
      })
      if (cancelled || platform !== "windows") return
      const scroll = content.parentElement
      const chrome = panel.offsetHeight - (scroll ? scroll.offsetHeight : 0)
      const height = Math.max(quickActionsOpen ? 368 : 0, chrome + content.offsetHeight + 2)
      if (height === lastHeight) return
      lastHeight = height
      try {
        await invoke<number | null>("resize_panel", { height })
      } catch (error) {
        if (lastHeight === height) lastHeight = null
        console.error(error)
      }
    }
    const schedule = () => {
      cancelAnimationFrame(frame)
      frame = requestAnimationFrame(() => void resize())
    }

    schedule()
    const observer = new ResizeObserver(schedule)
    observer.observe(content)
    return () => {
      cancelled = true
      cancelAnimationFrame(frame)
      observer.disconnect()
    }
  }, [panelRef, contentRef, screenKey, quickActionsOpen])
}
