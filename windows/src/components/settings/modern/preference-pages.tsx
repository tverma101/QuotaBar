import { useId, useState } from "react"
import { useTranslation } from "react-i18next"
import { ShortcutRecorder } from "@/components/global-shortcut-section"
import { useAlwaysUpdateSetting } from "@/components/settings/always-update-section"
import { useLanguageRegionOptions } from "@/components/settings/language-region-section"
import {
  SettingsButton, SettingsCaption, SettingsGroup, SettingsNotice, SettingsRow, SettingsSelectRow, SettingsSwitchRow,
} from "@/components/settings/modern/settings-ui"
import { useDisplayOptions, useReduceAnimations } from "@/components/settings/use-display-options"
import { useModernAppearance } from "@/components/settings/use-modern-appearance"
import { useUsageAlertTest } from "@/components/settings/use-usage-alert-test"
import { usePlatform } from "@/hooks/app/use-platform"
import { useTranslatedSettingsOptions } from "@/hooks/use-translated-settings-options"
import { PANEL_STYLES, SHADOW_COLORS } from "@/lib/modern-appearance"
import { USAGE_ALERT_SOUND_OPTIONS } from "@/lib/settings"
import type { SettingsPageProps } from "@/pages/settings"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import { SpendPeriodSettings } from "./spend-period-settings"

const titled = <Value extends string>(values: readonly Value[]) =>
  values.map((value) => ({ value, label: value[0].toUpperCase() + value.slice(1) }))

export function GeneralPage({
  startOnLogin, onStartOnLoginChange, startOnLoginError, startHidden, onStartHiddenChange,
  globalShortcut, onGlobalShortcutChange, updateStatus, onUpdateCheck, onUpdateInstall,
}: SettingsPageProps) {
  const { t } = useTranslation()
  const platform = usePlatform()
  const update = useAlwaysUpdateSetting(platform, updateStatus)
  const [shortcutError, setShortcutError] = useState<string | null>(null)
  return (
    <SettingsGroup title={t("modern.settingsPages.general.title")}>
      <SettingsSwitchRow label="Start on Login" checked={startOnLogin} onChange={onStartOnLoginChange} />
      <SettingsNotice error>
        {startOnLoginError ? `Couldn't update start on login: ${startOnLoginError}` : null}
      </SettingsNotice>
      <SettingsSwitchRow label="Start Hidden" checked={startHidden} onChange={onStartHiddenChange} />
      {update.available ? (
        <>
          <SettingsSwitchRow label="Always Update" checked={update.alwaysUpdate === true}
            disabled={update.saving || update.alwaysUpdate === null} onChange={(value) => void update.onChange(value)} />
          <SettingsCaption>Installs new versions while the window is closed, then restarts in the tray.</SettingsCaption>
          <SettingsNotice error>{update.error}</SettingsNotice>
          {update.ready && onUpdateInstall ? (
            <SettingsButton onClick={onUpdateInstall}>{t("appUpdate.install")}</SettingsButton>
          ) : onUpdateCheck ? (
            <SettingsButton disabled={update.busy} onClick={onUpdateCheck}>{t("appUpdate.check")}</SettingsButton>
          ) : null}
          <SettingsNotice error={update.note?.error}>{update.note?.text}</SettingsNotice>
        </>
      ) : null}
      <SettingsRow label="Global Shortcut">
        <ShortcutRecorder compact globalShortcut={globalShortcut} onGlobalShortcutChange={onGlobalShortcutChange}
          onError={setShortcutError} />
      </SettingsRow>
      {platform === "linux" ? (
        <SettingsCaption>Some Wayland desktops block global shortcuts unless you allow portal access.</SettingsCaption>
      ) : null}
      <SettingsNotice error>{shortcutError}</SettingsNotice>
    </SettingsGroup>
  )
}

export function AppearancePage({
  themeMode, onThemeModeChange, uiLayout, onUILayoutChange, modernDensity, onModernDensityChange,
  uiScale, onUIScaleChange, timeFormatMode, onTimeFormatModeChange, appLocale, onAppLocaleChange,
}: SettingsPageProps) {
  const { t } = useTranslation()
  const options = useTranslatedSettingsOptions()
  const { languageOptions } = useLanguageRegionOptions()
  const { appearance, message, change } = useModernAppearance()
  const { reduceAnimations, onChange: onReduceAnimationsChange } = useReduceAnimations()
  return (
    <SettingsGroup title={t("modern.settingsPages.appearance.title")}>
      <SettingsSelectRow label={t("settings.rows.theme")} value={themeMode} options={options.themeOptions} onChange={onThemeModeChange} />
      <SettingsSelectRow label="Panel Style" value={appearance.panelStyle} options={titled(PANEL_STYLES)}
        onChange={(panelStyle) => change({ ...appearance, panelStyle })} />
      {appearance.panelStyle === "offset" ? (
        <SettingsSelectRow label="Shadow Color" value={appearance.shadowColor} options={titled(SHADOW_COLORS)}
          onChange={(shadowColor) => change({ ...appearance, shadowColor })} />
      ) : null}
      {themeMode === "glass" ? <SettingsCaption>Glass takes precedence while it’s selected.</SettingsCaption> : null}
      <SettingsNotice error>{message}</SettingsNotice>
      <SettingsSelectRow label={t("settings.rows.layout")} value={uiLayout} options={options.uiLayoutOptions} onChange={onUILayoutChange} />
      <SettingsSelectRow label={t("settings.rows.density")} value={modernDensity} options={options.modernDensityOptions} onChange={onModernDensityChange} />
      <SettingsSelectRow label={t("settings.rows.interfaceScale")} value={uiScale} options={options.uiScaleOptions} onChange={onUIScaleChange} />
      <SettingsSelectRow label={t("settings.timeFormat.title")} value={timeFormatMode} options={options.timeFormatOptions} onChange={onTimeFormatModeChange} />
      <SettingsSelectRow label={t("settings.languageRegion.language")} value={appLocale} options={languageOptions} onChange={onAppLocaleChange} />
      <SettingsSwitchRow label={t("settings.rows.reduceAnimations")} checked={reduceAnimations}
        onChange={(value) => void onReduceAnimationsChange(value)} />
    </SettingsGroup>
  )
}

export function UsagePage({
  displayMode, onDisplayModeChange, resetTimerDisplayMode, onResetTimerDisplayModeChange,
  autoUpdateInterval, onAutoUpdateIntervalChange, displayCurrency, onDisplayCurrencyChange,
}: SettingsPageProps) {
  const { t } = useTranslation()
  const options = useTranslatedSettingsOptions()
  const { currencyOptions } = useLanguageRegionOptions()
  const { showTotalSpend, onTotalSpendChange } = useDisplayOptions()
  const alwaysShowPacing = useUsagePresentationStore((state) => state.alwaysShowPacing)
  const setAlwaysShowPacing = useUsagePresentationStore((state) => state.setAlwaysShowPacing)
  const showTurnedOffUsage = useUsagePresentationStore((state) => state.showTurnedOffUsage)
  const setShowTurnedOffUsage = useUsagePresentationStore((state) => state.setShowTurnedOffUsage)
  const showProviderBreakdown = useUsagePresentationStore((state) => state.showProviderBreakdown)
  const setShowProviderBreakdown = useUsagePresentationStore((state) => state.setShowProviderBreakdown)
  const [failed, setFailed] = useState<string | null>(null)
  return (
    <SettingsGroup title={t("modern.settingsPages.usage.title")}>
      <SettingsSelectRow label={t("settings.rows.showUsageAs")} value={displayMode} options={options.displayModeOptions} onChange={onDisplayModeChange} />
      <SettingsSelectRow label={t("settings.rows.resetTimes")} value={resetTimerDisplayMode} onChange={onResetTimerDisplayModeChange}
        options={[
          { value: "relative" as const, label: t("settings.rows.countdown") },
          { value: "absolute" as const, label: t("settings.rows.exactTime") },
        ]} />
      <SettingsSelectRow label={t("settings.rows.refreshEvery")} value={autoUpdateInterval} options={options.autoUpdateOptions} onChange={onAutoUpdateIntervalChange} />
      <SettingsSwitchRow label="Always Show Pacing" checked={alwaysShowPacing} onChange={(value) => {
        setFailed(null)
        void setAlwaysShowPacing(value).catch((error) => {
          console.error("Save Always Show Pacing:", error)
          setFailed("Couldn’t save Always Show Pacing.")
        })
      }} />
      <SettingsSelectRow label={t("settings.rows.currency")} value={displayCurrency} options={currencyOptions} onChange={onDisplayCurrencyChange} />
      {displayCurrency === "auto" ? <SettingsCaption>{t("settings.languageRegion.currencyAutoHint")}</SettingsCaption> : null}
      <SettingsSwitchRow label="Show Total Spend" checked={showTotalSpend} onChange={(value) => void onTotalSpendChange(value)} />
      {showTotalSpend && (
        <SettingsSwitchRow label="Show Provider Breakdown" checked={showProviderBreakdown} onChange={(value) => {
          setFailed(null)
          void setShowProviderBreakdown(value).catch((error) => {
            console.error("Save Show Provider Breakdown:", error)
            setFailed("Couldn’t save Show Provider Breakdown.")
          })
        }} />
      )}
      {showTotalSpend && <SpendPeriodSettings />}
      <SettingsSwitchRow label="Show Turned-Off Providers" checked={showTurnedOffUsage} onChange={(value) => {
        setFailed(null)
        void setShowTurnedOffUsage(value).catch((error) => {
          console.error("Save Show Turned-Off Providers:", error)
          setFailed("Couldn’t save Show Turned-Off Providers.")
        })
      }} />
      <SettingsNotice error>{failed}</SettingsNotice>
    </SettingsGroup>
  )
}

const SPIKE_OPTIONS = ([25, 50, 100] as const).map((value) => ({ value, label: `${value}%` }))

export function NotificationsPage({
  usageAlertEnabled, onUsageAlertEnabledChange, usageAlertThreshold, onUsageAlertThresholdChange,
  customUsageAlertThreshold, onUsageAlertCustomThresholdChange, usageAlertSound, onUsageAlertSoundChange,
  usagePaceAlertEnabled, onUsagePaceAlertEnabledChange, usageSpikeAlertEnabled, onUsageSpikeAlertEnabledChange,
  usageSpikeAlertThresholdPct, onUsageSpikeAlertThresholdPctChange,
}: SettingsPageProps) {
  const { t } = useTranslation()
  const { usageAlertThresholdOptions } = useTranslatedSettingsOptions()
  const test = useUsageAlertTest(usageAlertSound)
  const customId = useId()
  return (
    <SettingsGroup title={t("modern.settingsPages.notifications.title")}>
      <SettingsSwitchRow label="Usage Alerts" checked={usageAlertEnabled} onChange={onUsageAlertEnabledChange} />
      {usageAlertEnabled ? (
        <>
          <SettingsSelectRow label="Alert When Left" value={usageAlertThreshold} options={usageAlertThresholdOptions}
            onChange={onUsageAlertThresholdChange} />
          {usageAlertThreshold === "custom" ? (
            <SettingsRow label={<label htmlFor={customId}>Custom Threshold (%)</label>}>
              <input id={customId} type="number" min={1} max={99} className="modern-field w-16 px-2 text-right text-xs"
                value={customUsageAlertThreshold ?? ""}
                onChange={(event) => {
                  const next = Number.parseInt(event.target.value, 10)
                  onUsageAlertCustomThresholdChange(Number.isFinite(next) ? Math.max(1, Math.min(99, next)) : null)
                }} />
            </SettingsRow>
          ) : null}
          <SettingsSwitchRow label="On Pace to Run Out" checked={usagePaceAlertEnabled} onChange={onUsagePaceAlertEnabledChange} />
          <SettingsSwitchRow label="Weekly Spend Jump" checked={usageSpikeAlertEnabled} onChange={onUsageSpikeAlertEnabledChange} />
          {usageSpikeAlertEnabled ? (
            <SettingsSelectRow label="Jump of at Least" value={usageSpikeAlertThresholdPct} options={SPIKE_OPTIONS}
              onChange={onUsageSpikeAlertThresholdPctChange} />
          ) : null}
          <SettingsSelectRow label="Sound" value={usageAlertSound} options={USAGE_ALERT_SOUND_OPTIONS} onChange={onUsageAlertSoundChange} />
          <SettingsButton onClick={test.send}>Send Test Alert</SettingsButton>
          <SettingsNotice error={test.message?.error}>{test.message?.text}</SettingsNotice>
        </>
      ) : null}
    </SettingsGroup>
  )
}
