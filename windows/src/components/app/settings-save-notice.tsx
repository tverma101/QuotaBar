import { X } from "lucide-react"
import { useSettingsSaveStore } from "@/stores/settings-save-store"

/** Tells the user when settings could not be loaded or written to disk. */
export function SettingsSaveNotice() {
  const failed = useSettingsSaveStore((state) => state.failed)
  const loadFailed = useSettingsSaveStore((state) => state.loadFailed)
  const setFailed = useSettingsSaveStore((state) => state.setFailed)
  const setLoadFailed = useSettingsSaveStore((state) => state.setLoadFailed)
  if (!failed && !loadFailed) return null
  const message = loadFailed
    ? "Couldn’t load your saved settings. Using defaults for now; restart QuotaBar to retry."
    : "Couldn’t save your settings. Recent changes may be lost when QuotaBar restarts."
  return (
    <div role="alert" className="mx-[14px] mb-2 flex shrink-0 items-start gap-2 rounded-md border border-border bg-muted px-2.5 py-2 text-[11px] text-foreground">
      <span className="flex-1">{message}</span>
      <button
        type="button"
        aria-label="Dismiss"
        className="flex h-4 w-4 shrink-0 items-center justify-center text-muted-foreground hover:text-foreground"
        onClick={() => {
          if (loadFailed) setLoadFailed(false)
          if (failed) setFailed(false)
        }}
      >
        <X className="h-3 w-3" strokeWidth={2.5} aria-hidden="true" />
      </button>
    </div>
  )
}
