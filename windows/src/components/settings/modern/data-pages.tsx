import { useMemo } from "react"
import { isTauri } from "@tauri-apps/api/core"
import { openUrl } from "@tauri-apps/plugin-opener"
import { useTranslation } from "react-i18next"
import { useScreenShareSetting } from "@/components/settings/screen-share-section"
import { PortableProfileSettings } from "@/components/settings/modern/portable-profile-settings"
import { SavedLayoutsSection } from "@/components/settings/modern/saved-layouts-section"
import {
  SettingsButton, SettingsCaption, SettingsGroup, SettingsMenu, SettingsNotice, SettingsSelectRow, SettingsSwitchRow,
} from "@/components/settings/modern/settings-ui"
import { UsageHistoryDetails, useUsageHistorySettings } from "@/components/settings/usage-history-settings"
import { useResetAllSettings } from "@/components/settings/use-reset-all-settings"
import { LOCAL_API_BASE, LOCAL_API_ENDPOINTS, useLocalApiCopy, useSupportTools } from "@/components/settings/use-support-tools"
import { useTranslatedSettingsOptions } from "@/hooks/use-translated-settings-options"
import { FORK_REPO_URL } from "@/lib/fork-meta"
import { LOG_LEVEL_OPTIONS } from "@/lib/log-level"
import type { SettingsPageProps } from "@/pages/settings"

export function PrivacyPage({ showAccountIdentity, onShowAccountIdentityChange, onOpenHistory }: SettingsPageProps & {
  onOpenHistory: () => void
}) {
  const screenShare = useScreenShareSetting()
  const history = useUsageHistorySettings()
  const { usageHistoryRetentionOptions } = useTranslatedSettingsOptions()
  const desktop = isTauri()
  return (
    <>
      <SettingsGroup title="Privacy">
        {screenShare.available ? (
          <>
            <SettingsSwitchRow label="Hide From Screen Share" checked={screenShare.enabled}
              onChange={(value) => void screenShare.onChange(value)} />
            <SettingsCaption>The window shows as a blank area in shares and recordings. The tray icon stays visible.</SettingsCaption>
            <SettingsNotice error>{screenShare.error}</SettingsNotice>
          </>
        ) : null}
        <SettingsSwitchRow label="Hide Account Names" checked={!showAccountIdentity}
          onChange={(hidden) => onShowAccountIdentityChange(!hidden)} />
      </SettingsGroup>
      <SettingsGroup title="Usage History">
        <SettingsSwitchRow label="Save History" checked={history.persist} disabled={!desktop || !history.hydrated}
          onChange={(value) => void history.setPersist(value)} />
        <SettingsCaption>{desktop ? "Stays on this computer and is never uploaded." : "History is only available in the desktop app."}</SettingsCaption>
        {history.persist ? (
          <SettingsSelectRow label="Keep For" value={history.retentionDays} options={usageHistoryRetentionOptions}
            onChange={(days) => void history.setRetention(days)} />
        ) : null}
        {desktop && history.hydrated ? (
          <>
            <SettingsButton focusKey="settings-page:history" onClick={onOpenHistory}>View Saved History</SettingsButton>
            <SettingsButton disabled={history.exporting} onClick={() => void history.exportAll()}>
              {history.exporting ? "Exporting…" : "Export to Folder…"}
            </SettingsButton>
            <SettingsButton destructive onClick={() => void history.clear()}>Clear History…</SettingsButton>
          </>
        ) : null}
        <SettingsNotice>{history.exportMsg}</SettingsNotice>
        <SettingsNotice error>{history.msg}</SettingsNotice>
      </SettingsGroup>
    </>
  )
}

export function HistoryPage({ plugins, showAccountIdentity }: SettingsPageProps) {
  const history = useUsageHistorySettings()
  const accountNames = useMemo(() => new Map(plugins.map((plugin) => [plugin.id, plugin.name])), [plugins])
  return (
    <SettingsGroup title="Saved History">
      <div className="space-y-3 px-3 py-2 text-[13px]">
        <UsageHistoryDetails history={history} accountNames={accountNames} showAccountIdentity={showAccountIdentity} />
      </div>
      <SettingsNotice error>{history.msg}</SettingsNotice>
      <SettingsButton onClick={() => void history.reload()}>Refresh</SettingsButton>
    </SettingsGroup>
  )
}

export function ToolsPage() {
  const { t } = useTranslation()
  const api = useLocalApiCopy()
  const support = useSupportTools()
  const { busy, reset } = useResetAllSettings()
  return (
    <>
      <SavedLayoutsSection />
      <PortableProfileSettings />
      <SettingsGroup title="Local API">
        <div className="settings-row px-3">
          <SettingsMenu label="Copy API Command" className="modern-control modern-button w-full"
            items={LOCAL_API_ENDPOINTS.map((path) => ({ label: path, onSelect: () => void api.copy(path) }))}>
            Copy API Command…
          </SettingsMenu>
        </div>
        <SettingsCaption>Reads your usage from <span className="font-mono">{LOCAL_API_BASE}</span> while QuotaBar runs.</SettingsCaption>
        <SettingsNotice>{api.message}</SettingsNotice>
      </SettingsGroup>
      <SettingsGroup title="Advanced">
        <SettingsSelectRow label="Log Level" value={support.logLevel} options={LOG_LEVEL_OPTIONS}
          onChange={(level) => void support.changeLogLevel(level)} />
        <SettingsButton onClick={() => void support.copyLogTail()}>Copy Recent Log</SettingsButton>
        <SettingsButton onClick={() => void support.copyTriagePrompt()}>Copy Agent Prompt</SettingsButton>
        <SettingsCaption>Paste the agent prompt into Claude Code, Codex, or another coding agent to diagnose a problem. Private details are removed where found. Check before you share.</SettingsCaption>
        <SettingsNotice>{support.bundleMessage}</SettingsNotice>
        <SettingsButton onClick={() => void support.copyLogPath()}>Copy Log Path</SettingsButton>
        <SettingsButton onClick={() => void support.revealLog()}>Open Log Folder</SettingsButton>
        <SettingsNotice>{support.logMessage}</SettingsNotice>
        <SettingsButton onClick={() => { openUrl(`${FORK_REPO_URL}/issues/new/choose`).catch(console.error) }}>Report an Issue</SettingsButton>
        <SettingsButton destructive disabled={busy} onClick={() => void reset()}>{t("settings.rows.resetAll")}</SettingsButton>
        {support.osLine ? <SettingsCaption>{support.osLine}</SettingsCaption> : null}
      </SettingsGroup>
    </>
  )
}
