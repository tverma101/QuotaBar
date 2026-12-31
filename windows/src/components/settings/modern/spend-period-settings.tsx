import { useState } from "react"
import { SettingsCaption, SettingsNotice, SettingsRow, SettingsSelectRow, SettingsSwitchRow } from "./settings-ui"
import {
  DEFAULT_CUSTOM_SPEND_PERIODS,
  MAX_SPEND_PERIOD_DAYS,
  retainedSpendDays,
  spendPeriodFromDays,
  SPEND_PERIOD_SLOTS,
  withSpendPeriod,
  type SpendPeriod,
  type SpendPeriodSlot,
} from "@/lib/spend-periods"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

const titles: Record<SpendPeriodSlot, string> = {
  first: "First Spend Period",
  middle: "Middle Spend Period",
  last: "Last Spend Period",
}

const presets = ["Today", "Yesterday", "7 Days", "30 Days"] as const
const choices = [...presets, "Custom" as const].map(value => ({ value, label: value }))

function isPreset(period: SpendPeriod): period is (typeof presets)[number] {
  return presets.some(preset => preset === period)
}

export function SpendPeriodSettings() {
  const periods = useUsagePresentationStore(state => state.spendPeriods)
  const update = useUsagePresentationStore(state => state.updateSpendPeriods)
  const [error, setError] = useState<string | null>(null)

  function save(edit: Parameters<typeof update>[0]) {
    setError(null)
    void update(edit).catch(failure => {
      console.error("Save Total Spend periods:", failure)
      setError("Couldn’t save Total Spend periods.")
    })
  }

  function setPeriod(slot: SpendPeriodSlot, period: SpendPeriod) {
    save(current => current && withSpendPeriod(current, slot, period))
  }

  return (
    <>
      <SettingsSwitchRow label="Customize Total Spend Periods" checked={periods != null}
        onChange={checked => save(() => checked ? DEFAULT_CUSTOM_SPEND_PERIODS : null)} />
      {periods && SPEND_PERIOD_SLOTS.map(slot => {
        const period = periods[slot]
        const preset = isPreset(period) ? period : "Custom"
        const daysLabel = `${titles[slot]} Days`
        return (
          <div key={slot}>
            <SettingsSelectRow label={titles[slot]} value={preset} options={choices}
              onChange={value => setPeriod(slot, value === "Custom" ? "14 Days" : value)} />
            {preset === "Custom" && (
              <SettingsRow label="Days Including Today">
                <input key={period} type="number" min={1} max={MAX_SPEND_PERIOD_DAYS}
                  aria-label={daysLabel} className="modern-field w-16 px-2 text-right text-xs"
                  defaultValue={retainedSpendDays(period)}
                  onBlur={event => {
                    const next = spendPeriodFromDays(event.currentTarget.valueAsNumber)
                    if (!next) setError(`Choose between 1 and ${MAX_SPEND_PERIOD_DAYS} days.`)
                    else if (next !== period) setPeriod(slot, next)
                    else setError(null)
                  }}
                  onKeyDown={event => {
                    if (event.key === "Enter") event.currentTarget.blur()
                  }} />
              </SettingsRow>
            )}
          </div>
        )
      })}
      {periods && <SettingsCaption>Custom ranges use saved usage history.</SettingsCaption>}
      <SettingsNotice error>{error}</SettingsNotice>
    </>
  )
}
