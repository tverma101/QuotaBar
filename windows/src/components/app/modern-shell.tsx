import { lazy, Suspense, useCallback, useMemo, useRef, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { useTranslation } from "react-i18next"
import { useShallow } from "zustand/react/shallow"
import { LiquidGlassFilter } from "@/components/liquid-glass-filter"
import { CustomizeAccountControls, CustomizeProviderDetail, CustomizeProviderList, type CustomizeMetric } from "@/components/modern/customize-view"
import { GroupCard, MacSwitch, NavBar, SectionHeader } from "@/components/modern/mac-ui"
import { ResetCustomizationButton } from "@/components/modern/reset-customization-button"
import { ModernFooter } from "@/components/modern/modern-footer"
import { ModernTabBar } from "@/components/modern/modern-tab-bar"
import { TotalSpendCard } from "@/components/modern/total-spend-card"
import { ProviderTraySnooze } from "@/components/settings/modern/tray-snooze-settings"
import { traySnoozeMeters } from "@/lib/tray-snooze"
import { familyName } from "@/lib/provider-family"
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
import { providerFamily } from "@/lib/provider-family"
import { isBoundedManifestLine } from "@/lib/metric-registry"
import { getProviderInstanceMeta, type UILayout } from "@/lib/settings"
import { useLocalSetups } from "@/hooks/app/use-local-setups"
import { customizeFamily, groupCustomizeProviders } from "@/lib/customization"
import { QuickActions } from "@/components/modern/quick-actions"
import type { QuickTarget as ModernScreen } from "@/lib/quick-actions"
import { SettingsSaveNotice } from "@/components/app/settings-save-notice"
import { cn } from "@/lib/utils"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useAppUiStore } from "@/stores/app-ui-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

const DASHBOARD: ModernScreen = { id: "dashboard" }
const TokenSpeedView = lazy(async () => ({ default: (await import("@/components/modern/token-speed-view")).TokenSpeedView }))

function screenKeyOf(screen: ModernScreen): string {
  if (screen.id === "provider") return `provider:${screen.pluginId}`
  if (screen.id === "settings" && screen.page) return `settings:${screen.page}`
  return screen.id
}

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
  const [quickOpen, setQuickOpen] = useState(false)
  const screen = stack[stack.length - 1] ?? DASHBOARD
  const { t } = useTranslation()
  const appVersion = useAppVersion()
  useTrayRestartBridge(updateStatus, onUpdateInstall)
  const panelRef = useRef<HTMLDivElement>(null)
  const contentRef = useRef<HTMLDivElement>(null)
  const customize = useModernCustomize(applyPluginCustomization)

  const { themeMode, modernDensity, modernAppearance, showTotalSpend, showAccountIdentity, preferMenubarWeeklyLimit } = useAppPreferencesStore(
    useShallow((s) => ({
      themeMode: s.themeMode,
      modernDensity: s.modernDensity,
      modernAppearance: s.modernAppearance,
      showTotalSpend: s.showTotalSpend,
      showAccountIdentity: s.showAccountIdentity,
      preferMenubarWeeklyLimit: s.preferMenubarWeeklyLimit,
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
      pinnedMetricIds: screen.id === "provider" ? s.pinnedMetricIds : undefined,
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
  const providerName = useCallback((id: string) => {
    const family = getProviderInstanceMeta(id, pluginSettings, pluginsMeta)?.baseProviderId ?? providerFamily(id)
    return pluginsMeta.find((plugin) => plugin.id === family)?.name ?? familyName(family) ?? family
  }, [pluginSettings, pluginsMeta])

  const providerIcon = useCallback((id: string) => {
    const family = getProviderInstanceMeta(id, pluginSettings, pluginsMeta)?.baseProviderId ?? providerFamily(id)
    return pluginsMeta.find((plugin) => plugin.id === family)?.iconUrl
  }, [pluginSettings, pluginsMeta])

  const push = useCallback((next: ModernScreen) => {
    setStack((s) => screenKeyOf(s[s.length - 1] ?? DASHBOARD) === screenKeyOf(next) ? s : [...s, next])
  }, [])
  const back = useCallback(() => {
    const next = stack.slice(0, -1)
    if (!next.some((x) => x.id === "settings")) setActiveView("home")
    setStack(next)
  }, [stack, setActiveView])
  const home = useCallback(() => {
    setQuickOpen(false)
    setActiveView("home")
    setStack([])
  }, [setActiveView])
  const openSettings = useCallback(() => {
    setQuickOpen(false)
    setActiveView("settings")
    setStack((s) => (s[s.length - 1]?.id === "settings" ? s : [...s, { id: "settings" }]))
  }, [setActiveView])

  const selectTab = useCallback((id: "dashboard" | "history" | "speed") => {
    setActiveView("home")
    setStack(id === "dashboard" ? [] : [{ id }])
  }, [setActiveView])

  const selectAction = (target: ModernScreen) => {
    setQuickOpen(false)
    if (target.id === "dashboard") return home()
    if (target.id === "history" || target.id === "speed") return selectTab(target.id)
    if (target.id === "settings") setActiveView("settings")
    push(target)
  }

  useModernPanel({
    panelRef,
    contentRef,
    screenKey: screenKeyOf(screen),
    canGoBack: stack.length > 0,
    navigationDepth: stack.length,
    showAbout,
    onBack: back,
    onQuickActions: () => { if (!showOnboardingWizard) setQuickOpen(true) },
    quickActionsOpen: quickOpen,
    onHome: home,
    onOpenHistory: () => selectTab("history"),
    onOpenSpeed: () => selectTab("speed"),
    onRefresh: onRefreshAll,
    onOpenSettings: openSettings,
    onShowAbout: show => { if (show) setQuickOpen(false); setShowAbout(show) },
    onUndo: customize.undo,
    onCustomizeShortcut: () => {
      if (screen.id === "dashboard") push({ id: "customize" })
      else back()
    },
  })

  const localSetups = useLocalSetups(screen.id === "customize")
  const customizeProviders = useMemo(
    () =>
      settingsPlugins.map((p) => {
        const meta = getProviderInstanceMeta(p.id, pluginSettings, pluginsMeta)
        const live = descriptors.filter((d) => d.pluginId === p.id).length
        const family = customizeFamily(meta?.baseProviderId ?? p.id)
        const name = !showAccountIdentity && p.instanceLabel
          ? pluginsMeta.find((plugin) => plugin.id === p.baseProviderId)?.name ?? p.baseProviderId
          : p.name
        return { id: p.id, name, iconUrl: meta?.iconUrl, enabled: p.enabled, metricCount: live || meta?.lines.length || 0, family,
          setupFound: localSetups.has(p.id) }
      }),
    [settingsPlugins, pluginSettings, pluginsMeta, descriptors, showAccountIdentity, localSetups],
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

  const speedProviders = displayPlugins.map((p) => ({
    baseProviderId: getProviderInstanceMeta(p.meta.id, pluginSettings, pluginsMeta)?.baseProviderId ?? providerFamily(p.meta.id),
    name: p.meta.name,
    iconUrl: p.meta.iconUrl,
  }))
  const refreshing = displayPlugins.some((p) => p.loading)
  const enabledNames = displayPlugins.map((p) => p.meta.name)

  let title = ""
  let resetControl: React.ReactNode
  let content: React.ReactNode = null
  switch (screen.id) {
    case "dashboard":
      content = (
        <div className={cn("flex flex-col motion-stagger", compact ? "gap-[6px]" : "gap-[10px]")}>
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
            <TotalSpendCard providers={dashboard.spendProviders} outputs={dashboard.spendOutputs} compact={compact}
              providerName={providerName} iconFor={providerIcon} nowMs={nowMs} />
          ) : null}
          <WidgetGroupedList
            groups={dashboard.groups}
            compact={compact}
            displayMode={dashboard.displayMode}
            nowMs={nowMs}
            onRefreshPlugin={appContentProps.onRetryPlugin}
            onToggleResetTime={appContentProps.onResetTimerDisplayModeToggle}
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
          onOpenSettings={openSettings}
        />
      )
      break
    case "provider": {
      const { pluginId } = screen
      const metrics = providerMetrics(pluginId)
      const group = customizeGroups.find((item) => item.accounts.some((account) => account.id === pluginId))
      const trayVisible = !(layoutActions.hiddenTrayProviderIds ?? []).includes(pluginId)
      title = group?.family ?? group?.name ?? "Provider"
      const accountName = showAccountIdentity ? group?.accounts.find((account) => account.id === pluginId)?.name ?? title : title
      resetControl = <ResetCustomizationButton providerName={accountName} onReset={() => customize.resetProvider(pluginId)} />
      content = (
        <div className="space-y-[14px]">
          {group?.family ? (
            <CustomizeAccountControls accounts={group.accounts} current={pluginId} family={group.family}
              showIdentity={showAccountIdentity}
              onSelect={(id) => setStack((previous) => [...previous.slice(0, -1), { id: "provider", pluginId: id }])}
              onToggle={(enabled) => customize.setEnabled([pluginId], enabled)} />
          ) : null}
          <div>
            <SectionHeader>System Tray</SectionHeader>
            <GroupCard className="flex items-center justify-between gap-2 px-3 py-2 text-[13px]">
              <span>Show in System Tray</span>
              <MacSwitch checked={trayVisible} label="Show in System Tray"
                onCheckedChange={(visible) => customize.setTrayVisible(pluginId, visible)} />
            </GroupCard>
            {group?.family === "Codex" && layoutActions.suppressCodexTray ? (
              <p className="px-2 pt-2 text-[11px] text-muted-foreground">All Codex accounts are hidden in Settings → System Tray. This account’s preference is saved.</p>
            ) : null}
          </div>
          {pluginSettings && !pluginSettings.disabled.includes(pluginId) ? (
            <ProviderTraySnooze key={pluginId} id={pluginId} meters={traySnoozeMeters({
              meta: getProviderInstanceMeta(pluginId, pluginSettings, pluginsMeta),
              data: displayPlugins.find((plugin) => plugin.meta.id === pluginId)?.data ?? null,
              settings: pluginSettings,
              pinnedIds: layoutActions.pinnedMetricIds ?? [],
              layout: "modern",
              preferWeeklyLimit: preferMenubarWeeklyLimit,
            })} />
          ) : null}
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
      title = screen.page ? t(`modern.settingsPages.${screen.page}.title`) : t("modern.settings")
      content = (
        <AppContent
          {...appContentProps}
          displayPlugins={displayPlugins}
          settingsPlugins={settingsPlugins}
          selectedPlugin={null}
          viewOverride="settings"
          settingsPage={screen.page}
          onOpenSettingsPage={(page) => push({ id: "settings", page })}
          updateStatus={updateStatus}
          onUpdateCheck={onUpdateCheck}
          onUpdateInstall={onUpdateInstall}
        />
      )
      break
    case "history":
      content = (
        <UsageHistoryView nowMs={nowMs} onOpenSettings={openSettings} providerName={providerName}
          iconFor={providerIcon} enabledProviders={displayPlugins} />
      )
      break
    case "speed":
      content = (
        <Suspense fallback={<p role="status" className="py-8 text-center text-[13px] text-muted-foreground">Loading Token Speed…</p>}>
          <TokenSpeedView providers={speedProviders} compact={compact} />
        </Suspense>
      )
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
        <div className="flex min-h-0 flex-1 flex-col" inert={quickOpen}>
          {screen.id === "dashboard" || screen.id === "history" || screen.id === "speed" ? (
            <ModernTabBar active={screen.id} onSelect={selectTab}
              onOpenCustomize={() => push({ id: "customize" })} onOpenSettings={openSettings} />
          ) : (
            <NavBar title={title} onBack={back}
              resetControl={screen.id === "customize" ? <ResetCustomizationButton onReset={customize.resetAll} /> : resetControl} />
          )}
          <div data-panel-scroll className="min-h-0 flex-1 overflow-y-auto scrollbar-none">
            <div
              ref={contentRef}
              key={screenKeyOf(screen)}
              tabIndex={-1}
              className={cn("motion-view px-[14px] pb-[14px]", compact ? "pt-[10px]" : "pt-[14px]")}
            >
              {content}
            </div>
          </div>
          <SettingsSaveNotice />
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
            showOptions={screen.id === "dashboard"}
            onQuickActions={() => setQuickOpen(true)}
            onQuit={() => {
              if (isTauri()) invoke("quit_app").catch(console.error)
            }}
          />
        </div>
        {quickOpen && (
          <QuickActions providers={customizeProviders} onSelect={selectAction} onClose={() => setQuickOpen(false)} />
        )}
      </div>
    </div>
  )
}
