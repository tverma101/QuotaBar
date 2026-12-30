import { useState } from "react"
import { SettingsButton, SettingsGroup, SettingsNotice, SettingsSelectRow, SettingsSwitchRow } from "@/components/settings/modern/settings-ui"
import { useNowTicker } from "@/hooks/use-now-ticker"
import { formatResetAbsoluteLabel } from "@/lib/reset-tooltip"
import { nextSnoozeReset, traySnoozeStatus } from "@/lib/tray-snooze"
import { SNOOZE_THRESHOLDS } from "@/lib/tray-snooze-preferences"
import type { ProgressLine } from "@/lib/primary-progress-line"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

const thresholds = SNOOZE_THRESHOLDS.map((value) => ({ value, label: value === 0 ? "Out of Usage" : `At or Below ${value}%` }))

function useSnoozeSettings() {
  const snooze = useUsagePresentationStore((state) => state.traySnooze)
  const update = useUsagePresentationStore((state) => state.updateTraySnooze)
  const [failed, setFailed] = useState(false)
  const change: typeof update = async (edit) => {
    setFailed(false)
    try {
      await update(edit)
    } catch (error) {
      console.error("Save tray snooze:", error)
      setFailed(true)
    }
  }
  const notice = <SettingsNotice error>{failed ? "Couldn’t save the tray snooze setting." : null}</SettingsNotice>
  return { snooze, change, notice }
}

export function TraySnoozeSettings() {
  const { snooze, change, notice } = useSnoozeSettings()
  return (
    <SettingsGroup title="Snooze">
      <SettingsSwitchRow label="Snooze Low Usage" checked={snooze.enabled}
        onChange={(enabled) => void change((current) => ({ ...current, enabled }))} />
      {snooze.enabled ? (
        <SettingsSelectRow label="Remaining Usage" value={snooze.threshold} options={thresholds}
          onChange={(threshold) => void change((current) => ({ ...current, threshold }))} />
      ) : null}
      {notice}
    </SettingsGroup>
  )
}

export function ProviderTraySnooze({ id, meters }: { id: string; meters: ProgressLine[] }) {
  const { snooze, change, notice } = useSnoozeSettings()
  const now = useNowTicker({ intervalMs: 1000 })
  const until = Object.prototype.hasOwnProperty.call(snooze.manualUntil, id) && snooze.manualUntil[id] > now
    ? snooze.manualUntil[id] : null
  const nextReset = nextSnoozeReset(meters, now)
  const status = traySnoozeStatus(snooze, id, meters, now)
  const deadline = status.wakesAt === null ? null : formatResetAbsoluteLabel(now, new Date(status.wakesAt).toISOString())
  return (
    <SettingsGroup title="Snooze Options">
      <SettingsSwitchRow label="Snooze at the Usage Threshold" checked={!snooze.excluded.includes(id)}
        onChange={(checked) => void change((current) => ({
          ...current,
          excluded: checked ? current.excluded.filter((item) => item !== id) : [...new Set([...current.excluded, id])],
        }))} />
      {until !== null || nextReset !== null ? (
        <SettingsButton onClick={() => {
          void change((current) => {
            const manualUntil = { ...current.manualUntil }
            if (until !== null) delete manualUntil[id]
            else if (nextReset !== null && nextReset > Date.now()) manualUntil[id] = nextReset
            return { ...current, manualUntil }
          })
        }}>
          {until === null ? "Snooze Until Next Reset" : "End Manual Snooze"}
        </SettingsButton>
      ) : null}
      {status.snoozed ? <SettingsNotice>{deadline ? `Snoozed · ${deadline}` : "Snoozed"}</SettingsNotice> : null}
      {notice}
    </SettingsGroup>
  )
}
