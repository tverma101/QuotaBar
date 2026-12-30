import { useTranslation } from "react-i18next"
import { SettingsGroup, SettingsRow, SettingsSwitchRow } from "@/components/settings/modern/settings-ui"
import { TrayIconStylePicker, useTrayReadout } from "@/components/settings/tray-icon-style"
import { useDisplayOptions } from "@/components/settings/use-display-options"
import { TrayReadoutDialog } from "@/components/tray-readout-dialog"
import type { SettingsPageProps } from "@/pages/settings"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { TraySnoozeSettings } from "@/components/settings/modern/tray-snooze-settings"

export function TrayPage({
  plugins, menubarIconStyle, onMenubarIconStyleChange, preferMenubarWeeklyLimit, onPreferMenubarWeeklyLimitChange,
  traySettingsPreview, onSetTrayReadout,
}: SettingsPageProps) {
  const { t } = useTranslation()
  const tray = useTrayReadout({ plugins, menubarIconStyle, onMenubarIconStyleChange, traySettingsPreview, usePins: true })
  const { showTrayInsight, onTrayInsightChange } = useDisplayOptions()
  const hideCodex = useModernLayoutStore((state) => state.suppressCodexTray === true)
  const setHideCodex = useModernLayoutStore((state) => state.setSuppressCodexTray)
  const followed = tray.current
    ? `${plugins.find((plugin) => plugin.id === tray.current?.pluginId)?.name ?? ""} · ${tray.current.lineLabel}`
    : null
  return (
    <>
      <SettingsGroup title="Icon Style">
        <div className="px-3 py-2">
          <TrayIconStylePicker value={menubarIconStyle} onPick={tray.pickStyle} traySettingsPreview={traySettingsPreview} />
        </div>
        {followed ? (
          <SettingsRow label="Follows">
            <button type="button" className="modern-control modern-button min-w-0 truncate"
              aria-label={`${t("settings.trayIcon.configureReadout")}: ${followed}`} onClick={tray.configure}>
              {followed}
            </button>
          </SettingsRow>
        ) : null}
      </SettingsGroup>
      <SettingsGroup title="Visibility">
        <SettingsSwitchRow label="Prefer Weekly Limits" checked={preferMenubarWeeklyLimit} onChange={onPreferMenubarWeeklyLimitChange} />
        <SettingsSwitchRow label="Hide All Codex Accounts" checked={hideCodex} onChange={setHideCodex} />
        <SettingsSwitchRow label="Top Insight in Tooltip" checked={showTrayInsight} onChange={(value) => void onTrayInsightChange(value)} />
      </SettingsGroup>
      <TraySnoozeSettings />
      <TrayReadoutDialog
        dialog={tray.dialog}
        plugins={plugins}
        onClose={tray.close}
        onApply={(pluginId, lineLabel, nextStyle) => {
          onSetTrayReadout(pluginId, lineLabel)
          if (nextStyle !== menubarIconStyle) onMenubarIconStyleChange(nextStyle)
          tray.close()
        }}
      />
    </>
  )
}
