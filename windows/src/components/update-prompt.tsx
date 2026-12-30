import { useState } from "react"
import { Button } from "@/components/ui/button"
import type { UpdateStatus } from "@/hooks/use-app-update"
import { cn } from "@/lib/utils"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

/** Asks what to do with a downloaded update. "Later" leaves the footer's Ready to Update action. */
export function UpdatePrompt({
  updateStatus,
  onUpdateInstall,
  className,
}: {
  updateStatus: UpdateStatus
  onUpdateInstall: () => void
  className?: string
}) {
  const alwaysUpdate = useAlwaysUpdateStore((state) => state.alwaysUpdate)
  const saving = useAlwaysUpdateStore((state) => state.saving)
  const saveAlwaysUpdate = useAlwaysUpdateStore((state) => state.save)
  const [dismissedVersion, setDismissedVersion] = useState<string | null>(null)
  const [error, setError] = useState<string | null>(null)

  if (updateStatus.status !== "ready" || updateStatus.version === dismissedVersion) return null

  const chooseAlways = async () => {
    try {
      await saveAlwaysUpdate(true)
    } catch (cause) {
      console.error("Save Always Update failed:", cause)
      setError("Could not save this choice. Try again.")
      return
    }
    onUpdateInstall()
  }

  return (
    <section aria-label="Update Ready" className={cn("shrink-0 border-t border-border py-2 text-xs", className)}>
      <p className="text-foreground">QuotaBar {updateStatus.version} is ready. Updating restarts QuotaBar.</p>
      {error ? <p role="alert" className="text-destructive">{error}</p> : null}
      <div className="mt-1.5 flex flex-wrap items-center gap-1.5">
        <Button size="xs" disabled={saving} onClick={onUpdateInstall}>Update Now</Button>
        {alwaysUpdate ? null : (
          <Button size="xs" variant="outline" disabled={saving || alwaysUpdate === null} onClick={() => void chooseAlways()}>Always Update</Button>
        )}
        <Button size="xs" variant="ghost" disabled={saving} onClick={() => setDismissedVersion(updateStatus.version)}>Later</Button>
      </div>
    </section>
  )
}
