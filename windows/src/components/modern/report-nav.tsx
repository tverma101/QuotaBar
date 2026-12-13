import { Settings } from "lucide-react"
import { RoundButton } from "@/components/modern/mac-ui"

const REPORTS = [
  { id: "dashboard", label: "Usage" },
  { id: "history", label: "History" },
  { id: "speed", label: "Speed" },
] as const

export type ReportScreen = (typeof REPORTS)[number]["id"]

export function ReportNav({ active, onSelect, onCustomize, onSettings }: {
  active: ReportScreen
  onSelect: (screen: ReportScreen) => void
  onCustomize: () => void
  onSettings: () => void
}) {
  return (
    <header className="modern-panel-bar flex h-11 shrink-0 items-center gap-1.5 border-b border-hairline bg-chrome px-[14px]">
      <nav aria-label="Reports" className="modern-report-tabs flex min-w-0 gap-0.5 rounded-full bg-segment p-[3px]">
        {REPORTS.map(({ id, label }) => (
          <button
            key={id}
            type="button"
            aria-pressed={active === id}
            onClick={() => onSelect(id)}
            className="rounded-full px-[7px] py-1 text-[11.5px] font-semibold leading-[14px] text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring aria-pressed:bg-foreground aria-pressed:text-background"
          >
            {label}
          </button>
        ))}
      </nav>
      <span className="flex-1" />
      <button
        type="button"
        onClick={onCustomize}
        className="modern-panel-button shrink-0 rounded-full bg-control px-2 py-[3px] text-[11.5px] font-semibold leading-[14px] outline-none hover:bg-control-hover focus-visible:ring-2 focus-visible:ring-ring"
      >
        Customize
      </button>
      <RoundButton className="shrink-0" label="Settings" onClick={onSettings}>
        <Settings className="size-4" aria-hidden />
      </RoundButton>
    </header>
  )
}
