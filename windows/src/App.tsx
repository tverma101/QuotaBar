import { probeStartFailedIds } from "@/lib/probe-start-error"
import { runPluginSettingsOperation } from "@/lib/plugin-settings-operation"
import { useCallback, useEffect, useMemo, useRef } from "react"
import { getVersion } from "@tauri-apps/api/app"
import { invoke } from "@tauri-apps/api/core"
import { useShallow } from "zustand/react/shallow"
import { AppShell } from "@/components/app/app-shell"
import { ModernShell } from "@/components/app/modern-shell"
import { useAppPluginViews } from "@/hooks/app/use-app-plugin-views"
import { useProbe } from "@/hooks/app/use-probe"
import { useSettingsBootstrap } from "@/hooks/app/use-settings-bootstrap"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import { useSettingsDisplayActions } from "@/hooks/app/use-settings-display-actions"
import { useSettingsPluginActions } from "@/hooks/app/use-settings-plugin-actions"
import { useProviderCustomizationCLI } from "@/hooks/app/use-provider-customization-cli"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { useSettingsPluginList } from "@/hooks/app/use-settings-plugin-list"
import { useSettingsSystemActions } from "@/hooks/app/use-settings-system-actions"
import { useSettingsTheme } from "@/hooks/app/use-settings-theme"
import { useReduceAnimations } from "@/hooks/app/use-reduce-animations"
import { useSettingsUIScale } from "@/hooks/app/use-settings-ui-scale"
import { useTrayIcon } from "@/hooks/app/use-tray-icon"
import { useAppUpdate } from "@/hooks/use-app-update"
import { useAlwaysUpdate } from "@/hooks/use-always-update"
import { usePlatform } from "@/hooks/app/use-platform"
import { useUsageAlert } from "@/hooks/app/use-usage-alert"
import { useNotificationFocus } from "@/hooks/app/use-notification-focus"
import { useSpendSpikeAlert } from "@/hooks/use-spend-spike-alert"
import { usePanelHideReset } from "@/hooks/app/use-panel-hide-reset"
import {
  buildProviderInstanceId,
  loadRetiredProviderInstanceIds,
  retireProviderInstanceId,
  getBaseProviderId,
  getProviderInstanceLabel,
  insertProviderInstanceInOrder,
  normalizePluginSettings,
  REFRESH_COOLDOWN_MS,
  saveDualUiOnboardingComplete,
  savePluginSettings,
  saveUILayout,
  type UILayout,
} from "@/lib/settings"
import { type PluginContextAction } from "@/components/side-nav"
import type { PluginOutput } from "@/lib/plugin-types"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useAppUiStore } from "@/stores/app-ui-store"

const TRAY_PROBE_DEBOUNCE_MS = 500
const TRAY_SETTINGS_DEBOUNCE_MS = 2000

type ProviderAccountCredentialInput = {
  label?: string
  registeredInstanceId?: string
  accessToken: string
  refreshToken: string
  sessionKey: string
}

function App() {
  const {
    activeView,
    setActiveView,
  } = useAppUiStore(
    useShallow((state) => ({
      activeView: state.activeView,
      setActiveView: state.setActiveView,
    }))
  )

  const {
    pluginsMeta,
    setPluginsMeta,
    pluginSettings,
    setPluginSettings,
  } = useAppPluginStore(
    useShallow((state) => ({
      pluginsMeta: state.pluginsMeta,
      setPluginsMeta: state.setPluginsMeta,
      pluginSettings: state.pluginSettings,
      setPluginSettings: state.setPluginSettings,
    }))
  )

  const {
    autoUpdateInterval,
    setAutoUpdateInterval,
    themeMode,
    setThemeMode,
    uiLayout,
    setUILayout,
    setModernDensity,
    setModernAppearance,
    displayMode,
    setDisplayMode,
    menubarIconStyle,
    setMenubarIconStyle,
    preferMenubarWeeklyLimit,
    setPreferMenubarWeeklyLimit,
    resetTimerDisplayMode,
    setResetTimerDisplayMode,
    setTimeFormatMode,
    setAppLocale,
    setDisplayCurrency,
    setShowAccountIdentity,
    uiScale,
    setUIScale,
    setGlobalShortcut,
    setStartHidden,
    setStartOnLogin,
    setUsageAlertEnabled,
    setUsageAlertThreshold,
    setCustomUsageAlertThreshold,
    setUsageAlertSound,
    setUsagePaceAlertEnabled,
    setUsageSpikeAlertEnabled,
    setUsageSpikeAlertThresholdPct,
    setShowTrayIcon,
    setShowTrayInsight,
    setShowTotalSpend,
    setTotalSpendMetric,
    onboardingComplete,
    setOnboardingComplete,
  } = useAppPreferencesStore(
    useShallow((state) => ({
      autoUpdateInterval: state.autoUpdateInterval,
      setAutoUpdateInterval: state.setAutoUpdateInterval,
      themeMode: state.themeMode,
      setThemeMode: state.setThemeMode,
      uiLayout: state.uiLayout,
      setUILayout: state.setUILayout,
      setModernDensity: state.setModernDensity,
      setModernAppearance: state.setModernAppearance,
      displayMode: state.displayMode,
      setDisplayMode: state.setDisplayMode,
      menubarIconStyle: state.menubarIconStyle,
      setMenubarIconStyle: state.setMenubarIconStyle,
      preferMenubarWeeklyLimit: state.preferMenubarWeeklyLimit,
      setPreferMenubarWeeklyLimit: state.setPreferMenubarWeeklyLimit,
      resetTimerDisplayMode: state.resetTimerDisplayMode,
      setResetTimerDisplayMode: state.setResetTimerDisplayMode,
      setTimeFormatMode: state.setTimeFormatMode,
      setAppLocale: state.setAppLocale,
      setDisplayCurrency: state.setDisplayCurrency,
      setShowAccountIdentity: state.setShowAccountIdentity,
      uiScale: state.uiScale,
      setUIScale: state.setUIScale,
      setGlobalShortcut: state.setGlobalShortcut,
      setStartHidden: state.setStartHidden,
      setStartOnLogin: state.setStartOnLogin,
      setUsageAlertEnabled: state.setUsageAlertEnabled,
      setUsageAlertThreshold: state.setUsageAlertThreshold,
      setCustomUsageAlertThreshold: state.setCustomUsageAlertThreshold,
      setUsageAlertSound: state.setUsageAlertSound,
      setUsagePaceAlertEnabled: state.setUsagePaceAlertEnabled,
      setUsageSpikeAlertEnabled: state.setUsageSpikeAlertEnabled,
      setUsageSpikeAlertThresholdPct: state.setUsageSpikeAlertThresholdPct,
      setShowTrayIcon: state.setShowTrayIcon,
      setShowTrayInsight: state.setShowTrayInsight,
      setShowTotalSpend: state.setShowTotalSpend,
      setTotalSpendMetric: state.setTotalSpendMetric,
      onboardingComplete: state.onboardingComplete,
      setOnboardingComplete: state.setOnboardingComplete,
    }))
  )

  const scheduleProbeTrayUpdateRef = useRef<() => void>(() => {})
  const { checkUsageAlert } = useUsageAlert()
  useNotificationFocus()
  usePanelHideReset()
  const handleProbeResult = useCallback((output: PluginOutput) => {
    scheduleProbeTrayUpdateRef.current()
    checkUsageAlert(output)
  }, [checkUsageAlert])

  const {
    pluginStates,
    setLoadingForPlugins,
    setErrorForPlugins,
    startBatch,
    startAutomaticBatch,
    autoUpdateNextAt,
    setAutoUpdateNextAt,
    handleRetryPlugin,
    handleRefreshAll,
    forgetPlugin,
  } = useProbe({
    pluginSettings,
    autoUpdateInterval,
    onProbeResult: handleProbeResult,
  })
  useSpendSpikeAlert(Object.values(pluginStates).map((state) => state.lastUpdatedAt ?? "").join(","))

  const windowsUpdates = usePlatform() === "windows"
  const { updateStatus, triggerInstall, installVersion, checkForUpdates } = useAppUpdate(windowsUpdates)
  useAlwaysUpdate(updateStatus, installVersion, windowsUpdates)

  const { scheduleTrayIconUpdate, traySettingsPreview } = useTrayIcon({
    pluginsMeta,
    pluginSettings,
    pluginStates,
    displayMode,
    menubarIconStyle,
    preferMenubarWeeklyLimit,
    activeView,
    uiLayout,
  })

  useEffect(() => {
    scheduleProbeTrayUpdateRef.current = () => {
      scheduleTrayIconUpdate("probe", TRAY_PROBE_DEBOUNCE_MS)
    }
  }, [scheduleTrayIconUpdate])

  const { applyStartOnLogin } = useSettingsBootstrap({
    setPluginSettings,
    setPluginsMeta,
    setAutoUpdateInterval,
    setThemeMode,
    setUILayout,
    setModernDensity,
    setModernAppearance,
    setDisplayMode,
    setMenubarIconStyle,
    setPreferMenubarWeeklyLimit,
    setResetTimerDisplayMode,
    setTimeFormatMode,
    setAppLocale,
    setDisplayCurrency,
    setShowAccountIdentity,
    setUIScale,
    setShowTrayIcon,
    setShowTrayInsight,
    setShowTotalSpend,
    setTotalSpendMetric,
    setGlobalShortcut,
    setStartHidden,
    setStartOnLogin,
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
    startBatch: startAutomaticBatch,
  })
  useEffect(() => {
    void useUsagePresentationStore.getState().restore().catch((error) => console.error("Load usage presentation:", error))
  }, [])

  useSettingsTheme(themeMode)
  useSettingsUIScale(uiScale)
  useReduceAnimations()

  const {
    handleThemeModeChange,
    handleUILayoutChange,
    handleModernDensityChange,
    handleDisplayModeChange,
    handleResetTimerDisplayModeChange,
    handleResetTimerDisplayModeToggle,
    handleTimeFormatModeChange,
    handleAppLocaleChange,
    handleDisplayCurrencyChange,
    handleShowAccountIdentityChange,
    handleMenubarIconStyleChange,
    handlePreferMenubarWeeklyLimitChange,
    handleUIScaleChange,
    handleUsageAlertEnabledChange,
    handleUsageAlertThresholdChange,
    handleUsageAlertCustomThresholdChange,
    handleUsageAlertSoundChange,
    handleUsagePaceAlertEnabledChange,
    handleUsageSpikeAlertEnabledChange,
    handleUsageSpikeAlertThresholdPctChange,
  } = useSettingsDisplayActions({
    setThemeMode,
    setUILayout,
    setModernDensity,
    setDisplayMode,
    resetTimerDisplayMode,
    setResetTimerDisplayMode,
    setTimeFormatMode,
    setAppLocale,
    setDisplayCurrency,
    setShowAccountIdentity,
    setMenubarIconStyle,
    setPreferMenubarWeeklyLimit,
    setUIScale,
    setUsageAlertEnabled,
    setUsageAlertThreshold,
    setCustomUsageAlertThreshold,
    setUsageAlertSound,
    setUsagePaceAlertEnabled,
    setUsageSpikeAlertEnabled,
    setUsageSpikeAlertThresholdPct,
    scheduleTrayIconUpdate,
  })

  const {
    handleAutoUpdateIntervalChange,
    handleGlobalShortcutChange,
    handleStartHiddenChange,
    handleStartOnLoginChange,
    startOnLoginError,
  } = useSettingsSystemActions({
    pluginSettings,
    setAutoUpdateInterval,
    setAutoUpdateNextAt,
    setGlobalShortcut,
    setStartHidden,
    setStartOnLogin,
    applyStartOnLogin,
  })

  const {
    handleReorder,
    handleToggle,
    handleTrayLineToggle,
    handleSetTrayReadout,
    handleDashboardMetricToggle,
    handleProviderDashboardMetrics,
    applyPluginCustomization,
  } = useSettingsPluginActions({
    pluginSettings,
    pluginsMeta,
    setPluginSettings,
    setLoadingForPlugins,
    setErrorForPlugins,
    startBatch: startAutomaticBatch,
    scheduleTrayIconUpdate,
  })

  const customizationReady = useModernLayoutStore(state => state.hydrated) && pluginSettings !== null
  useProviderCustomizationCLI(customizationReady, applyPluginCustomization,
    () => scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS), pluginStates)

  const settingsPlugins = useSettingsPluginList({
    pluginSettings,
    pluginsMeta,
  })

  /** null = still loading or no probe yet; true = API returned a Requests line; false = Pro-style response without Requests */
  const cursorRequestsLineAvailable = useMemo(() => {
    const st = pluginStates.cursor
    if (!st) return null
    if (st.loading) return null
    if (st.error) return null
    const lines = st.data?.lines ?? []
    return lines.some((l) => l.label === "Requests")
  }, [pluginStates])

  const cursorTrayLinesKey = JSON.stringify(pluginSettings?.trayLines?.cursor ?? null)

  useEffect(() => {
    if (cursorRequestsLineAvailable !== false) return
    void runPluginSettingsOperation(async () => {
      const current = useAppPluginStore.getState().pluginSettings
      if (!current?.trayLines?.cursor) return
      const cur = current.trayLines.cursor
      if (cur[0] === "__NONE__") return
      if (!cur.includes("Requests")) return
      const next = cur.filter((l) => l !== "Requests")
      const nextTrayLines = {
        ...current.trayLines,
        cursor: next.length === 0 ? ["__NONE__"] : next,
      }
      const nextSettings = { ...current, trayLines: nextTrayLines }
      setPluginSettings(nextSettings)
      await savePluginSettings(nextSettings).catch((e) => {
        console.error("Failed to prune Requests from tray lines:", e)
      })
      scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
    })
  }, [
    cursorRequestsLineAvailable,
    cursorTrayLinesKey,
    setPluginSettings,
    scheduleTrayIconUpdate,
  ])

  const { displayPlugins, navPlugins, selectedPlugin } = useAppPluginViews({
    activeView,
    setActiveView,
    pluginSettings,
    pluginsMeta,
    pluginStates,
  })

  const showOnboardingWizard = onboardingComplete === false && pluginSettings !== null

  const handleOnboardingComplete = useCallback(
    (layout: UILayout, openSettings = true) => {
      void getVersion()
        .then((appVersion) =>
          Promise.all([saveUILayout(layout), saveDualUiOnboardingComplete(appVersion)])
        )
        .then(() => {
          setUILayout(layout)
          setOnboardingComplete(true)
          if (openSettings) setActiveView("settings")
        })
        .catch((error) => {
          console.error("Failed to save onboarding completion:", error)
        })
    },
    [setActiveView, setOnboardingComplete, setUILayout],
  )

  const handleOnboardingSkip = useCallback(() => {
    void getVersion()
      .then((appVersion) =>
        // Skipping keeps a layout the user already chose in Settings.
        saveDualUiOnboardingComplete(appVersion),
      )
      .then(() => {
        setOnboardingComplete(true)
      })
      .catch((error) => {
        console.error("Failed to save onboarding completion:", error)
      })
  }, [setOnboardingComplete])

  const handlePluginContextAction = useCallback(
    (pluginId: string, action: PluginContextAction) => {
      if (action === "reload") {
        handleRetryPlugin(pluginId)
        return
      }

      void runPluginSettingsOperation(async () => {
        const currentSettings = useAppPluginStore.getState().pluginSettings
        if (!currentSettings?.order.includes(pluginId)) return
        const alreadyDisabled = currentSettings.disabled.includes(pluginId)
        if (alreadyDisabled) return

        const nextSettings = {
          ...currentSettings,
          disabled: [...currentSettings.disabled, pluginId],
        }
        setPluginSettings(nextSettings)
        scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
        await savePluginSettings(nextSettings).catch((error) => {
          console.error("Failed to save plugin toggle:", error)
        })

        if (useAppUiStore.getState().activeView === pluginId) {
          setActiveView("home")
        }
      })
    },
    [handleRetryPlugin, scheduleTrayIconUpdate, setActiveView, setPluginSettings]
  )

  const isPluginRefreshAvailable = useCallback(
    (pluginId: string) => {
      const pluginState = pluginStates[pluginId]
      if (!pluginState) return true
      if (pluginState.loading) return false
      if (!pluginState.lastManualRefreshAt) return true
      return Date.now() - pluginState.lastManualRefreshAt >= REFRESH_COOLDOWN_MS
    },
    [pluginStates]
  )

  const saveProviderAccountCredentials = useCallback(
    async (args: {
      instanceId: string
      baseProviderId: string
      label: string
      mode: "create" | "update" | "base"
      accessToken?: string | null
      refreshToken?: string | null
      sessionKey?: string | null
    }) => {
      await invoke("save_provider_account", {
        account: {
          instanceId: args.instanceId,
          baseProviderId: args.baseProviderId,
          label: args.label,
          mode: args.mode,
          accessToken: args.accessToken ?? null,
          refreshToken: args.refreshToken ?? null,
          sessionKey: args.sessionKey ?? null,
          expiresAt: null,
        },
      })
    },
    []
  )

  const handleAddProviderAccount = useCallback(
    (baseProviderId: string, input: ProviderAccountCredentialInput) => runPluginSettingsOperation(async () => {
      const initial = useAppPluginStore.getState().pluginSettings
      if (!initial) throw new Error("Account settings are not available")
      const base = pluginsMeta.find((plugin) => plugin.id === baseProviderId)
      if (!base) throw new Error("This provider is no longer available")
      const label = input.label?.trim() || "Account"
      let instanceId = input.registeredInstanceId ?? buildProviderInstanceId(baseProviderId, label)
      let counter = 2
      const retired = await loadRetiredProviderInstanceIds()
      while (!input.registeredInstanceId && (
        retired.includes(instanceId) ||
        initial.order.includes(instanceId) ||
        initial.providerInstances?.[instanceId]
      )) {
        instanceId = `${buildProviderInstanceId(baseProviderId, label)}-${counter}`
        counter += 1
      }
      if (!input.registeredInstanceId) {
        await saveProviderAccountCredentials({
          instanceId,
          baseProviderId,
          label,
          mode: "create",
          accessToken: input.accessToken,
          refreshToken: input.refreshToken,
          sessionKey: input.sessionKey,
        })
      }
      const pluginSettings = useAppPluginStore.getState().pluginSettings ?? initial
      const nextTrayLines = { ...(pluginSettings.trayLines ?? {}) }
      const baseTrayLines = pluginSettings.trayLines?.[baseProviderId]
      if (baseTrayLines) {
        nextTrayLines[instanceId] = [...baseTrayLines]
      }
      const nextSettings = normalizePluginSettings(
        {
          ...pluginSettings,
          order: insertProviderInstanceInOrder(
            pluginSettings.order,
            instanceId,
            baseProviderId,
            pluginSettings,
          ),
          trayLines: nextTrayLines,
          providerInstances: {
            ...(pluginSettings.providerInstances ?? {}),
            [instanceId]: { baseProviderId, label },
          },
        },
        pluginsMeta,
      )
      try {
        await savePluginSettings(nextSettings)
      } catch (error) {
        // Don't leave a credential record that bootstrap will recover as a ghost account.
        // Externally registered Codex homes are owned by their registration flow.
        if (!input.registeredInstanceId) {
          await invoke("delete_provider_account", { instanceId }).catch((rollbackError) => {
            console.error("Failed to roll back provider account:", rollbackError)
          })
        }
        throw error
      }
      setPluginSettings(nextSettings)
      setLoadingForPlugins([instanceId])
      void startAutomaticBatch([instanceId]).catch((error) => {
        console.error("Failed to refresh added provider account:", error)
        setErrorForPlugins(probeStartFailedIds(error, [instanceId]), "Account saved, but refresh failed")
      })
      scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
    }),
    [
      pluginsMeta,
      saveProviderAccountCredentials,
      scheduleTrayIconUpdate,
      setErrorForPlugins,
      setLoadingForPlugins,
      setPluginSettings,
      startAutomaticBatch,
    ]
  )

  const handleUpdateProviderAccountCredentials = useCallback(
    (id: string, input: ProviderAccountCredentialInput) => void runPluginSettingsOperation(async () => {
      const pluginSettings = useAppPluginStore.getState().pluginSettings
      if (!pluginSettings) return
      const baseProviderId = getBaseProviderId(id, pluginSettings)
      const base = pluginsMeta.find((plugin) => plugin.id === baseProviderId)
      if (!base) return
      const isBase = id === baseProviderId
      const storedLabel = getProviderInstanceLabel(id, pluginSettings)
      const label = isBase
        ? storedLabel || base.name
        : input.label?.trim() || storedLabel || base.name
      await saveProviderAccountCredentials({
        instanceId: id,
        baseProviderId,
        label,
        mode: isBase ? "base" : "update",
        accessToken: input.accessToken,
        refreshToken: input.refreshToken,
        sessionKey: input.sessionKey,
      })
        .then(() => {
          forgetPlugin(id)
          setLoadingForPlugins([id])
          return startBatch([id])
        })
        .catch((error) => {
          console.error("Failed to update provider account credentials:", error)
          setErrorForPlugins([id], "Failed to save account")
        })
    }),
    [
      pluginSettings,
      pluginsMeta,
      saveProviderAccountCredentials,
      forgetPlugin,
      setErrorForPlugins,
      setLoadingForPlugins,
      startBatch,
    ]
  )

  const handleClearProviderCredentials = useCallback(
    (id: string) => runPluginSettingsOperation(async () => {
      const settings = useAppPluginStore.getState().pluginSettings
      if (!settings || id !== getBaseProviderId(id, settings)) return
      await invoke("delete_provider_account", { instanceId: id })
      forgetPlugin(id)
      setLoadingForPlugins([id])
      await startBatch([id]).catch((error) => {
        console.error("Failed to refresh after removing saved credentials:", error)
        setErrorForPlugins(probeStartFailedIds(error, [id]), "Failed to start probe")
      })
    }),
    [forgetPlugin, setErrorForPlugins, setLoadingForPlugins, startBatch]
  )

  const handleRenameProviderAccount = useCallback(
    (id: string, label: string) => void runPluginSettingsOperation(async () => {
      const pluginSettings = useAppPluginStore.getState().pluginSettings
      if (!pluginSettings) return
      const trimmedLabel = label.trim()
      const baseProviderId = getBaseProviderId(id, pluginSettings)
      if (id === baseProviderId) {
        const nextLabels = { ...(pluginSettings.providerLabels ?? {}) }
        if (trimmedLabel) nextLabels[id] = trimmedLabel
        else delete nextLabels[id]
        const nextSettings = { ...pluginSettings, providerLabels: nextLabels }
        setPluginSettings(nextSettings)
        await savePluginSettings(nextSettings).catch((error) => {
          console.error("Failed to save plugin settings for base account label:", error)
        })
        scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
        return
      }
      const instance = pluginSettings.providerInstances?.[id]
      if (!instance) return
      if (!trimmedLabel) return
      try {
        await saveProviderAccountCredentials({
          instanceId: id,
          baseProviderId: instance.baseProviderId,
          label: trimmedLabel,
          mode: "update",
        })
      } catch (error) {
        console.error("Failed to rename provider account:", error)
        return
      }
      const nextSettings = {
        ...pluginSettings,
        providerInstances: {
          ...(pluginSettings.providerInstances ?? {}),
          [id]: { ...instance, label: trimmedLabel },
        },
      }
      setPluginSettings(nextSettings)
      await savePluginSettings(nextSettings).catch((error) => {
        console.error("Failed to save plugin settings for provider account rename:", error)
      })
      scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
    }),
    [pluginSettings, saveProviderAccountCredentials, scheduleTrayIconUpdate, setPluginSettings]
  )

  const handleRemoveProviderAccount = useCallback(
    (id: string) => runPluginSettingsOperation(async () => {
      const pluginSettings = useAppPluginStore.getState().pluginSettings
      if (!pluginSettings?.providerInstances?.[id]) return
      const nextTrayLines = { ...(pluginSettings.trayLines ?? {}) }
      delete nextTrayLines[id]
      const nextInstances = { ...(pluginSettings.providerInstances ?? {}) }
      delete nextInstances[id]
      const nextSettings = {
        ...pluginSettings,
        order: pluginSettings.order.filter((pluginId) => pluginId !== id),
        disabled: pluginSettings.disabled.filter((pluginId) => pluginId !== id),
        trayLines: nextTrayLines,
        providerInstances: nextInstances,
      }
      // Save without hiding the row yet. When the preferences write fails there
      // must still be a working account; do not start deleting its credentials.
      await savePluginSettings(nextSettings)
      try {
        await invoke("delete_provider_account", { instanceId: id })
      } catch {
        // Other provider mutations are queued until these settings are restored.
        try {
          await savePluginSettings(pluginSettings)
        } catch {
          throw new Error("Saved credentials could not be removed and settings could not be restored. The account is still shown; try removing it again.")
        }
        throw new Error("Saved credentials could not be removed. The account was kept; try again.")
      }
      await retireProviderInstanceId(id).catch((error) => {
        console.error("Failed to retire removed account id:", error)
      })
      forgetPlugin(id)
      setPluginSettings(nextSettings)
      if (useAppUiStore.getState().activeView === id) setActiveView("home")
      scheduleTrayIconUpdate("settings", TRAY_SETTINGS_DEBOUNCE_MS)
    }),
    [forgetPlugin, scheduleTrayIconUpdate, setActiveView, setPluginSettings]
  )

  const shellProps = {
    onRefreshAll: handleRefreshAll,
    displayPlugins,
    settingsPlugins,
    autoUpdateNextAt,
    updateStatus,
    onUpdateInstall: triggerInstall,
    onUpdateCheck: checkForUpdates,
    showOnboardingWizard,
    onOnboardingComplete: handleOnboardingComplete,
    onOnboardingSkip: handleOnboardingSkip,
    appContentProps: {
      onRetryPlugin: handleRetryPlugin,
      onReorder: handleReorder,
      onToggle: handleToggle,
      onTrayLineToggle: handleTrayLineToggle,
      onDashboardMetricToggle: handleDashboardMetricToggle,
      onProviderDashboardMetrics: handleProviderDashboardMetrics,
      onAddProviderAccount: handleAddProviderAccount,
      onUpdateProviderAccountCredentials: handleUpdateProviderAccountCredentials,
      onRenameProviderAccount: handleRenameProviderAccount,
      onRemoveProviderAccount: handleRemoveProviderAccount,
      onClearProviderCredentials: handleClearProviderCredentials,
      onAutoUpdateIntervalChange: handleAutoUpdateIntervalChange,
      onThemeModeChange: handleThemeModeChange,
      onUILayoutChange: handleUILayoutChange,
      onModernDensityChange: handleModernDensityChange,
      onDisplayModeChange: handleDisplayModeChange,
      onResetTimerDisplayModeChange: handleResetTimerDisplayModeChange,
      onResetTimerDisplayModeToggle: handleResetTimerDisplayModeToggle,
      onTimeFormatModeChange: handleTimeFormatModeChange,
      onAppLocaleChange: handleAppLocaleChange,
      onDisplayCurrencyChange: handleDisplayCurrencyChange,
      onMenubarIconStyleChange: handleMenubarIconStyleChange,
      onPreferMenubarWeeklyLimitChange: handlePreferMenubarWeeklyLimitChange,
      traySettingsPreview,
      onGlobalShortcutChange: handleGlobalShortcutChange,
      onStartHiddenChange: handleStartHiddenChange,
      onStartOnLoginChange: handleStartOnLoginChange,
      startOnLoginError,
      onUsageAlertEnabledChange: handleUsageAlertEnabledChange,
      onUsageAlertThresholdChange: handleUsageAlertThresholdChange,
      onUsageAlertCustomThresholdChange: handleUsageAlertCustomThresholdChange,
      onUsageAlertSoundChange: handleUsageAlertSoundChange,
      onUsagePaceAlertEnabledChange: handleUsagePaceAlertEnabledChange,
      onUsageSpikeAlertEnabledChange: handleUsageSpikeAlertEnabledChange,
      onUsageSpikeAlertThresholdPctChange: handleUsageSpikeAlertThresholdPctChange,
      onUIScaleChange: handleUIScaleChange,
      onShowAccountIdentityChange: handleShowAccountIdentityChange,
      onSetTrayReadout: handleSetTrayReadout,
      cursorRequestsLineAvailable,
    },
  }

  if (uiLayout === "modern") {
    return <ModernShell {...shellProps} applyPluginCustomization={applyPluginCustomization} />
  }

  return (
    <AppShell
      {...shellProps}
      navPlugins={navPlugins}
      selectedPlugin={selectedPlugin}
      onPluginContextAction={handlePluginContextAction}
      isPluginRefreshAvailable={isPluginRefreshAvailable}
      onNavReorder={handleReorder}
    />
  )
}

export { App }
