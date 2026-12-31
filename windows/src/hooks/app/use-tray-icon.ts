import { useCallback, useEffect, useRef, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { resolveResource } from "@tauri-apps/api/path"
import { TrayIcon } from "@tauri-apps/api/tray"
import type { PluginMeta } from "@/lib/plugin-types"
import type { DisplayMode, MenubarIconStyle, PluginSettings } from "@/lib/settings"
import { getEnabledPluginIds, getProviderInstanceMeta } from "@/lib/settings"
import { resolveTrayReadout } from "@/lib/modern-tray-bars"
import { parseMetricId } from "@/lib/metric-id"

import {
  getTrayForegroundHex,
  renderTrayBarsIcon,
  type TrayBarsIconArgs,
  type TrayProviderIcon,
} from "@/lib/tray-bars-icon"
import { getTrayIconSizePx } from "@/lib/tray-icon-size"
import { formatTrayIssuesAppendage } from "@/lib/tray-health"
import type { TrayPrimaryBar } from "@/lib/tray-primary-progress"
import { pickTrayProviderId } from "@/lib/tray-provider-id"
import { fitTrayTooltipToLimit, formatTrayItemCaption, formatTrayTooltip } from "@/lib/tray-tooltip"
import { formatTopTrayInsightLine } from "@/lib/usage-insights"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

import type { PluginState } from "@/hooks/app/types"
import { useSystemDarkMode } from "@/hooks/use-system-dark-mode"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { trayVisibleSettings } from "@/lib/customization"
import { traySnoozeMeters, traySnoozeStatus } from "@/lib/tray-snooze"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import type { UILayout } from "@/lib/settings"

type TrayUpdateReason = "probe" | "settings" | "init"

type UseTrayIconArgs = {
  pluginsMeta: PluginMeta[]
  pluginSettings: PluginSettings | null
  pluginStates: Record<string, PluginState>
  displayMode: DisplayMode
  menubarIconStyle: MenubarIconStyle
  preferMenubarWeeklyLimit: boolean
  activeView: string
  uiLayout: UILayout
}

export type TraySettingsPreview = {
  bars: TrayPrimaryBar[]
  providerBars: TrayPrimaryBar[]
  providerIconUrl?: string
  providerIconUrls: Record<string, string | undefined>
  providerPercentText: string
}

const EMPTY_TRAY_SETTINGS_PREVIEW: TraySettingsPreview = {
  bars: [],
  providerBars: [],
  providerIconUrls: {},
  providerPercentText: "--%",
}

function isSameTraySettingsPreview(a: TraySettingsPreview, b: TraySettingsPreview): boolean {
  if (a.providerIconUrl !== b.providerIconUrl) return false
  if (a.providerPercentText !== b.providerPercentText) return false
  const aIconIds = Object.keys(a.providerIconUrls).sort()
  const bIconIds = Object.keys(b.providerIconUrls).sort()
  if (aIconIds.length !== bIconIds.length) return false
  for (let i = 0; i < aIconIds.length; i += 1) {
    const id = aIconIds[i]
    if (id !== bIconIds[i]) return false
    if (a.providerIconUrls[id] !== b.providerIconUrls[id]) return false
  }
  if (a.bars.length !== b.bars.length) return false
  if (a.providerBars.length !== b.providerBars.length) return false
  for (let i = 0; i < a.bars.length; i += 1) {
    if (a.bars[i]?.id !== b.bars[i]?.id) return false
    if (a.bars[i]?.items?.[0]?.fraction !== b.bars[i]?.items?.[0]?.fraction) return false
  }
  for (let i = 0; i < a.providerBars.length; i += 1) {
    if (a.providerBars[i]?.id !== b.providerBars[i]?.id) return false
    if (a.providerBars[i]?.items?.[0]?.fraction !== b.providerBars[i]?.items?.[0]?.fraction) return false
  }
  return true
}

function getProviderPercentText(args: {
  providerBars: TrayPrimaryBar[]
  displayMode: DisplayMode
}): string {
  const first = args.providerBars[0]?.items?.[0]
  if (!first) return "--%"
  return formatTrayItemCaption(first, args.displayMode)
}

export function useTrayIcon({
  pluginsMeta,
  pluginSettings,
  pluginStates,
  displayMode,
  menubarIconStyle,
  preferMenubarWeeklyLimit,
  activeView,
  uiLayout,
}: UseTrayIconArgs) {
  const trayRef = useRef<TrayIcon | null>(null)
  const trayGaugeIconPathRef = useRef<string | null>(null)
  const trayUpdateTimerRef = useRef<number | null>(null)
  const snoozeWakeTimerRef = useRef<number | null>(null)
  const trayUpdatePendingRef = useRef(false)
  const trayUpdateQueuedRef = useRef(false)
  const appliedTray = useRef<{ icon?: string; title?: string | null; tooltip?: string | null; summary?: string }>({})
  const [trayReady, setTrayReady] = useState(false)
  const [traySettingsPreview, setTraySettingsPreview] = useState<TraySettingsPreview>(
    EMPTY_TRAY_SETTINGS_PREVIEW
  )

  const pluginsMetaRef = useRef(pluginsMeta)
  const pluginSettingsRef = useRef(pluginSettings)
  const pluginStatesRef = useRef(pluginStates)
  const displayModeRef = useRef(displayMode)
  const menubarIconStyleRef = useRef(menubarIconStyle)
  const preferMenubarWeeklyLimitRef = useRef(preferMenubarWeeklyLimit)
  const activeViewRef = useRef(activeView)
  const uiLayoutRef = useRef(uiLayout)
  const pinnedMetricIdsRef = useRef<string[]>([])
  const trayFocusProviderIdRef = useRef<string | null>(null)
  const lastTrayProviderIdRef = useRef<string | null>(null)

  const systemDark = useSystemDarkMode()
  const showTrayInsight = useAppPreferencesStore((state) => state.showTrayInsight)
  // Tray copy is built outside render, so re-schedule when the formatter or
  // exchange-rate inputs behind formatMoney change its text.
  const appLocale = useAppPreferencesStore((state) => state.appLocale)
  const displayCurrency = useAppPreferencesStore((state) => state.displayCurrency)
  const exchangeRatesRevision = useAppPreferencesStore((state) => state.exchangeRatesRevision)
  const showTrayInsightRef = useRef(showTrayInsight)
  const systemDarkRef = useRef(systemDark)
  useEffect(() => {
    systemDarkRef.current = systemDark
  }, [systemDark])
  useEffect(() => {
    showTrayInsightRef.current = showTrayInsight
  }, [showTrayInsight])

  useEffect(() => {
    pluginsMetaRef.current = pluginsMeta
  }, [pluginsMeta])

  useEffect(() => {
    pluginSettingsRef.current = pluginSettings
  }, [pluginSettings])

  useEffect(() => {
    pluginStatesRef.current = pluginStates
  }, [pluginStates])

  useEffect(() => {
    displayModeRef.current = displayMode
  }, [displayMode])

  useEffect(() => {
    menubarIconStyleRef.current = menubarIconStyle
  }, [menubarIconStyle])

  useEffect(() => {
    preferMenubarWeeklyLimitRef.current = preferMenubarWeeklyLimit
  }, [preferMenubarWeeklyLimit])

  useEffect(() => {
    activeViewRef.current = activeView
  }, [activeView])

  useEffect(() => {
    uiLayoutRef.current = uiLayout
  }, [uiLayout])

  useEffect(() => {
    const layout = useModernLayoutStore.getState()
    pinnedMetricIdsRef.current = layout.pinnedMetricIds
    trayFocusProviderIdRef.current = layout.trayFocusProviderId
    return useModernLayoutStore.subscribe((state) => {
      pinnedMetricIdsRef.current = state.pinnedMetricIds
      trayFocusProviderIdRef.current = state.trayFocusProviderId
    })
  }, [])

  const scheduleTrayIconUpdate = useCallback((
    _reason: TrayUpdateReason,
    delayMs = 0,
  ) => {
    if (trayUpdateTimerRef.current !== null) {
      window.clearTimeout(trayUpdateTimerRef.current)
      trayUpdateTimerRef.current = null
    }

    trayUpdateTimerRef.current = window.setTimeout(() => {
      trayUpdateTimerRef.current = null
      if (trayUpdatePendingRef.current) {
        trayUpdateQueuedRef.current = true
        return
      }
      trayUpdatePendingRef.current = true

      const finalizeUpdate = () => {
        trayUpdatePendingRef.current = false
        if (!trayUpdateQueuedRef.current) return
        trayUpdateQueuedRef.current = false
        scheduleTrayIconUpdate("probe", 0)
      }

      const tray = trayRef.current
      if (!tray) {
        finalizeUpdate()
        return
      }

      const ink = getTrayForegroundHex(systemDarkRef.current)
      const isWindows = typeof navigator !== "undefined" && /Windows/i.test(navigator.userAgent)
      const isLinux = typeof navigator !== "undefined" && /Linux/i.test(navigator.userAgent) && !/Android/i.test(navigator.userAgent)

      const applyTray = ({
        iconKey,
        setIcon,
        title,
        tooltip,
      }: {
        iconKey?: string
        setIcon?: () => Promise<void>
        title?: string | null
        tooltip: string
      }) => {
        const nextTooltip = isWindows ? fitTrayTooltipToLimit(tooltip) : tooltip
        const applied = appliedTray.current
        void (async () => {
          if (iconKey !== undefined && setIcon && applied.icon !== iconKey) {
            await setIcon()
            applied.icon = iconKey
          }
          if (title !== undefined && applied.title !== title) {
            if (typeof tray.setTitle === "function" && !isWindows) await tray.setTitle(title)
            applied.title = title
          }
          if (applied.tooltip !== nextTooltip) {
            if (typeof tray.setTooltip === "function" && !isLinux) await tray.setTooltip(nextTooltip)
            applied.tooltip = nextTooltip
          }
          if (isLinux && isTauri() && applied.summary !== tooltip) {
            await invoke("update_tray_usage_summary", { summary: tooltip })
            applied.summary = tooltip
          }
        })()
          .catch((error) => console.error("Failed to update tray icon:", error))
          .finally(finalizeUpdate)
      }

      const restoreGaugeIcon = () => {
        const gaugePath = trayGaugeIconPathRef.current
        if (!gaugePath) {
          appliedTray.current.icon = undefined
          applyTray({ tooltip: "QuotaBar" })
          return
        }
        applyTray({
          iconKey: JSON.stringify({ gaugePath }),
          setIcon: () => tray.setIconWithAsTemplate(gaugePath, true),
          title: "",
          tooltip: "QuotaBar",
        })
      }

      const settings = pluginSettingsRef.current
      if (!settings) {
        setTraySettingsPreview(EMPTY_TRAY_SETTINGS_PREVIEW)
        restoreGaugeIcon()
        return
      }
      const { hiddenTrayProviderIds, suppressCodexTray } = useModernLayoutStore.getState()
      const visibleSettings = uiLayoutRef.current === "modern"
        ? trayVisibleSettings(settings, hiddenTrayProviderIds ?? [], suppressCodexTray === true)
        : settings
      if (snoozeWakeTimerRef.current !== null) {
        window.clearTimeout(snoozeWakeTimerRef.current)
        snoozeWakeTimerRef.current = null
      }
      const snooze = useUsagePresentationStore.getState().traySnooze
      let nextWake = Infinity
      const snoozedIds = new Set<string>()
      const now = Date.now()
      if (snooze.enabled || Object.keys(snooze.manualUntil).length > 0) {
        for (const id of getEnabledPluginIds(visibleSettings, pluginsMetaRef.current)) {
          const lines = traySnoozeMeters({
            meta: getProviderInstanceMeta(id, visibleSettings, pluginsMetaRef.current),
            data: pluginStatesRef.current[id]?.data ?? null,
            settings: visibleSettings,
            pinnedIds: pinnedMetricIdsRef.current,
            layout: uiLayoutRef.current,
            preferWeeklyLimit: preferMenubarWeeklyLimitRef.current,
          })
          const status = traySnoozeStatus(snooze, id, lines, now)
          if (status.snoozed) snoozedIds.add(id)
          if (status.wakesAt !== null) nextWake = Math.min(nextWake, status.wakesAt)
        }
      }
      if (Number.isFinite(nextWake)) {
        snoozeWakeTimerRef.current = window.setTimeout(
          () => scheduleTrayIconUpdate("settings"), Math.min(2_147_483_647, nextWake - now),
        )
      }
      const eligibleSettings = trayVisibleSettings(visibleSettings, [...snoozedIds], false)
      const showAccountIdentity = useAppPreferencesStore.getState().showAccountIdentity
      const currentSettings = showAccountIdentity ? eligibleSettings : {
        ...eligibleSettings,
        providerLabels: undefined,
        providerInstances: Object.fromEntries(Object.entries(eligibleSettings.providerInstances ?? {})
          .map(([id, instance]) => [id, { ...instance, label: "" }])),
      }

      const enabledPluginIds = getEnabledPluginIds(currentSettings, pluginsMetaRef.current)
      if (enabledPluginIds.length === 0) {
        setTraySettingsPreview(EMPTY_TRAY_SETTINGS_PREVIEW)
        restoreGaugeIcon()
        return
      }

      const style = menubarIconStyleRef.current
      const sizePx = getTrayIconSizePx(window.devicePixelRatio)
      const nextActiveView = activeViewRef.current
      const activeProviderId =
        nextActiveView !== "home" &&
        nextActiveView !== "settings"
          ? nextActiveView
          : null

      const pinnedIds = pinnedMetricIdsRef.current
      const firstPinnedProviderId = (() => {
        for (const id of pinnedIds) {
          const parsed = parseMetricId(id)
          if (parsed && enabledPluginIds.includes(parsed.pluginId)) return parsed.pluginId
        }
        return null
      })()

      const focusFromLayout = trayFocusProviderIdRef.current
      const trayProviderId = pickTrayProviderId({
        uiLayout: uiLayoutRef.current,
        enabledPluginIds,
        activeProviderId,
        trayFocusProviderId: focusFromLayout,
        lastTrayProviderId: lastTrayProviderIdRef.current,
        firstPinnedProviderId,
      })
      if (trayProviderId) lastTrayProviderIdRef.current = trayProviderId

      const { barsForPreview, providerBars, tooltipBars } = resolveTrayReadout({
        uiLayout: uiLayoutRef.current,
        pinnedMetricIds: pinnedMetricIdsRef.current,
        pluginsMeta: pluginsMetaRef.current,
        pluginSettings: currentSettings,
        pluginStates: pluginStatesRef.current,
        displayMode: displayModeRef.current,
        preferWeeklyLimit: preferMenubarWeeklyLimitRef.current,
      }, trayProviderId)

      const providerMeta = trayProviderId
        ? getProviderInstanceMeta(trayProviderId, currentSettings, pluginsMetaRef.current)
        : null
      const providerIconUrl = providerMeta?.iconUrl
      const providerColor = providerMeta?.brandColor
      const providerIconUrls = Object.fromEntries(
        barsForPreview.map((bar) => [
          bar.id,
          getProviderInstanceMeta(bar.id, currentSettings, pluginsMetaRef.current)?.iconUrl,
        ])
      )
      const providerIcons: TrayProviderIcon[] = barsForPreview.map((bar) => ({
        id: bar.id,
        iconUrl: providerIconUrls[bar.id],
        color: getProviderInstanceMeta(bar.id, currentSettings, pluginsMetaRef.current)?.brandColor,
      }))
      const providerPercentText = getProviderPercentText({
        providerBars,
        displayMode: displayModeRef.current,
      })

      const nextPreview: TraySettingsPreview = {
        bars: barsForPreview,
        providerBars,
        providerIconUrl,
        providerIconUrls,
        providerPercentText,
      }
      setTraySettingsPreview((prev) =>
        isSameTraySettingsPreview(prev, nextPreview) ? prev : nextPreview
      )

      const baseTooltip = formatTrayTooltip(
        tooltipBars,
        pluginsMetaRef.current,
        displayModeRef.current,
        currentSettings
      )
      let insightLine: string | null = null
      if (showTrayInsightRef.current) {
        const displayPlugins = enabledPluginIds
          .map((id) => {
            const meta = getProviderInstanceMeta(id, currentSettings, pluginsMetaRef.current)
            if (!meta) return null
            const state =
              pluginStatesRef.current[id] ?? {
                data: null,
                loading: false,
                error: null,
                lastManualRefreshAt: null,
                lastUpdatedAt: null,
              }
            return { meta, ...state }
          })
          .filter((plugin): plugin is NonNullable<typeof plugin> => Boolean(plugin))
        insightLine = formatTopTrayInsightLine({
          plugins: displayPlugins,
          pluginSettings: currentSettings,
          preferWeeklyLimit: preferMenubarWeeklyLimitRef.current,
        })
      }
      const tooltipBody = insightLine ? `${baseTooltip}\n\n${insightLine}` : baseTooltip
      const issuesLine = formatTrayIssuesAppendage({
        pluginsMeta: pluginsMetaRef.current,
        pluginSettings: currentSettings,
        pluginStates: pluginStatesRef.current,
        showDetails: showAccountIdentity,
      })
      const tooltip = issuesLine ? `${tooltipBody}\n${issuesLine}` : tooltipBody
      const providerStyle = style !== "bars" && style !== "logoGrid"
      if (providerStyle && !trayProviderId) {
        restoreGaugeIcon()
        return
      }

      const iconArgs: TrayBarsIconArgs =
        style === "bars" || style === "logoGrid"
          ? {
              bars: barsForPreview,
              sizePx,
              style,
              providerIcons: style === "logoGrid" ? providerIcons : undefined,
              foregroundHex: ink,
            }
          : style === "donut" || style === "logoBar"
            ? { bars: providerBars, sizePx, style, providerIconUrl, providerColor, foregroundHex: ink }
            : {
                bars: providerBars,
                sizePx,
                style: "provider",
                providerIconUrl,
                providerColor,
                percentText: providerPercentText,
                hideIcon: false,
                foregroundHex: ink,
              }
      const title = iconArgs.style === "provider" ? null : ""

      const iconKey = JSON.stringify(iconArgs)
      applyTray({
        iconKey,
        title,
        tooltip,
        setIcon: async () => {
          const image = await renderTrayBarsIcon(iconArgs)
          try {
            await tray.setIconWithAsTemplate(image, false)
          } finally {
            await image.close().catch((error) => console.error("Failed to release tray image:", error))
          }
        },
      })
    }, delayMs)
  }, [])

  const trayInitializedRef = useRef(false)
  useEffect(() => {
    const unsubscribe = useUsagePresentationStore.subscribe((next, previous) => {
      if (next.traySnooze !== previous.traySnooze) scheduleTrayIconUpdate("settings")
    })
    const unsubscribeIdentity = useAppPreferencesStore.subscribe((next, previous) => {
      if (next.showAccountIdentity !== previous.showAccountIdentity) scheduleTrayIconUpdate("settings")
    })
    return () => {
      unsubscribe()
      unsubscribeIdentity()
      if (snoozeWakeTimerRef.current !== null) window.clearTimeout(snoozeWakeTimerRef.current)
    }
  }, [scheduleTrayIconUpdate])

  useEffect(() => {
    if (trayInitializedRef.current) return
    let cancelled = false

      ; (async () => {
        try {
          const tray = await TrayIcon.getById("tray")
          if (cancelled) return
          trayRef.current = tray
          trayInitializedRef.current = true

          try {
            trayGaugeIconPathRef.current = await resolveResource("icons/tray-icon.png")
          } catch (e) {
            console.error("Failed to resolve tray gauge icon resource:", e)
          }

          if (cancelled) return
          setTrayReady(true)
        } catch (e) {
          console.error("Failed to load tray icon handle:", e)
        }
      })()

    return () => {
      cancelled = true
    }
  }, [])

  // Apply the initial icon once tray, settings and plugin metadata are all
  // ready. Re-running on every pluginSettings object change would bypass the
  // settings debounce and redraw the tray on each edit.
  const trayInitReady = trayReady && pluginSettings !== null && pluginsMeta.length > 0
  const trayInitAppliedRef = useRef(false)
  useEffect(() => {
    if (!trayInitReady) {
      trayInitAppliedRef.current = false
      return
    }
    if (trayInitAppliedRef.current) return
    trayInitAppliedRef.current = true
    scheduleTrayIconUpdate("init", 0)
  }, [trayInitReady, scheduleTrayIconUpdate])

  useEffect(() => {
    if (!trayReady) return
    let lastPins = useModernLayoutStore.getState().pinnedMetricIds.join("|")
    let lastFocus = useModernLayoutStore.getState().trayFocusProviderId ?? ""
    let lastInit = useModernLayoutStore.getState().initialized
    let lastHidden = useModernLayoutStore.getState().hiddenTrayProviderIds
    let lastSuppressCodex = useModernLayoutStore.getState().suppressCodexTray
    return useModernLayoutStore.subscribe((state) => {
      const pins = state.pinnedMetricIds.join("|")
      const focus = state.trayFocusProviderId ?? ""
      if (pins !== lastPins || focus !== lastFocus || state.initialized !== lastInit ||
          state.hiddenTrayProviderIds !== lastHidden || state.suppressCodexTray !== lastSuppressCodex) {
        lastPins = pins
        lastFocus = focus
        lastInit = state.initialized
        lastHidden = state.hiddenTrayProviderIds
        lastSuppressCodex = state.suppressCodexTray
        scheduleTrayIconUpdate("settings", 0)
      }
    })
  }, [scheduleTrayIconUpdate, trayReady])

  useEffect(() => {
    if (!trayReady) return
    scheduleTrayIconUpdate("settings", 0)
  }, [
    activeView,
    appLocale,
    displayCurrency,
    displayMode,
    exchangeRatesRevision,
    menubarIconStyle,
    preferMenubarWeeklyLimit,
    scheduleTrayIconUpdate,
    showTrayInsight,
    trayReady,
    uiLayout,
  ])

  useEffect(() => {
    if (!trayReady) return
    scheduleTrayIconUpdate("settings", 0)
  }, [scheduleTrayIconUpdate, systemDark, trayReady])

  useEffect(() => {
    return () => {
      if (trayUpdateTimerRef.current !== null) {
        window.clearTimeout(trayUpdateTimerRef.current)
        trayUpdateTimerRef.current = null
      }
      trayUpdatePendingRef.current = false
      trayUpdateQueuedRef.current = false
    }
  }, [])

  return {
    scheduleTrayIconUpdate,
    traySettingsPreview,
  }
}
