import { useId, useState } from "react"
import { CalendarDays } from "lucide-react"
import { Popover } from "@base-ui/react/popover"
import { PeriodSegments } from "@/components/modern/period-segments"
import { customSpeedPeriod, MAX_SPEED_PERIOD_DAYS, SPEED_PERIODS, speedPeriodDays, type SpeedPeriod } from "@/lib/generation-speed"

export function SpeedPeriodPicker({
  period, compact, onSelect,
}: {
  period: SpeedPeriod
  compact?: boolean
  onSelect: (period: SpeedPeriod) => void
}) {
  const [open, setOpen] = useState(false)
  const inputId = useId()
  const options: readonly SpeedPeriod[] = SPEED_PERIODS
  const isCustom = !options.includes(period)
  const [days, setDays] = useState("")
  return (
    <div className="flex min-w-0 flex-1 items-center gap-2">
      <PeriodSegments className="flex-1" options={options} selected={period} compact={compact} onSelect={onSelect}
        labels={{ Yesterday: "Yest." }} ariaLabels={{ Yesterday: "Yesterday" }} />
      <Popover.Root open={open} onOpenChange={(next) => {
        if (next) setDays(isCustom ? String(speedPeriodDays(period)) : "")
        setOpen(next)
      }}>
        <Popover.Trigger className="modern-control modern-button flex h-[26px] shrink-0 items-center gap-1 px-2 text-xs"
          aria-label={isCustom ? `Custom Period, ${period}` : "Custom Period"}>
          {isCustom ? period : <CalendarDays className="size-3.5" aria-hidden />}
        </Popover.Trigger>
        <Popover.Portal>
          <Popover.Positioner align="end" sideOffset={5} className="z-[90]">
            <Popover.Popup className="rounded-lg border border-border bg-popover p-3 text-[13px] text-popover-foreground shadow-lg outline-none">
              <form className="space-y-2" onSubmit={(event) => {
                event.preventDefault()
                const choice = customSpeedPeriod(Number(days))
                if (choice) {
                  onSelect(choice)
                  setOpen(false)
                }
              }}>
                <label htmlFor={inputId} className="block font-semibold">Days of Timing History</label>
                <div className="flex gap-2">
                  <input id={inputId} type="number" min={1} max={MAX_SPEED_PERIOD_DAYS} step={1} required
                    value={days} onChange={(event) => setDays(event.target.value)} className="modern-field w-20 px-2" />
                  <button type="submit" className="modern-control modern-button px-2">Apply</button>
                </div>
              </form>
            </Popover.Popup>
          </Popover.Positioner>
        </Popover.Portal>
      </Popover.Root>
    </div>
  )
}
