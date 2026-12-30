import { useEffect, useState } from "react"
import { useTranslation } from "react-i18next"
import type { TFunction } from "i18next"
import { usePlatform } from "@/hooks/app/use-platform"
import { updaterEnabled } from "@/lib/updater-enabled"
import { Button } from "@/components/ui/button"
import { Checkbox } from "@/components/ui/checkbox"
import type { UpdateStatus } from "@/hooks/use-app-update"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

/** Windows only: other platforms have no in-app updates yet. */
export function useAlwaysUpdateSetting(platform: string | null, status?: UpdateStatus) {
  const { t } = useTranslation()
  const available = updaterEnabled(platform === "windows")
  const [error, setError] = useState<string | null>(null)
  const alwaysUpdate = useAlwaysUpdateStore((state) => state.alwaysUpdate)
  const saving = useAlwaysUpdateStore((state) => state.saving)
  const load = useAlwaysUpdateStore((state) => state.load)
  const save = useAlwaysUpdateStore((state) => state.save)

  useEffect(() => {
    if (available && alwaysUpdate === null) void load()
  }, [available, alwaysUpdate, load])

  const onChange = async (value: boolean) => {
    setError(null)
    try {
      await save(value)
    } catch (cause) {
      console.error("Save Always Update failed:", cause)
      setError("Could not save the update setting. See the log for details.")
    }
  }

  const busy = status?.status === "checking" || status?.status === "downloading" || status?.status === "installing"
  const note = formatUpdateStatusNote(t, status)
  return { available, alwaysUpdate, saving, error, onChange, busy, ready: status?.status === "ready", note }
}

function formatUpdateStatusNote(t: TFunction, updateStatus?: UpdateStatus): { text: string; error?: boolean } | null {
  if (!updateStatus) return null
  switch (updateStatus.status) {
    case "checking":
      return { text: t("appUpdate.checking") }
    case "up-to-date":
      return { text: t("appUpdate.current") }
    case "downloading":
      return {
        text:
          updateStatus.progress >= 0
            ? t("footer.downloadingUpdate", { progress: updateStatus.progress })
            : t("footer.downloadingUpdatePending"),
      }
    case "ready":
      return { text: t("appUpdate.ready", { version: updateStatus.version }) }
    case "installing":
      return { text: t("footer.installing") }
    case "error":
      return { text: updateStatus.message === "Update check failed" ? t("appUpdate.checkFailed") : t("footer.updateFailed"), error: true }
    default:
      return null
  }
}

export function AlwaysUpdateSection({
  updateStatus,
  onUpdateCheck,
  onUpdateInstall,
}: {
  updateStatus?: UpdateStatus
  onUpdateCheck?: () => void
  onUpdateInstall?: () => void
}) {
  const { t } = useTranslation()
  const platform = usePlatform()
  const { available, alwaysUpdate, saving, error, onChange, busy, ready, note } = useAlwaysUpdateSetting(platform, updateStatus)
  if (!available) return null
  return (
    <section>
      <h3 className="text-lg font-semibold mb-0">Always Update</h3>
      <p className="text-sm text-muted-foreground mb-2">
        Install new versions without asking. QuotaBar waits until its window is closed, then restarts
        in the tray.
      </p>
      <label className="flex items-center gap-2 text-sm select-none text-foreground">
        <Checkbox
          checked={alwaysUpdate === true}
          disabled={saving || alwaysUpdate === null}
          onCheckedChange={(checked) => void onChange(checked === true)}
        />
        Always Update
      </label>
      {onUpdateCheck || (ready && onUpdateInstall) ? (
        <div className="mt-2.5 flex flex-wrap items-center gap-2">
          {ready && onUpdateInstall ? (
            <Button type="button" variant="default" size="sm" onClick={onUpdateInstall}>
              {t("appUpdate.install")}
            </Button>
          ) : onUpdateCheck ? (
            <Button type="button" variant="outline" size="sm" disabled={busy} onClick={onUpdateCheck}>
              {t("appUpdate.check")}
            </Button>
          ) : null}
          {note ? (
            <span
              role={note.error ? "alert" : "status"}
              className={note.error ? "text-xs text-destructive" : "text-xs text-muted-foreground"}
            >
              {note.text}
            </span>
          ) : null}
        </div>
      ) : null}
      {error ? <p role="alert" className="text-sm text-destructive mt-1">{error}</p> : null}
    </section>
  )
}
