import { useEffect, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { Checkbox } from "@/components/ui/checkbox"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

/** Windows only: other platforms have no in-app updates yet. */
export function useAlwaysUpdateSetting() {
  const [platform, setPlatform] = useState<string | null>(null)
  const [error, setError] = useState<string | null>(null)
  const alwaysUpdate = useAlwaysUpdateStore((state) => state.alwaysUpdate)
  const save = useAlwaysUpdateStore((state) => state.save)

  useEffect(() => {
    if (!isTauri()) return
    void invoke<string>("get_platform").then(setPlatform).catch(() => setPlatform(null))
  }, [])

  const onChange = async (value: boolean) => {
    setError(null)
    try {
      await save(value)
    } catch (cause) {
      console.error("Save Always Update failed:", cause)
      setError("Could not save the update setting. See the log for details.")
    }
  }

  return { available: platform === "windows", alwaysUpdate, error, onChange }
}

export function AlwaysUpdateSection() {
  const { available, alwaysUpdate, error, onChange } = useAlwaysUpdateSetting()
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
          disabled={alwaysUpdate === null}
          onCheckedChange={(checked) => void onChange(checked === true)}
        />
        Always Update
      </label>
      {error ? <p role="alert" className="text-sm text-destructive mt-1">{error}</p> : null}
    </section>
  )
}
