import { useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent } from "react"
import { useTranslation } from "react-i18next"
import { ChevronRight, Gauge, History, House, Search, Settings, SlidersHorizontal, X } from "lucide-react"
import { findActions, quickActions, type QuickTarget } from "@/lib/quick-actions"
import { cn } from "@/lib/utils"

const icons = { dashboard: House, history: History, speed: Gauge, settings: Settings, customize: SlidersHorizontal, provider: SlidersHorizontal }

export function QuickActions({ providers, onSelect, onClose }: {
  providers: Parameters<typeof quickActions>[0]
  onSelect: (target: QuickTarget) => void
  onClose: () => void
}) {
  const { t } = useTranslation()
  const input = useRef<HTMLInputElement>(null)
  const close = useRef<HTMLButtonElement>(null)
  const list = useRef<HTMLDivElement>(null)
  const listId = useId()
  const [query, setQuery] = useState("")
  const [cursor, setCursor] = useState(0)
  const actions = useMemo(() => quickActions(providers, page => t(`modern.settingsPages.${page}.title`)), [providers, t])
  const results = useMemo(() => findActions(actions, query), [actions, query])
  const selected = Math.min(cursor, results.length - 1)

  useLayoutEffect(() => {
    const previous = document.activeElement
    input.current?.focus({ preventScroll: true })
    return () => {
      // The options menu may have disappeared by the time focus is restored.
      queueMicrotask(() => {
        if (document.activeElement !== document.body) return
        const target = previous instanceof HTMLElement && previous.isConnected ? previous
          : document.querySelector<HTMLElement>('[data-panel-focus-key="dashboard-options"] button')
        target?.focus({ preventScroll: true })
      })
    }
  }, [])
  useEffect(() => {
    list.current?.children[selected]?.scrollIntoView?.({ block: "nearest" })
  }, [selected, query])

  function onKey(event: KeyboardEvent) {
    if (event.nativeEvent.isComposing) return
    if (event.key === "Escape" || (event.ctrlKey && event.key.toLowerCase() === "k")) {
      event.preventDefault()
      onClose()
    } else if (event.key === "Tab") {
      event.preventDefault()
      if (event.target === input.current) close.current?.focus()
      else input.current?.focus()
    } else if (event.key === "Enter" && event.target === input.current) {
      event.preventDefault()
      if (selected >= 0) onSelect(results[selected].target)
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault()
      if (results.length) setCursor((selected + (event.key === "ArrowDown" ? 1 : -1) + results.length) % results.length)
      input.current?.focus()
    }
  }

  return (
    <div style={{ position: "absolute", zIndex: 50 }} className="inset-0 flex items-start justify-center bg-black/40 p-3 pt-5"
      onPointerDown={event => { if (event.target === event.currentTarget) onClose() }}>
      <div role="dialog" aria-modal="true" aria-label="Quick Actions" onKeyDown={onKey}
        className="flex max-h-full w-full flex-col overflow-hidden rounded-[12px] border border-hairline bg-popover shadow-lg">
        <div className="flex items-center gap-2 border-b border-hairline p-3">
          <Search className="size-4 shrink-0 text-muted-foreground" aria-hidden />
          <input ref={input} role="combobox" aria-label="Search Actions" aria-expanded="true" aria-autocomplete="list"
            aria-controls={listId} aria-activedescendant={selected >= 0 ? `${listId}-${selected}` : undefined}
            value={query} onChange={event => { setQuery(event.target.value); setCursor(0) }}
            className="min-w-0 flex-1 bg-transparent text-[14px] outline-none placeholder:text-muted-foreground"
            placeholder="Search reports, providers, settings…" autoComplete="off" spellCheck={false} />
          <button type="button" ref={close} onClick={onClose} aria-label="Close Quick Actions"
            className="rounded p-1 text-muted-foreground focus-visible:ring-2 focus-visible:ring-ring">
            <X className="size-3.5" aria-hidden />
          </button>
        </div>
        <div id={listId} ref={list} role="listbox" aria-label="Actions" className="min-h-0 max-h-[282px] overflow-y-auto overscroll-contain p-1">
          {results.map(({ title, target, detail, shortcut }, i) => {
            const Icon = icons[target.id]
            return (
              <button type="button" role="option" tabIndex={-1} key={`${detail}-${title}-${i}`}
                id={`${listId}-${i}`} aria-selected={selected === i}
                onClick={() => onSelect(target)} onMouseDown={event => event.preventDefault()}
                className={cn("flex h-[34px] w-full items-center gap-2 rounded-[7px] px-2 text-left text-[13px] hover:bg-foreground/10",
                  i === selected && "bg-foreground/10 font-semibold")}>
                <Icon className="size-[15px] shrink-0" aria-hidden />
                <span className="min-w-0 flex-1 truncate">{title}</span>
                <span className="shrink-0 text-[11px] font-normal text-muted-foreground">{shortcut ?? detail}</span>
                <ChevronRight className="size-3.5 shrink-0 text-muted-foreground" aria-hidden />
              </button>
            )
          })}
        </div>
        {!results.length && <p role="status" className="px-3 py-5 text-center text-[13px] text-muted-foreground">No Matching Actions</p>}
        <div className="flex justify-between gap-2 border-t border-hairline px-3 py-2 text-[11px] text-muted-foreground" aria-hidden>
          <span>↑ ↓ Move</span><span>Enter Open</span><span>Esc Close</span>
        </div>
      </div>
    </div>
  )
}
