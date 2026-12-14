import { useCallback, useMemo, useRef, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { useShallow } from "zustand/react/shallow"
import { GenerationSpeedView } from "@/components/modern/generation-speed-view"
import { ReportNav, type ReportScreen } from "@/components/modern/report-nav"
import { SettingsIndex, SETTINGS_SECTIONS, type ModernSettingsSection } from "@/components/modern/settings-index"
import { LiquidGlassFilter } from "@/components/liquid-glass-filter"
import { CustomizeAccountControls, CustomizeProviderDetail, CustomizeProviderList, type CustomizeMetric } from "@/components/modern/customize-view"
import { GroupCard, MacSwitch, NavBar, SectionHeader } from "@/components/modern/mac-ui"
import { ResetCustomizationButton } from "@/components/modern/reset-customization-button"
import { ModernFooter } from "@/components/modern/modern-footer"
import { TotalSpendCard } from "@/components/modern/total-spend-card"
import { UsageHistoryView } from "@/components/modern/usage-history-view"
import { WelcomeHint } from "@/components/modern/welcome-hint"
import { WidgetGroupedList } from "@/components/modern/widget-grouped-list"
import { AppContent, type AppContentActionProps } from "@/components/app/app-content"
import type { DisplayPluginState } from "@/hooks/app/use-app-plugin-views"
import type { SettingsPluginState } from "@/hooks/app/use-settings-plugin-list"
import { useAppVersion } from "@/hooks/app/use-app-version"
import { useTrayRestartBridge } from "@/hooks/app/use-tray-restart-bridge"
import type { UpdateStatus } from "@/hooks/use-app-update"
import { useModernDashboard } from "@/hooks/app/use-modern-dashboard"
import { useModernCustomize, type PluginCustomization } from "@/hooks/app/use-modern-customize"
import { useModernPanel } from "@/hooks/app/use-modern-panel"
import { countdownTickerIntervalMs, useNowTicker } from "@/hooks/use-now-ticker"
import { metricId } from "@/lib/metric-id"
import { isMetricOnDemand } from "@/lib/metric-display"
import { isBoundedManifestLine } from "@/lib/metric-registry"
import { getProviderInstanceMeta, type UILayout } from "@/lib/settings"
import { customizeFamily, groupCustomizeProviders } from "@/lib/customization"
import { cn } from "@/lib/utils"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useAppUiStore } from "@/stores/app-ui-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

type ModernScreen =
  | { id: "dashboard" }
  | { id: "customize" }
  | { id: "provider"; pluginId: string }
  | { id: "settings" }
  | { id: "history" }
  | { id: "speed" }
  | { id: "settings-section"; section: ModernSettingsSection }

const DASHBOARD: ModernScreen = { id: "dashboard" }

type ModernShellProps = {
  applyPluginCustomization: (changes: PluginCustomization) => void
  onRefreshAll: () => void
  displayPlugins: DisplayPluginState[]
  settingsPlugins: SettingsPluginState[]
  autoUpdateNextAt: number | null
  updateStatus: UpdateStatus
  onUpdateInstall: () => void
  onUpdateCheck: () => void
  appContentProps: AppContentActionProps
  showOnboardingWizard: boolean
  onOnboardingComplete: (layout: UILayout, openSettings?: boolean) => void
}

export function ModernShell({
  applyPluginCustomization,
  onRefreshAll,
  displayPlugins,
  settingsPlugins,
  autoUpdateNextAt,
  updateStatus,
  onUpdateInstall,
  onUpdateCheck,
  appContentProps,
  showOnboardingWizard,
  onOnboardingComplete,
}: ModernShellProps) {
  const [stack, setStack] = useState<ModernScreen[]>(() =>
    useAppUiStore.getState().activeView === "settings" ? [{ id: "settings" }] : [],
  )
  const screen = stack[stack.length - 1] ?? DASHBOARD
  const [speedRefresh, setSpeedRefresh] = useState(0)
  const [speedPeriod, setSpeedPeriod] = useState<"today" | "yesterday" | "week">("today")
  const isReport = screen.id === "dashboard" || screen.id === "history" || screen.id === "speed"
  const screenKey = screen.id === "provider" ? `provider:${screen.pluginId}`
    : screen.id === "settings-section" ? `settings:${screen.section}`
    : screen.id
  const appVersion = useAppVersion()
  useTrayRestartBridge(updateStatus, onUpdateInstall)
  const panelRef = useRef<HTMLDivElement>(null)
  const contentRef = useRef<HTMLDivElement>(null)
  const customize = useModernCustomize(applyPluginCustomization)

  const { themeMode, modernDensity, modernAppearance, showTotalSpend, showAccountIdentity } = useAppPreferencesStore(
    useShallow((s) => ({
      themeMode: s.themeMode,
      modernDensity: s.modernDensity,
      modernAppearance: s.modernAppearance,
      showTotalSpend: s.showTotalSpend,
      showAccountIdentity: s.showAccountIdentity,
    })),
  )
  const { showAbout, setShowAbout, setActiveView } = useAppUiStore(
    useShallow((s) => ({ showAbout: s.showAbout, setShowAbout: s.setShowAbout, setActiveView: s.setActiveView })),
  )
  const layoutActions = useModernLayoutStore(
    useShallow((s) => ({
      metricOrderByProvider: s.metricOrderByProvider,
      onDemandOverrides: s.onDemandOverrides,
      setTrayFocusProvider: s.setTrayFocusProvider,
      hiddenTrayProviderIds: s.hiddenTrayProviderIds,
      suppressCodexTray: s.suppressCodexTray,
      combineAccounts: s.combineAccounts,
      setCombineAccounts: s.setCombineAccounts,
    })),
  )

  const compact = modernDensity === "compact"
  const dashboardActive = screen.id === "dashboard"
  const nearestResetAtMs = useMemo(() => {
    if (!dashboardActive) return null
    const startedAt = Date.now()
    let nearest: number | null = null
    for (const state of displayPlugins) {
      for (const line of state.data?.lines ?? []) {
        if (line.type !== "progress" || !line.resetsAt) continue
        const resetsAtMs = Date.parse(line.resetsAt)
        if (!Number.isFinite(resetsAtMs) || resetsAtMs < startedAt) continue
        if (nearest == null || resetsAtMs < nearest) nearest = resetsAtMs
      }
    }
    return nearest
  }, [dashboardActive, displayPlugins])
  const nowMs = useNowTicker({
    enabled: dashboardActive || screen.id === "history",
    intervalMs: countdownTickerIntervalMs(nearestResetAtMs),
  })
  const dashboard = useModernDashboard(displayPlugins, dashboardActive ? nowMs : null)
  const { pluginSettings, pluginsMeta, descriptors, placedMetricIds } = dashboard

  const push = useCallback((next: ModernScreen) => setStack((s) => [...s, next]), [])
  const back = useCallback(() => {
    const next = stack.slice(0, -1)
    if (!next.some((x) => x.id === "settings")) setActiveView("home")
    setStack(next)
  }, [stack, setActiveView])
  const home = useCallback(() => {
    setActiveView("home")
    setStack([])
  }, [setActiveView])
  const selectReport = useCallback((id: ReportScreen) => {
    setActiveView("home")
    setStack(id === "dashboard" ? [] : [{ id }])
  }, [setActiveView])
  const openSettings = useCallback(() => {
    setActiveView("settings")
    setStack((s) =>
      s.some((item) => item.id === "settings") ? s : [...s, { id: "settings" }],
    )
  }, [setActiveView])

  useModernPanel({
    panelRef,
    contentRef,
    screenKey,
    canGoBack: stack.length > 0,
    showAbout,
    onBack: back,
    onHome: home,
    onOpenSettings: openSettings,
    onShowAbout: setShowAbout,
    onUndo: customize.undo,
    onReportShortcut: selectReport,
    onRefreshShortcut: () => {
      if (screen.id === "speed") setSpeedRefresh((request) => request + 1)
      else if (isReport && !displayPlugins.some((plugin) => plugin.loading)) onRefreshAll()
    },
    onCustomizeShortcut: () => {
      if (isReport) push({ id: "customize" })
      else back()
    },
  })

  const customizeProviders = useMemo(
    () =>
      settingsPlugins.map((p) => {
        const meta = getProviderInstanceMeta(p.id, pluginSettings, pluginsMeta)
        const live = descriptors.filter((d) => d.pluginId === p.id).length
        const family = customizeFamily(meta?.baseProviderId ?? p.id)
        const name = !showAccountIdentity && p.instanceLabel
          ? pluginsMeta.find((plugin) => plugin.id === p.baseProviderId)?.name ?? p.baseProviderId
          : p.name
        return { id: p.id, name, iconUrl: meta?.iconUrl, enabled: p.enabled, metricCount: live || meta?.lines.length || 0, family }
      }),
    [settingsPlugins, pluginSettings, pluginsMeta, descriptors, showAccountIdentity],
  )
  const customizeGroups = useMemo(() => groupCustomizeProviders(customizeProviders), [customizeProviders])

  const providerMetrics = useCallback(
    (pluginId: string): CustomizeMetric[] => {
      const meta = getProviderInstanceMeta(pluginId, pluginSettings, pluginsMeta)
      const live = descriptors.filter((d) => d.pluginId === pluginId)
        .map((d) => ({ id: d.id, lineLabel: d.lineLabel, bounded: d.bounded }))
      const items = live.length > 0 ? live : (meta?.lines ?? []).map((line) => ({
        id: metricId(pluginId, line.label),
        lineLabel: line.label,
        bounded: isBoundedManifestLine(line),
      }))
      const rank = new Map((layoutActions.metricOrderByProvider[pluginId] ?? []).map((id, i) => [id, i]))
      items.sort((a, b) => (rank.get(a.id) ?? 999) - (rank.get(b.id) ?? 999))
      const enabled = !pluginSettings?.disabled.includes(pluginId)
      const raw = pluginSettings?.trayLines?.[pluginId]
      const placed = enabled
        ? new Set(placedMetricIds)
        : new Set(raw == null || raw.length === 0 ? items.map((i) => i.id) : raw.map((l) => metricId(pluginId, l)))
      const base = meta?.baseProviderId ?? pluginId
      return items.map((item) => ({
        ...item,
        pinnable: item.bounded,
        placed: placed.has(item.id),
        onDemand: isMetricOnDemand(item.id, base, item.lineLabel, layoutActions.onDemandOverrides),
      }))
    },
    [descriptors, pluginSettings, pluginsMeta, placedMetricIds, layoutActions.metricOrderByProvider, layoutActions.onDemandOverrides],
  )

  const refreshing = displayPlugins.some((p) => p.loading)
  const enabledNames = displayPlugins.map((p) => p.meta.name)

  let title = ""
  let onReset: (() => void) | undefined
  let content: React.ReactNode = null
  switch (screen.id) {
    case "dashboard":
      content = (
        <div className={cn("flex flex-col motion-stagger", compact ? "gap-[8px]" : "gap-[14px]")}>
          {showOnboardingWizard ? (
            <WelcomeHint
              enabledNames={enabledNames}
              onOpenCustomize={() => {
                onOnboardingComplete("modern", false)
                push({ id: "customize" })
              }}
              onDismiss={() => onOnboardingComplete("modern", false)}
            />
          ) : null}
          {showTotalSpend ? (
            <TotalSpendCard providers={dashboard.spendProviders} outputs={dashboard.spendOutputs} compact={compact} />
          ) : null}
          <WidgetGroupedList
            groups={dashboard.groups}
            combineAccounts={layoutActions.combineAccounts}
            showAccountIdentity={showAccountIdentity}
            compact={compact}
            displayMode={dashboard.displayMode}
            onToggleDisplayMode={() => appContentProps.onDisplayModeChange(dashboard.displayMode === "used" ? "left" : "used")}
            onToggleResetMode={appContentProps.onResetTimerDisplayModeToggle}
            nowMs={nowMs}
            onRefreshPlugin={appContentProps.onRetryPlugin}
            onFocusProvider={layoutActions.setTrayFocusProvider}
            onOpenCustomize={() => push({ id: "customize" })}
          />
        </div>
      )
      break
    case "customize":
      title = "Customize"
      content = (
        <CustomizeProviderList
          providers={customizeGroups}
          compact={compact}
          onToggleProvider={(id) => {
            const group = customizeGroups.find((item) => item.id === id)
            if (group) customize.setEnabled(group.accounts.map((account) => account.id), !group.enabled)
          }}
          onReorder={(ids) => customize.reorder(ids.flatMap((id) =>
            customizeGroups.find((group) => group.id === id)?.accounts.map((account) => account.id) ?? [id],
          ), appContentProps.onReorder)}
          onOpenProvider={(id) => {
            const group = customizeGroups.find((item) => item.id === id)
            const pluginId = group?.accounts.find((account) => account.enabled)?.id ?? id
            push({ id: "provider", pluginId })
          }}
        />
      )
      break
    case "provider": {
      const { pluginId } = screen
      const metrics = providerMetrics(pluginId)
      const group = customizeGroups.find((item) => item.accounts.some((account) => account.id === pluginId))
      const accountFamily = group?.family === "Codex" ? "codex" : group?.family === "Claude" ? "claude" : null
      const trayVisible = !(layoutActions.hiddenTrayProviderIds ?? []).includes(pluginId)
      title = group?.family ?? group?.name ?? "Provider"
      onReset = () => customize.resetProvider(pluginId)
      content = (
        <div className={compact ? "space-y-[14px]" : "space-y-[22px]"}>
          {group?.family ? (
            <CustomizeAccountControls accounts={group.accounts} current={pluginId} family={group.family}
              showIdentity={showAccountIdentity}
              onSelect={(id) => setStack((previous) => [...previous.slice(0, -1), { id: "provider", pluginId: id }])}
              onToggle={(enabled) => customize.setEnabled([pluginId], enabled)} />
          ) : null}
          {accountFamily && group && group.accounts.length > 1 ? (
            <GroupCard className="flex items-center justify-between gap-2 px-3 py-2 text-[13px]">
              <span>Combine Accounts on Dashboard</span>
              <MacSwitch
                checked={layoutActions.combineAccounts?.[accountFamily] ?? true}
                label="Combine Accounts on Dashboard"
                onCheckedChange={(combined) => layoutActions.setCombineAccounts(accountFamily, combined)}
              />
            </GroupCard>
          ) : null}
          <div>
            <SectionHeader>System Tray</SectionHeader>
            <GroupCard className="flex items-center justify-between gap-2 px-3 py-2 text-[13px]">
              <span>Show in System Tray</span>
              <MacSwitch checked={trayVisible} label="Show in System Tray"
                onCheckedChange={(visible) => customize.setTrayVisible(pluginId, visible)} />
            </GroupCard>
            {group?.family === "Codex" && layoutActions.suppressCodexTray ? (
              <p className="px-2 pt-2 text-[11px] text-muted-foreground">All Codex accounts are hidden in Settings. This account’s preference is saved.</p>
            ) : null}
          </div>
          <CustomizeProviderDetail
            metrics={metrics}
            compact={compact}
            onTogglePin={customize.togglePin}
            onTogglePlaced={(id, placed) => customize.setMetricPlaced(id, () =>
              appContentProps.onDashboardMetricToggle(id, placed, metrics.map((metric) => metric.lineLabel))
            )}
            onArrange={(order, onDemandIds) => {
              const onDemand = new Set(onDemandIds)
              customize.arrange(pluginId, order, Object.fromEntries(metrics.map((metric) => [metric.id, onDemand.has(metric.id)])))
            }}
          />
        </div>
      )
      break
    }
    case "settings":
      title = "Settings"
      content = <SettingsIndex compact={compact} onSelect={(section) => push({ id: "settings-section", section })} />
      break
    case "settings-section":
      title = SETTINGS_SECTIONS[screen.section].title
      content = (
        <div className="mac-settings">
          <AppContent
            {...appContentProps}
            displayPlugins={displayPlugins}
            settingsPlugins={settingsPlugins}
            selectedPlugin={null}
            viewOverride="settings"
            modernSettingsSection={screen.section}
          />
        </div>
      )
      break
    case "history":
      content = (
        <UsageHistoryView
          nowMs={nowMs}
          compact={compact}
          getProviderIcon={(id) => getProviderInstanceMeta(id, pluginSettings, pluginsMeta)?.iconUrl}
          onOpenSettings={() => {
            openSettings()
            push({ id: "settings-section", section: "privacy" })
          }}
        />
      )
      break
    case "speed":
      content = <GenerationSpeedView period={speedPeriod} onPeriodChange={setSpeedPeriod} refreshRequest={speedRefresh} />
      break
  }

  return (
    <div className="app-popover-shell w-full bg-transparent" data-density={modernDensity}>
      <LiquidGlassFilter active={themeMode === "glass"} />
      <div
        ref={panelRef}
        className="app-panel-surface relative flex w-full select-none flex-col overflow-hidden rounded-[13px]"
        data-ui-layout="modern"
        data-density={modernDensity}
        data-panel-style={themeMode === "glass" ? undefined : modernAppearance.panelStyle}
        data-shadow-color={modernAppearance.shadowColor}
      >
        {isReport ? (
          <ReportNav active={screen.id} onSelect={selectReport}
            onCustomize={() => push({ id: "customize" })} onSettings={openSettings} />
        ) : (
          <NavBar title={title} onBack={back} onReset={onReset}
            resetControl={screen.id === "customize" ? <ResetCustomizationButton onReset={customize.resetAll} /> : undefined} />
        )}
        <div data-panel-scroll className="min-h-0 flex-1 overflow-y-auto scrollbar-none">
          <div
            ref={contentRef}
            key={screenKey}
            className={cn(
              "motion-view px-[14px] pb-[14px]",
              screen.id === "speed" ? "pt-[10px]" : isReport ? compact ? "pt-[10px]" : "pt-[14px]" : "pt-3",
            )}
          >
            {content}
          </div>
        </div>
        <ModernFooter
          version={appVersion}
          autoUpdateNextAt={autoUpdateNextAt}
          updateStatus={updateStatus}
          onUpdateInstall={onUpdateInstall}
          onUpdateCheck={onUpdateCheck}
          refreshing={refreshing}
          onRefreshAll={onRefreshAll}
          showAbout={showAbout}
          onShowAbout={() => setShowAbout(true)}
          onCloseAbout={() => setShowAbout(false)}
          showStatus={screen.id === "dashboard" || screen.id === "history"}
          showOptions={screen.id === "dashboard"}
          onQuit={() => {
            if (isTauri()) invoke("quit_app").catch(console.error)
          }}
        />
      </div>
    </div>
  )
}
