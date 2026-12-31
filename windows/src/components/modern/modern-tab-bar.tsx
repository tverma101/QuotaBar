import { Settings } from "lucide-react"
import { RoundButton } from "@/components/modern/mac-ui"

export type ModernTab = "dashboard" | "history" | "speed"

const TABS: readonly { id: ModernTab; label: string }[] = [
  { id: "dashboard", label: "Usage" },
  { id: "history", label: "History" },
  { id: "speed", label: "Speed" },
]

/** Top bar shared by the three read-only views, matching PopoverTopBar on the Mac. */
export function ModernTabBar({ active, onSelect, onOpenCustomize, onOpenSettings }: {
  active: ModernTab
  onSelect: (tab: ModernTab) => void
  onOpenCustomize: () => void
  onOpenSettings: () => void
}) {
  return (
    <header className="flex h-11 shrink-0 items-center gap-[7px] border-b border-[var(--panel-rule)] bg-chrome px-3">
      <nav aria-label="Views" className="modern-segments modern-tabs flex gap-[2px] p-[2px]">
        {TABS.map((tab) => (
          <button
            key={tab.id}
            type="button"
            aria-current={tab.id === active ? "page" : undefined}
            data-panel-focus-key={`tab:${tab.id}`}
            onClick={() => { if (tab.id !== active) onSelect(tab.id) }}
            className="modern-segment h-[22px] px-[7px] text-[11.5px] font-semibold text-muted-foreground outline-none transition-colors hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
          >
            {tab.label}
          </button>
        ))}
      </nav>
      <button type="button" onClick={onOpenCustomize} data-panel-focus-key="open-customize"
        className="modern-control ml-auto h-[21px] shrink-0 px-[8px] text-[11.5px] font-semibold">
        Customize
      </button>
      <RoundButton label="Settings" onClick={onOpenSettings} className="shrink-0" focusKey="open-settings">
        <Settings className="size-[15px]" strokeWidth={2} aria-hidden />
      </RoundButton>
    </header>
  )
}
