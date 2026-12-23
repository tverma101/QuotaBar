import {
  Bell, ChartColumn, Lock, Paintbrush, PanelBottom, Settings, SquareTerminal, Users, type LucideIcon,
} from "lucide-react"
import { useTranslation } from "react-i18next"
import { GroupCard } from "@/components/modern/mac-ui"
import { AccountsPage } from "@/components/settings/modern/accounts-page"
import { AppearancePage, GeneralPage, NotificationsPage, UsagePage } from "@/components/settings/modern/preference-pages"
import { HistoryPage, PrivacyPage, ToolsPage } from "@/components/settings/modern/data-pages"
import { TrayPage } from "@/components/settings/modern/tray-page"
import { SettingsPageRow } from "@/components/settings/modern/settings-ui"
import { SETTINGS_PAGES, type SettingsPageId } from "@/lib/settings-pages"
import type { SettingsPageProps } from "@/pages/settings"

const ICONS: Record<typeof SETTINGS_PAGES[number], LucideIcon> = {
  general: Settings,
  appearance: Paintbrush,
  tray: PanelBottom,
  usage: ChartColumn,
  notifications: Bell,
  accounts: Users,
  privacy: Lock,
  tools: SquareTerminal,
}

/** Settings in the Modern layout: an index of pages, like the Mac app. */
export function ModernSettings({ page, onOpenPage, ...props }: SettingsPageProps & {
  page?: SettingsPageId
  onOpenPage: (page: SettingsPageId) => void
}) {
  return (
    <div className="mac-settings space-y-[18px]">
      <PageContent page={page} onOpenPage={onOpenPage} props={props} />
    </div>
  )
}

function PageContent({ page, onOpenPage, props }: {
  page?: SettingsPageId
  onOpenPage: (page: SettingsPageId) => void
  props: SettingsPageProps
}) {
  switch (page) {
    case "general": return <GeneralPage {...props} />
    case "appearance": return <AppearancePage {...props} />
    case "tray": return <TrayPage {...props} />
    case "usage": return <UsagePage {...props} />
    case "notifications": return <NotificationsPage {...props} />
    case "accounts": return <AccountsPage {...props} />
    case "privacy": return <PrivacyPage {...props} onOpenHistory={() => onOpenPage("history")} />
    case "history": return <HistoryPage {...props} />
    case "tools": return <ToolsPage />
    case undefined: return <SettingsIndex onOpenPage={onOpenPage} />
  }
}

function SettingsIndex({ onOpenPage }: { onOpenPage: (page: SettingsPageId) => void }) {
  const { t } = useTranslation()
  return (
    <GroupCard className="divide-y divide-hairline px-3">
      {SETTINGS_PAGES.map((id) => (
        <SettingsPageRow key={id} icon={ICONS[id]} focusKey={`settings-page:${id}`}
          title={t(`modern.settingsPages.${id}.title`)}
          subtitle={t(`modern.settingsPages.${id}.subtitle`)}
          onOpen={() => onOpenPage(id)} />
      ))}
    </GroupCard>
  )
}
