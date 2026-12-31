import { probeStartFailedIds } from "@/lib/probe-start-error"
import { useCallback, useEffect } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import {
  disable as disableAutostart,
  enable as enableAutostart,
  isEnabled as isAutostartEnabled,
} from "@tauri-apps/plugin-autostart"
import type { PluginMeta } from "@/lib/plugin-types"
import {
  arePluginSettingsEqual,
  DEFAULT_APP_LOCALE,
  DEFAULT_AUTO_UPDATE_INTERVAL,
  DEFAULT_DISPLAY_CURRENCY,
  DEFAULT_UI_SCALE,
  DEFAULT_DISPLAY_MODE,
  DEFAULT_GLOBAL_SHORTCUT,
  DEFAULT_USAGE_ALERT_CUSTOM_THRESHOLD,
  DEFAULT_USAGE_ALERT_ENABLED,
  DEFAULT_USAGE_ALERT_SOUND,
  DEFAULT_USAGE_PACE_ALERT_ENABLED,
  DEFAULT_USAGE_SPIKE_ALERT_ENABLED,
  DEFAULT_USAGE_SPIKE_ALERT_THRESHOLD_PCT,
  DEFAULT_USAGE_ALERT_THRESHOLD,
  DEFAULT_MENUBAR_ICON_STYLE,
  DEFAULT_PREFER_MENUBAR_WEEKLY_LIMIT,
  DEFAULT_RESET_TIMER_DISPLAY_MODE,
  DEFAULT_SHOW_ACCOUNT_IDENTITY,
  DEFAULT_SHOW_TOTAL_SPEND,
  DEFAULT_TOTAL_SPEND_METRIC,
  DEFAULT_SHOW_TRAY_ICON,
  DEFAULT_SHOW_TRAY_INSIGHT,
  DEFAULT_START_HIDDEN,
  DEFAULT_START_ON_LOGIN,
  DEFAULT_THEME_MODE,
  DEFAULT_UI_LAYOUT,
  DEFAULT_MODERN_DENSITY,
  DEFAULT_TIME_FORMAT_MODE,
  getEnabledPluginIds,
  loadAutoUpdateInterval,
  loadUIScale,
  loadDisplayMode,
  loadGlobalShortcut,
  loadUsageAlertCustomThreshold,
  loadUsageAlertEnabled,
  loadUsageAlertSound,
  loadUsagePaceAlertEnabled,
  loadUsageSpikeAlertEnabled,
  loadUsageSpikeAlertThresholdPct,
  loadUsageAlertThreshold,
  loadMenubarIconStyle,
  migrateLegacyTraySettings,
  migrateWindsurfToDevin,
  loadPreferMenubarWeeklyLimit,
  loadPluginSettings,
  loadResetTimerDisplayMode,
  loadShowAccountIdentity,
  loadShowTrayIcon,
  loadShowTrayInsight,
  loadShowTotalSpend,
  loadTotalSpendMetric,
  loadStartHidden,
  loadStartOnLogin,
  saveStartOnLogin,
  loadThemeMode,
  loadUILayout,
  loadModernDensity,
  loadModernAppearance,
  loadTimeFormatMode,
  loadAppLocale,
  loadDisplayCurrency,
  mergeStoredProviderAccounts,
  normalizePluginSettings,
  listNewlyBundledPluginIds,
  loadNotifiedNewProviders,
  saveNotifiedNewProviders,
  resolveOnboardingComplete,
  savePluginSettings,
  type AutoUpdateIntervalMinutes,
  type DisplayMode,
  type GlobalShortcut,
  type MenubarIconStyle,
  type PluginSettings,
  type ResetTimerDisplayMode,
  type ThemeMode,
  type UILayout,
  type ModernDensity,
  type TimeFormatMode,
  type AppLocale,
  type DisplayCurrency,
  type UIScale,
  type UsageAlertSound,
  type UsageAlertThreshold,
} from "@/lib/settings"
import { sendNotificationAsync } from "@/lib/notification"
import { hydrateModernLayoutStore } from "@/stores/modern-layout-store"
import { useSettingsSaveStore } from "@/stores/settings-save-store"
import { DEFAULT_MODERN_APPEARANCE, type ModernAppearance } from "@/lib/modern-appearance"

/** Load one preference and fall back to its default, logging the failure. */
async function loadWithFallback<T>(
  load: () => Promise<T>,
  fallback: T,
  errorMessage: string,
): Promise<T> {
  try {
    return await load()
  } catch (error) {
    console.error(errorMessage, error)
    return fallback
  }
}

type UseSettingsBootstrapArgs = {
  setPluginSettings: (value: PluginSettings | null) => void
  setPluginsMeta: (value: PluginMeta[]) => void
  setAutoUpdateInterval: (value: AutoUpdateIntervalMinutes) => void
  setThemeMode: (value: ThemeMode) => void
  setUILayout: (value: UILayout) => void
  setModernDensity: (value: ModernDensity) => void
  setModernAppearance: (value: ModernAppearance) => void
  setDisplayMode: (value: DisplayMode) => void
  setResetTimerDisplayMode: (value: ResetTimerDisplayMode) => void
  setTimeFormatMode: (value: TimeFormatMode) => void
  setAppLocale: (value: AppLocale) => void
  setDisplayCurrency: (value: DisplayCurrency) => void
  setGlobalShortcut: (value: GlobalShortcut) => void
  setStartHidden: (value: boolean) => void
  setStartOnLogin: (value: boolean) => void
  setShowAccountIdentity: (value: boolean) => void
  setMenubarIconStyle: (value: MenubarIconStyle) => void
  setPreferMenubarWeeklyLimit: (value: boolean) => void
  setUIScale: (value: UIScale) => void
  setShowTrayIcon: (value: boolean) => void
  setShowTrayInsight: (value: boolean) => void
  setShowTotalSpend: (value: boolean) => void
  setTotalSpendMetric: (value: string) => void
  setUsageAlertEnabled: (value: boolean) => void
  setUsageAlertThreshold: (value: UsageAlertThreshold) => void
  setCustomUsageAlertThreshold: (value: number | null) => void
  setUsageAlertSound: (value: UsageAlertSound) => void
  setUsagePaceAlertEnabled: (value: boolean) => void
  setUsageSpikeAlertEnabled: (value: boolean) => void
  setUsageSpikeAlertThresholdPct: (value: import("@/lib/settings").UsageSpikeAlertThresholdPct) => void
  setOnboardingComplete: (value: boolean) => void
  setLoadingForPlugins: (ids: string[]) => void
  setErrorForPlugins: (ids: string[], error: string) => void
  startBatch: (pluginIds?: string[], refreshHistory?: true) => Promise<string[] | undefined>
}

export function useSettingsBootstrap({
  setPluginSettings,
  setPluginsMeta,
  setAutoUpdateInterval,
  setThemeMode,
  setUILayout,
  setModernDensity,
  setModernAppearance,
  setDisplayMode,
  setResetTimerDisplayMode,
  setTimeFormatMode,
  setAppLocale,
  setDisplayCurrency,
  setGlobalShortcut,
  setStartHidden,
  setStartOnLogin,
  setShowAccountIdentity,
  setMenubarIconStyle,
  setPreferMenubarWeeklyLimit,
  setUIScale,
  setShowTrayIcon,
  setShowTrayInsight,
  setShowTotalSpend,
  setTotalSpendMetric,
  setUsageAlertEnabled,
  setUsageAlertThreshold,
  setCustomUsageAlertThreshold,
  setUsageAlertSound,
  setUsagePaceAlertEnabled,
  setUsageSpikeAlertEnabled,
  setUsageSpikeAlertThresholdPct,
  setOnboardingComplete,
  setLoadingForPlugins,
  setErrorForPlugins,
  startBatch,
}: UseSettingsBootstrapArgs) {
  const applyStartOnLogin = useCallback(async (value: boolean) => {
    if (!isTauri()) return
    const currentlyEnabled = await isAutostartEnabled()
    if (currentlyEnabled === value) return

    if (value) {
      await enableAutostart()
      return
    }

    await disableAutostart()
  }, [])

  useEffect(() => {
    let isMounted = true

    const loadSettings = async () => {
      try {
        // Start independent native reads together; each one is a separate IPC round trip.
        const pluginsPromise = invoke<PluginMeta[]>("list_plugins")
        const accountsPromise = invoke<Array<{
          instanceId: string
          baseProviderId: string
          label: string
        }>>("list_provider_accounts").then(
          (accounts) => ({ accounts, error: null as unknown }),
          (error) => ({ accounts: null, error }),
        )
        const settingsPromise = loadPluginSettings()
        const onboardingPromise = resolveOnboardingComplete().catch((error) => {
          console.error("Failed to resolve onboarding state:", error)
          return false
        })

        const [availablePlugins, storedSettings, onboardingDone] = await Promise.all([
          pluginsPromise,
          settingsPromise,
          onboardingPromise,
        ])
        if (!isMounted) return
        setPluginsMeta(availablePlugins)

        const migratedSettings = migrateWindsurfToDevin(storedSettings)

        const normalized = normalizePluginSettings(migratedSettings, availablePlugins)
        let settings = normalized
        const accountsResult = await accountsPromise
        if (accountsResult.error) {
          console.error("Failed to sync provider accounts into plugin settings:", accountsResult.error)
        } else if (accountsResult.accounts) {
          settings = mergeStoredProviderAccounts(normalized, accountsResult.accounts, availablePlugins)
        }
        if (!arePluginSettingsEqual(migratedSettings, settings)) {
          await savePluginSettings(settings)
        }

        // #838: after update, newly bundled providers appear disabled — notify once.
        if (onboardingDone) {
          try {
            const newlyBundled = listNewlyBundledPluginIds(
              migratedSettings.order,
              availablePlugins,
            )
            if (newlyBundled.length > 0) {
              const already = await loadNotifiedNewProviders()
              const toNotify = newlyBundled.filter((id) => !already.includes(id))
              if (toNotify.length > 0) {
                const names = toNotify
                  .map((id) => availablePlugins.find((p) => p.id === id)?.name ?? id)
                  .join(", ")
                await saveNotifiedNewProviders([...already, ...toNotify])
                void sendNotificationAsync({
                  title: "New providers available",
                  body: `${names} — enable in Settings when you want them.`,
                }).catch((error) => {
                  console.error("Failed to notify about new providers:", error)
                })
              }
            }
          } catch (error) {
            console.error("Failed to notify about new providers:", error)
          }
        }

        // Every store read is a native IPC round trip. Load the independent
        // preferences together instead of serializing ~30 round trips.
        const modernAppearance = loadWithFallback(
          loadModernAppearance,
          DEFAULT_MODERN_APPEARANCE,
          "Failed to load panel appearance:",
        )
        const layoutHydrated = Promise.resolve()
          .then(hydrateModernLayoutStore)
          .catch((error) => {
            console.error("Failed to hydrate modern layout store:", error)
          })

        const [
          storedInterval,
          storedThemeMode,
          storedUILayout,
          storedModernDensity,
          storedDisplayMode,
          storedResetTimerDisplayMode,
          storedTimeFormatMode,
          storedAppLocale,
          storedDisplayCurrency,
          storedGlobalShortcut,
          storedStartOnLogin,
          storedStartHidden,
          storedShowAccountIdentity,
          storedShowTrayIcon,
          storedShowTrayInsight,
          storedShowTotalSpend,
          storedTotalSpendMetric,
          storedPreferMenubarWeeklyLimit,
          storedUIScale,
          storedUsageAlertEnabled,
          storedUsageAlertThreshold,
          storedUsageAlertCustomThreshold,
          storedUsageAlertSound,
          storedUsagePaceAlertEnabled,
          storedUsageSpikeAlertEnabled,
          storedUsageSpikeAlertThresholdPct,
        ] = await Promise.all([
          loadWithFallback(loadAutoUpdateInterval, DEFAULT_AUTO_UPDATE_INTERVAL, "Failed to load auto-update interval:"),
          loadWithFallback(loadThemeMode, DEFAULT_THEME_MODE, "Failed to load theme mode:"),
          loadWithFallback(loadUILayout, DEFAULT_UI_LAYOUT, "Failed to load UI layout:"),
          loadWithFallback(loadModernDensity, DEFAULT_MODERN_DENSITY, "Failed to load modern density:"),
          loadWithFallback(loadDisplayMode, DEFAULT_DISPLAY_MODE, "Failed to load display mode:"),
          loadWithFallback(loadResetTimerDisplayMode, DEFAULT_RESET_TIMER_DISPLAY_MODE, "Failed to load reset timer display mode:"),
          loadWithFallback(loadTimeFormatMode, DEFAULT_TIME_FORMAT_MODE, "Failed to load time format mode:"),
          loadWithFallback(loadAppLocale, DEFAULT_APP_LOCALE, "Failed to load app locale:"),
          loadWithFallback(loadDisplayCurrency, DEFAULT_DISPLAY_CURRENCY, "Failed to load display currency:"),
          loadWithFallback(loadGlobalShortcut, DEFAULT_GLOBAL_SHORTCUT, "Failed to load global shortcut:"),
          loadWithFallback(loadStartOnLogin, DEFAULT_START_ON_LOGIN, "Failed to load start on login:"),
          loadWithFallback(loadStartHidden, DEFAULT_START_HIDDEN, "Failed to load start hidden:"),
          loadWithFallback(loadShowAccountIdentity, DEFAULT_SHOW_ACCOUNT_IDENTITY, "Failed to load account identity visibility:"),
          loadWithFallback(loadShowTrayIcon, DEFAULT_SHOW_TRAY_ICON, "Failed to load show tray icon:"),
          loadWithFallback(loadShowTrayInsight, DEFAULT_SHOW_TRAY_INSIGHT, "Failed to load show tray insight:"),
          loadWithFallback(loadShowTotalSpend, DEFAULT_SHOW_TOTAL_SPEND, "Failed to load show total spend:"),
          loadWithFallback(loadTotalSpendMetric, DEFAULT_TOTAL_SPEND_METRIC, "Failed to load total spend metric:"),
          loadWithFallback(loadPreferMenubarWeeklyLimit, DEFAULT_PREFER_MENUBAR_WEEKLY_LIMIT, "Failed to load menubar weekly limit preference:"),
          loadWithFallback(loadUIScale, DEFAULT_UI_SCALE, "Failed to load UI scale:"),
          loadWithFallback(loadUsageAlertEnabled, DEFAULT_USAGE_ALERT_ENABLED, "Failed to load usage alert enabled:"),
          loadWithFallback(loadUsageAlertThreshold, DEFAULT_USAGE_ALERT_THRESHOLD, "Failed to load usage alert threshold:"),
          loadWithFallback(loadUsageAlertCustomThreshold, DEFAULT_USAGE_ALERT_CUSTOM_THRESHOLD, "Failed to load usage alert custom threshold:"),
          loadWithFallback(loadUsageAlertSound, DEFAULT_USAGE_ALERT_SOUND, "Failed to load usage alert sound:"),
          loadWithFallback(loadUsagePaceAlertEnabled, DEFAULT_USAGE_PACE_ALERT_ENABLED, "Failed to load usage pace alert enabled:"),
          loadWithFallback(loadUsageSpikeAlertEnabled, DEFAULT_USAGE_SPIKE_ALERT_ENABLED, "Failed to load usage spike alert enabled:"),
          loadWithFallback(loadUsageSpikeAlertThresholdPct, DEFAULT_USAGE_SPIKE_ALERT_THRESHOLD_PCT, "Failed to load usage spike alert threshold:"),
        ])

        let currentStartOnLogin = storedStartOnLogin
        await Promise.all([
          loadWithFallback(
            async () => {
              // Task Manager and Windows Settings can turn startup off. Show what the
              // system will do; only the user's own toggle changes it.
              if (!isTauri()) return
              const systemStartOnLogin = await isAutostartEnabled()
              if (systemStartOnLogin === storedStartOnLogin) return
              currentStartOnLogin = systemStartOnLogin
              await saveStartOnLogin(systemStartOnLogin)
            },
            undefined as void,
            "Failed to read start on login state:",
          ),
          loadWithFallback(
            migrateLegacyTraySettings,
            undefined as void,
            "Failed to migrate legacy tray settings:",
          ),
        ])

        // Legacy tray migration can write menubarIconStyle, so read it after.
        const storedMenubarIconStyle = await loadWithFallback(
          loadMenubarIconStyle,
          DEFAULT_MENUBAR_ICON_STYLE,
          "Failed to load menubar icon style:",
        )

        const [storedModernAppearance] = await Promise.all([modernAppearance, layoutHydrated])
        if (isMounted) {
          setModernAppearance(storedModernAppearance)
          setPluginSettings(settings)
          setAutoUpdateInterval(storedInterval)
          setThemeMode(storedThemeMode)
          setUILayout(storedUILayout)
          setModernDensity(storedModernDensity)
          setDisplayMode(storedDisplayMode)
          setResetTimerDisplayMode(storedResetTimerDisplayMode)
          setTimeFormatMode(storedTimeFormatMode)
          setAppLocale(storedAppLocale)
          setDisplayCurrency(storedDisplayCurrency)
          setGlobalShortcut(storedGlobalShortcut)
          setStartOnLogin(currentStartOnLogin)
          setStartHidden(storedStartHidden)
          setShowAccountIdentity(storedShowAccountIdentity)
          setShowTrayIcon(storedShowTrayIcon)
          setShowTrayInsight(storedShowTrayInsight)
          setShowTotalSpend(storedShowTotalSpend)
          setTotalSpendMetric(storedTotalSpendMetric)
          setMenubarIconStyle(storedMenubarIconStyle)
          setPreferMenubarWeeklyLimit(storedPreferMenubarWeeklyLimit)
          setUIScale(storedUIScale)
          setUsageAlertEnabled(storedUsageAlertEnabled)
          setUsageAlertThreshold(storedUsageAlertThreshold)
          setCustomUsageAlertThreshold(storedUsageAlertCustomThreshold)
          setUsageAlertSound(storedUsageAlertSound)
          setUsagePaceAlertEnabled(storedUsagePaceAlertEnabled)
          setUsageSpikeAlertEnabled(storedUsageSpikeAlertEnabled)
          setUsageSpikeAlertThresholdPct(storedUsageSpikeAlertThresholdPct)
          useSettingsSaveStore.getState().setLoadFailed(false)
          setOnboardingComplete(onboardingDone)

          const knownBaseIds = new Set(availablePlugins.map((plugin) => plugin.id))
          const enabledIds = getEnabledPluginIds(settings).filter((id) => {
            if (knownBaseIds.size === 0) return true
            const baseId = settings.providerInstances?.[id]?.baseProviderId ?? id
            return knownBaseIds.has(baseId)
          })
          setLoadingForPlugins(enabledIds)
          try {
            await startBatch(enabledIds, true)
          } catch (error) {
            console.error("Failed to start probe batch:", error)
            if (isMounted) {
              setErrorForPlugins(probeStartFailedIds(error, enabledIds), "Failed to start probe")
            }
          }
        }
      } catch (e) {
        console.error("Failed to load plugin settings:", e)
        useSettingsSaveStore.getState().setLoadFailed(true)
      }
    }

    loadSettings()

    return () => {
      isMounted = false
    }
  }, [
    applyStartOnLogin,
    setAutoUpdateInterval,
    setCustomUsageAlertThreshold,
    setDisplayMode,
    setErrorForPlugins,
    setGlobalShortcut,
    setLoadingForPlugins,
    setMenubarIconStyle,
    setPreferMenubarWeeklyLimit,
    setPluginSettings,
    setPluginsMeta,
    setResetTimerDisplayMode,
    setShowTrayIcon,
    setShowTrayInsight,
    setShowTotalSpend,
    setTotalSpendMetric,
    setOnboardingComplete,
    setStartHidden,
    setStartOnLogin,
    setShowAccountIdentity,
    setThemeMode,
    setUILayout,
    setModernDensity,
    setModernAppearance,
    setTimeFormatMode,
    setAppLocale,
    setDisplayCurrency,
    setUIScale,
    setUsageAlertEnabled,
    setUsageAlertSound,
    setUsageAlertThreshold,
    startBatch,
  ])

  return {
    applyStartOnLogin,
  }
}
