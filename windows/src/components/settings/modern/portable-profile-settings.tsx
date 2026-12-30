import { useState } from "react"
import { isTauri } from "@tauri-apps/api/core"
import { SettingsButton, SettingsCaption, SettingsGroup, SettingsNotice } from "@/components/settings/modern/settings-ui"
import { applyProfile, chooseProfile, exportProfile, type ProfilePreview } from "@/lib/portable-profile-actions"

export function PortableProfileSettings() {
  const [preview, setPreview] = useState<ProfilePreview | null>(null)
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState("")
  const [failure, setFailure] = useState("")

  if (!isTauri()) return null

  async function run(action: "import" | "export" | "apply") {
    setBusy(true)
    setStatus("")
    setFailure("")
    try {
      if (action === "export" && await exportProfile()) setStatus("Profile exported.")
      if (action === "import") {
        setPreview(null)
        setPreview(await chooseProfile())
      }
      if (action === "apply" && preview) {
        const latest = await applyProfile(preview)
        setPreview(latest)
        setStatus(latest ? "Available providers changed. Review the updated preview." : "Profile applied.")
      }
    } catch (error) {
      console.error("Customization profile operation failed")
      setFailure(error instanceof Error ? error.message : "Couldn't complete the profile action. Try again.")
    } finally {
      setBusy(false)
    }
  }

  return <PortableProfileControls preview={preview} busy={busy} status={status} failure={failure}
    onImport={() => void run("import")} onExport={() => void run("export")} onApply={() => void run("apply")}
    onCancel={() => { setPreview(null); setFailure(""); setStatus("") }} />
}

export function PortableProfileControls({ preview, busy, status, failure, onExport, onImport, onApply, onCancel }: {
  preview: Pick<ProfilePreview, "settings" | "providers" | "metrics" | "skipped"> | null
  busy: boolean
  status: string
  failure: string
  onExport: () => void
  onImport: () => void
  onApply: () => void
  onCancel: () => void
}) {
  const entries = preview ? [[preview.settings, "setting"], [preview.providers, "provider"], [preview.metrics, "metric row"]] as const : []
  const ready = entries.filter(([count]) => count > 0).map(([count, name]) => `${count} ${name}${count === 1 ? "" : "s"}`)
  return (
    <SettingsGroup title="Customization Profile">
      <div className="pt-2">
        <SettingsCaption>Save or transfer appearance, spend periods, and supported provider layouts.</SettingsCaption>
      </div>
      <SettingsButton disabled={busy} onClick={onExport}>Export Profile…</SettingsButton>
      <SettingsButton disabled={busy} onClick={onImport}>Import Profile…</SettingsButton>
      {preview && (
        <>
          <SettingsNotice>{ready.length ? `${ready.join(", ")} ready to apply.` : "This profile has no compatible settings or provider layouts."}</SettingsNotice>
          {preview.skipped > 0 && <SettingsCaption>{preview.skipped} local or unsupported entries will be skipped.</SettingsCaption>}
          {preview.settings + preview.providers > 0 && <SettingsButton disabled={busy} onClick={onApply}>Apply Profile</SettingsButton>}
          <SettingsButton disabled={busy} onClick={onCancel}>Cancel Import</SettingsButton>
        </>
      )}
      <SettingsNotice>{status}</SettingsNotice>
      <SettingsNotice error>{failure}</SettingsNotice>
    </SettingsGroup>
  )
}
