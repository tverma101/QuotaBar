import { useId, useRef, useState } from "react"
import { Popover } from "@base-ui/react/popover"
import { PeriodSegments } from "@/components/modern/period-segments"
import {
  MAX_SPEND_PERIOD_DAYS, retainedSpendDays, SPEND_PERIOD_PRESETS, SPEND_PERIOD_SLOTS, spendPeriodFromDays,
  type SpendPeriod, type SpendPeriods, type SpendPeriodSlot,
} from "@/lib/spend-periods"
import { cn } from "@/lib/utils"

/** Three periods. Pressing one selects it; pressing the selected one changes what it shows. */
export function SpendPeriodPicker({ periods, selected, compact, onSelect, onChange }: {
  periods: SpendPeriods
  selected: SpendPeriodSlot
  compact?: boolean
  onSelect: (slot: SpendPeriodSlot) => void
  /** Rejects when the choice couldn't be saved. */
  onChange: (slot: SpendPeriodSlot, period: SpendPeriod) => Promise<void>
}) {
  const anchor = useRef<HTMLDivElement>(null)
  const inputId = useId()
  const [open, setOpen] = useState(false)
  const [failed, setFailed] = useState(false)
  const current = periods[selected]
  const custom = !SPEND_PERIOD_PRESETS.includes(current)

  const choose = (period: SpendPeriod) => {
    setFailed(false)
    onChange(selected, period).then(() => setOpen(false), (error) => {
      console.error("Save Total Spend periods:", error)
      setFailed(true)
    })
  }

  return (
    <div ref={anchor}>
      <PeriodSegments options={SPEND_PERIOD_SLOTS} selected={selected} labels={periods} compact={compact} fitLabels menuOpen={open}
        ariaLabels={{ [selected]: `${current}. Change Period` }}
        onSelect={(slot) => {
          if (slot !== selected) {
            onSelect(slot)
            setOpen(false)
          } else {
            setFailed(false)
            setOpen(!open)
          }
        }} />
      <Popover.Root open={open} onOpenChange={setOpen}>
        <Popover.Portal>
          <Popover.Positioner anchor={anchor} align="start" sideOffset={5} className="z-[90]">
            <Popover.Popup aria-label="Change Period"
              className="w-[190px] rounded-lg border border-border bg-popover p-2 text-[12.5px] text-popover-foreground shadow-lg outline-none">
              <div className="grid grid-cols-2 gap-1">
                {SPEND_PERIOD_PRESETS.map((period) => (
                  <button key={period} type="button" aria-pressed={period === current} onClick={() => choose(period)}
                    className={cn("h-[26px] rounded-[5px] px-2 text-left outline-none hover:bg-control focus-visible:ring-2 focus-visible:ring-ring",
                      period === current && "bg-control font-semibold")}>
                    {period}
                  </button>
                ))}
              </div>
              <form className="mt-2 flex items-center gap-2 border-t border-border px-1 pt-2" onSubmit={(event) => {
                event.preventDefault()
                const days = new FormData(event.currentTarget).get("days")
                const period = spendPeriodFromDays(Number(days))
                if (period) choose(period)
              }}>
                <label htmlFor={inputId} className="flex-1 text-muted-foreground">Days</label>
                <input id={inputId} name="days" type="number" min={1} max={MAX_SPEND_PERIOD_DAYS} step={1} required
                  defaultValue={custom ? retainedSpendDays(current) : undefined} className="modern-field w-14 px-2" />
                <button type="submit" className="modern-control modern-button px-2">Set</button>
              </form>
              {failed ? <p role="alert" className="px-1 pt-1.5 text-[11px] text-destructive">Couldn’t save this period.</p> : null}
            </Popover.Popup>
          </Popover.Positioner>
        </Popover.Portal>
      </Popover.Root>
    </div>
  )
}
