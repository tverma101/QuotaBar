import { useEffect, useRef, useState } from "react"
import { Check, Copy, Loader2 } from "lucide-react"
import { copyUsageShareCard, type UsageShareCard } from "@/lib/usage-share-card"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

export function CopyUsageCard({ label, card }: { label: string; card: () => UsageShareCard }) {
  const [status, setStatus] = useState<"idle" | "busy" | "copied" | "error">("idle")
  const timer = useRef<number | null>(null)
  const busy = useRef(false)
  useEffect(() => () => {
    if (timer.current !== null) window.clearTimeout(timer.current)
  }, [])

  const copy = async (event: React.MouseEvent) => {
    event.stopPropagation()
    if (busy.current) return
    busy.current = true
    if (timer.current !== null) window.clearTimeout(timer.current)
    setStatus("busy")
    const theme = useAppPreferencesStore.getState().themeMode
    const dark = theme === "dark" || ((theme === "system" || theme === "glass") && window.matchMedia("(prefers-color-scheme: dark)").matches)
    try {
      await copyUsageShareCard(card(), dark)
      setStatus("copied")
      timer.current = window.setTimeout(() => setStatus("idle"), 2500)
    } catch (error) {
      console.error("Copy usage card:", error)
      setStatus("error")
    } finally {
      busy.current = false
    }
  }

  const Icon = status === "copied" ? Check : status === "busy" ? Loader2 : Copy
  return (
    <div className="ml-auto flex shrink-0 items-center gap-1.5">
      {status === "error" ? <span role="alert" className="text-[11px] text-destructive">Copy failed</span> : null}
      <span role="status" className="sr-only">{status === "copied" ? "Image copied" : ""}</span>
      <button type="button" aria-label={label} aria-busy={status === "busy"} disabled={status === "busy"} onClick={(event) => void copy(event)}
        className="grid size-6 place-items-center rounded-md text-muted-foreground hover:bg-control hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring">
        <Icon className={status === "busy" ? "size-3.5 animate-spin" : "size-3.5"} aria-hidden />
      </button>
    </div>
  )
}
