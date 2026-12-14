import { Bell, ChartNoAxesColumn, ChevronRight, LockKeyhole, Paintbrush, Settings, Terminal } from "lucide-react"
import { GroupCard } from "@/components/modern/mac-ui"
import { cn } from "@/lib/utils"

export const SETTINGS_SECTIONS = {
  general: { title: "General", description: "Launch and keyboard shortcut", icon: Settings },
  appearance: { title: "Appearance", description: "Theme, density, and motion", icon: Paintbrush },
  usage: { title: "Usage & System Tray", description: "Meters, reset times, and tray icons", icon: ChartNoAxesColumn },
  notifications: { title: "Notifications", description: "Quota and reset alerts", icon: Bell },
  privacy: { title: "Privacy & Data", description: "Account visibility and local history", icon: LockKeyhole },
  tools: { title: "Tools & Support", description: "Provider accounts, logs, and reset", icon: Terminal },
} as const

export type ModernSettingsSection = keyof typeof SETTINGS_SECTIONS

export function SettingsIndex({ compact, onSelect }: {
  compact: boolean
  onSelect: (section: ModernSettingsSection) => void
}) {
  return (
    <GroupCard className="modern-settings-index">
      {(Object.keys(SETTINGS_SECTIONS) as ModernSettingsSection[]).map((section) => {
        const { title, description, icon: Icon } = SETTINGS_SECTIONS[section]
        return (
          <button
            key={section}
            type="button"
            aria-label={title}
            aria-describedby={`modern-settings-${section}`}
            onClick={() => onSelect(section)}
            className={cn("modern-settings-index-row relative flex w-full items-center gap-[10px] px-3 text-left outline-none hover:bg-control focus-visible:bg-control", compact ? "min-h-[44px] py-1.5" : "min-h-[50px] py-[9px]")}
          >
            <Icon className="size-[18px] shrink-0 p-0.5" aria-hidden />
            <span className="min-w-0 flex-1">
              <span className={cn("block font-semibold", compact ? "text-[15px] leading-[18px]" : "text-[16px] leading-[19px]")}>{title}</span>
              <span id={`modern-settings-${section}`} className={cn("block text-muted-foreground", compact ? "text-[9px] leading-[11px]" : "text-[10px] leading-[12px]")}>{description}</span>
            </span>
            <ChevronRight className="size-[13px] shrink-0 text-muted-foreground/55" aria-hidden />
          </button>
        )
      })}
    </GroupCard>
  )
}
