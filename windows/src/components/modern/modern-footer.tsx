import { useEffect, useMemo, useRef, useState, type ReactNode } from "react"
import { ChevronDown, Info, Loader2, Power } from "lucide-react"
import { AboutDialog } from "@/components/about-dialog"
import { UpdateStatusLabel } from "@/components/update-status-label"
import type { UpdateStatus } from "@/hooks/use-app-update"
import { countdownTickerIntervalMs, useNowTicker } from "@/hooks/use-now-ticker"
import { cn } from "@/lib/utils"

type ModernFooterProps = {
  version: string
  autoUpdateNextAt: number | null
  updateStatus: UpdateStatus
  onUpdateInstall: () => void
  onUpdateCheck: () => void
  refreshing: boolean
  onRefreshAll: () => void
  showAbout: boolean
  onShowAbout: () => void
  onCloseAbout: () => void
  showStatus: boolean
  showOptions: boolean
  onQuit: () => void
}

export function nextUpdateLabel(autoUpdateNextAt: number | null, now: number): string {
  if (!autoUpdateNextAt) return "Auto Update Paused"
  const totalSeconds = Math.ceil(Math.max(0, autoUpdateNextAt - now) / 1000)
  if (totalSeconds >= 60) return `Next update in ${Math.ceil(totalSeconds / 60)}m`
  return `Next update in ${totalSeconds}s`
}

export function ModernFooter({
  version,
  autoUpdateNextAt,
  updateStatus,
  onUpdateInstall,
  onUpdateCheck,
  refreshing,
  onRefreshAll,
  showAbout,
  onShowAbout,
  onCloseAbout,
  showStatus,
  showOptions,
  onQuit,
}: ModernFooterProps) {
  const tickerIntervalMs = countdownTickerIntervalMs(autoUpdateNextAt)
  const now = useNowTicker({ enabled: Boolean(autoUpdateNextAt), intervalMs: tickerIntervalMs, resetKey: autoUpdateNextAt })
  const countdown = useMemo(() => nextUpdateLabel(autoUpdateNextAt, now), [autoUpdateNextAt, now])

  return (
    <>
      {showStatus ? (
        <footer className="modern-panel-bar flex min-h-[48px] shrink-0 items-center justify-between gap-2 border-t border-hairline bg-chrome px-[14px] py-3">
          <div className="flex min-w-0 flex-col items-start text-[10px] leading-[12px] text-foreground/80">
            <UpdateStatusLabel
              version={version}
              updateStatus={updateStatus}
              onUpdateInstall={onUpdateInstall}
              onUpdateCheck={onUpdateCheck}
              onShowAbout={onShowAbout}
            />
            <button
              type="button"
              disabled={refreshing}
              onClick={(event) => {
                event.currentTarget.blur()
                onRefreshAll()
              }}
              className="flex items-center gap-1 truncate rounded-[4px] tabular-nums outline-none transition-colors hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring disabled:cursor-default"
              aria-label={refreshing ? "Updating" : `${countdown}. Refresh now`}
            >
              {refreshing ? (
                <>
                  Updating…
                  <Loader2 className="size-3 animate-spin text-muted-foreground" aria-hidden />
                </>
              ) : (
                countdown
              )}
            </button>
          </div>
          {showOptions ? (
            <OptionsMenu
              onShowAbout={onShowAbout}
              onQuit={onQuit}
            />
          ) : null}
        </footer>
      ) : <div className="modern-panel-bar h-6 shrink-0 border-t border-hairline bg-chrome" />}
      {showAbout ? <AboutDialog version={version} onClose={onCloseAbout} /> : null}
    </>
  )
}

function OptionsMenu({
  onShowAbout,
  onQuit,
}: {
  onShowAbout: () => void
  onQuit: () => void
}) {
  const [open, setOpen] = useState(false)
  const rootRef = useRef<HTMLDivElement>(null)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const menuRef = useRef<HTMLDivElement>(null)

  useEffect(() => {
    if (!open) return
    const onPointer = (event: PointerEvent) => {
      if (!rootRef.current?.contains(event.target as Node)) setOpen(false)
    }
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return
      event.preventDefault()
      event.stopPropagation()
      setOpen(false)
      triggerRef.current?.focus()
    }
    document.addEventListener("pointerdown", onPointer)
    document.addEventListener("keydown", onKey, true)
    menuRef.current?.querySelector<HTMLButtonElement>("[role=menuitem]")?.focus()
    return () => {
      document.removeEventListener("pointerdown", onPointer)
      document.removeEventListener("keydown", onKey, true)
    }
  }, [open])

  const choose = (action: () => void) => () => {
    setOpen(false)
    action()
  }

  return (
    <div ref={rootRef} className="relative">
      <button
        ref={triggerRef}
        type="button"
        aria-haspopup="menu"
        aria-expanded={open}
        onClick={() => setOpen((v) => !v)}
        className={cn(
          "modern-panel-button flex h-[24px] items-center gap-1.5 rounded-full px-2 text-[11.5px] font-semibold outline-none transition-colors focus-visible:ring-2 focus-visible:ring-ring",
          open ? "bg-control-hover" : "bg-control hover:bg-control-hover",
        )}
      >
        Options
        <ChevronDown className="size-4" strokeWidth={2.25} aria-hidden />
      </button>
      {open ? (
        <div
          ref={menuRef}
          role="menu"
          aria-label="Options"
          onKeyDown={(event) => {
            if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return
            event.preventDefault()
            const items = Array.from(menuRef.current?.querySelectorAll<HTMLButtonElement>("[role=menuitem]") ?? [])
            const at = items.indexOf(document.activeElement as HTMLButtonElement)
            const next = event.key === "ArrowDown" ? (at + 1) % items.length : (at - 1 + items.length) % items.length
            items[next]?.focus()
          }}
          className="absolute bottom-[calc(100%+6px)] right-0 z-50 w-[220px] origin-bottom-right animate-in fade-in-0 zoom-in-95 rounded-[12px] border border-hairline bg-popover p-1 shadow-[0_10px_30px_rgba(0,0,0,0.35)] duration-100"
        >
          <MenuItem icon={<Info />} label="About QuotaBar" onSelect={choose(onShowAbout)} />
          <MenuItem icon={<Power />} label="Quit QuotaBar" shortcut="Ctrl+Q" onSelect={choose(onQuit)} />
        </div>
      ) : null}
    </div>
  )
}

function MenuItem({
  icon,
  label,
  shortcut,
  onSelect,
}: {
  icon: ReactNode
  label: string
  shortcut?: string
  onSelect: () => void
}) {
  return (
    <button
      type="button"
      role="menuitem"
      onClick={onSelect}
      className="flex h-[26px] w-full items-center gap-[9px] rounded-[7px] px-[9px] text-left text-[13px] outline-none transition-colors hover:bg-switch-on hover:text-white focus-visible:bg-switch-on focus-visible:text-white [&_svg]:size-[15px] [&_svg]:shrink-0"
    >
      {icon}
      <span className="flex-1 truncate">{label}</span>
      {shortcut ? <span className="text-[12px] opacity-50">{shortcut}</span> : null}
    </button>
  )
}
