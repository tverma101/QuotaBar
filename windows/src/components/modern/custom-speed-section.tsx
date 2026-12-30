import { useMemo, useState } from "react"
import { ChevronsUpDown } from "lucide-react"
import { GroupCard } from "@/components/modern/mac-ui"
import { SpeedCard } from "@/components/modern/speed-card"
import { analyzeSpeed, otherFocus, type CustomSpeedReading, type SpeedAnalytics, type SpeedFocus, type SpeedPeriod } from "@/lib/generation-speed"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

export function CustomSpeedSection({ bundle, combined, period, scannedAt, focus, compact, onFocus }: {
  bundle: CustomSpeedReading
  combined: SpeedAnalytics
  period: SpeedPeriod
  scannedAt: Date
  focus: SpeedFocus
  compact?: boolean
  onFocus: (focus: SpeedFocus) => void
}) {
  const identity = useAppPreferencesStore(state => state.showAccountIdentity)
  const [selection, setSelection] = useState<string>("")
  const { provider, reading, subscriptionReadings } = bundle
  const selectedReading = selection && provider.subscriptions.includes(selection)
    && Object.prototype.hasOwnProperty.call(subscriptionReadings ?? {}, selection) ? subscriptionReadings?.[selection] : undefined
  const data = useMemo(() => selectedReading ? analyzeSpeed(selectedReading, period, scannedAt) : combined,
    [selectedReading, combined, period, scannedAt])
  const controls = subscriptionReadings && Object.keys(subscriptionReadings).length > 0 ? (
    <label className="mt-2 flex items-center justify-between gap-2 text-[12px]">
      <span>Subscription</span>
      <span className="modern-control relative inline-flex max-w-[65%] min-w-0">
      <select aria-label={`${provider.name} Subscription`} value={selectedReading ? selection : ""}
        onChange={event => setSelection(event.target.value)} className="modern-select min-w-0">
        <option value="">All Subscriptions</option>
        {provider.subscriptions.map((id, index) => Object.prototype.hasOwnProperty.call(subscriptionReadings, id) && (
          <option key={id} value={id}>{identity ? id : `Subscription ${index + 1}`}</option>
        ))}
      </select>
      <ChevronsUpDown aria-hidden className="pointer-events-none absolute right-1.5 top-1/2 size-2.5 -translate-y-1/2 text-muted-foreground" />
      </span>
    </label>
  ) : null
  if (data.samples === 0) {
    return <GroupCard className="px-3 py-2">
      <section aria-label={provider.name}>
        <p className="text-[14px] font-semibold">{provider.name}</p>
        {controls}
        <p className="mt-2 text-[12px] text-muted-foreground">No Timed Responses in This Period</p>
      </section>
    </GroupCard>
  }
  return <SpeedCard customTitle={provider.name} customId={provider.id} issue={(selectedReading ?? reading).issue} analytics={data}
    controls={controls} focus={focus} compact={compact} onSwap={() => onFocus(otherFocus(focus))} />
}
