import layoutCatalog from "../../../Sources/QuotaBar/Resources/portable_layout.json"
import { PANEL_STYLES, SHADOW_COLORS } from "@/lib/modern-appearance"
import type { ProfilePreferences, ProfileUsagePreferences } from "@/lib/settings"
import {
  DEFAULT_CUSTOM_SPEND_PERIODS, SPEND_PERIOD_SLOTS, spendPeriodFromDays, uniqueSpendPeriods,
} from "@/lib/spend-periods"

export const PROFILE_SCHEMA = "quotabar.layout.v1"
export const MAX_PROFILE_BYTES = 256 * 1024
const MAX_ARGUMENT_BYTES = 512
export const PORTABLE_PROVIDERS: Readonly<Record<string, Readonly<Record<string, string>>>> = layoutCatalog.providers
const PORTABLE_SETTINGS = new Set(layoutCatalog.settings)

const utf8Encoder = new TextEncoder()

function utf8ByteLength(text: string): number {
  return utf8Encoder.encode(text).length
}

function shortSingleLine(value: string, errorMessage: string): string {
  const bytes = utf8ByteLength(value)
  if (bytes === 0 || bytes > MAX_ARGUMENT_BYTES || value.includes("\n") || value.includes("\r")) {
    throw new Error(errorMessage)
  }
  return value
}

export type ProfileMetric = {
  id: string
  visible: boolean
  pinned: boolean
  onDemand: boolean
  onDemandOnEnable?: boolean
  explicitlyEnabled?: boolean
}
export type ProfileProvider = { id: string; enabled: boolean; menuBarVisible: boolean; metrics: ProfileMetric[] }
export type PortableProfile = {
  schema: typeof PROFILE_SCHEMA
  settings?: Record<string, string>
  providers?: ProfileProvider[]
  menuBarUsageShown?: boolean
  allCodexAccountsHidden?: boolean
  windowsDefaultSpendPeriods?: boolean
}

function object(value: unknown): Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("The profile has an invalid entry.")
  }
  return value as Record<string, unknown>
}

function required<T extends "string" | "boolean">(value: unknown, type: T) {
  if (typeof value !== type) throw new Error("The profile has a missing or invalid entry.")
  return value as T extends "string" ? string : boolean
}

function list<T extends { id: string }>(value: unknown, decode: (entry: unknown) => T): T[] {
  if (!Array.isArray(value)) throw new Error("The profile has an invalid list.")
  const entries = value.map(decode)
  if (new Set(entries.map(({ id }) => id)).size !== entries.length) {
    throw new Error("The profile lists a provider or metric twice.")
  }
  return entries
}

export function parseProfile(text: string): PortableProfile {
  if (utf8ByteLength(text) > MAX_PROFILE_BYTES) {
    throw new Error("Choose a profile under 256 KB.")
  }
  let raw: unknown
  try { raw = JSON.parse(text) } catch { throw new Error("Choose a valid QuotaBar JSON profile.") }
  const value = object(raw)
  if (value.schema !== PROFILE_SCHEMA) throw new Error("Choose a QuotaBar layout profile.")
  return {
    schema: PROFILE_SCHEMA,
    settings: value.settings == null ? undefined : Object.fromEntries(
      Object.entries(object(value.settings)).map(([key, setting]) => [
        shortSingleLine(key, "Setting names and values must be single lines of 1 to 512 bytes."),
        shortSingleLine(
          required(setting, "string"),
          "Setting names and values must be single lines of 1 to 512 bytes.",
        ),
      ]),
    ),
    providers: value.providers == null ? undefined : list(value.providers, entry => {
      const provider = object(entry)
      return {
        id: shortSingleLine(
          required(provider.id, "string"),
          "Provider IDs must be single lines of 1 to 512 bytes.",
        ),
        enabled: required(provider.enabled, "boolean"),
        menuBarVisible: required(provider.menuBarVisible, "boolean"),
        metrics: list(provider.metrics, entry => {
          const metric = object(entry)
          const id = shortSingleLine(
            required(metric.id, "string"),
            "Metric IDs must be single lines of 1 to 512 bytes.",
          )
          const visible = required(metric.visible, "boolean")
          const pinned = required(metric.pinned, "boolean")
          const onDemand = required(metric.onDemand, "boolean")
          const onDemandOnEnable = metric.onDemandOnEnable == null
            ? undefined : required(metric.onDemandOnEnable, "boolean")
          const explicitlyEnabled = metric.explicitlyEnabled == null
            ? undefined : required(metric.explicitlyEnabled, "boolean")
          if (explicitlyEnabled === true && !visible) {
            throw new Error(`${id} cannot be explicitly enabled while hidden.`)
          }
          if (onDemandOnEnable === true && (visible || onDemand)) {
            throw new Error(`${id} cannot wait to move On Demand when already visible or On Demand.`)
          }
          return {
            id,
            visible,
            pinned,
            onDemand,
            ...(onDemandOnEnable !== undefined ? { onDemandOnEnable } : {}),
            ...(explicitlyEnabled !== undefined ? { explicitlyEnabled } : {}),
          }
        }),
      }
    }),
    menuBarUsageShown: value.menuBarUsageShown == null ? undefined : required(value.menuBarUsageShown, "boolean"),
    allCodexAccountsHidden: value.allCodexAccountsHidden == null ? undefined : required(value.allCodexAccountsHidden, "boolean"),
    windowsDefaultSpendPeriods: value.windowsDefaultSpendPeriods == null
      ? undefined : required(value.windowsDefaultSpendPeriods, "boolean"),
  }
}

const toggle = (value: boolean) => value ? "on" : "off"
const CLOCK = { auto: "auto", "12h": "12-hour", "24h": "24-hour" } as const
const RESET = { relative: "countdown", absolute: "exact-time" } as const

export function exportProfilePreferences(prefs: ProfilePreferences, usage: ProfileUsagePreferences) {
  const settings: Record<string, string> = {
    "panel-style": prefs.modernAppearance.panelStyle,
    "shadow-color": prefs.modernAppearance.shadowColor,
    density: prefs.modernDensity === "regular" ? "default" : "compact",
    "time-format": CLOCK[prefs.timeFormatMode],
    "reduce-animations": toggle(prefs.reduceAnimations),
    "show-usage-as": prefs.displayMode,
    "reset-times": RESET[prefs.resetTimerDisplayMode],
    "always-show-pacing": toggle(usage.alwaysShowPacing),
    "show-turned-off-providers": toggle(usage.showTurnedOffUsage),
    "show-provider-breakdown": toggle(usage.showProviderBreakdown),
    "show-total-spend": toggle(prefs.showTotalSpend),
    "spend-focus": prefs.totalSpendMetric === "tokens" ? "tokens" : "api-cost",
  }
  if (prefs.themeMode !== "glass") settings.theme = prefs.themeMode
  if (usage.spendPeriods) {
    for (const slot of SPEND_PERIOD_SLOTS) {
      settings[`${slot}-period`] = usage.spendPeriods[slot].toLowerCase().replace(" ", "-")
    }
  }
  return { settings, windowsDefaultSpendPeriods: usage.spendPeriods === null ? true : undefined }
}

export function previewProfilePreferences(
  profile: PortableProfile, current: ProfilePreferences, currentUsage: ProfileUsagePreferences,
) {
  const preferences: Partial<ProfilePreferences> = {}
  const usage: Partial<ProfileUsagePreferences> = {}
  let supported = 0
  let skipped = Number(profile.menuBarUsageShown !== undefined) + Number(profile.allCodexAccountsHidden !== undefined)
  function choice<T extends string>(name: string, options: readonly T[], apply: (value: T) => void) {
    const value = profile.settings?.[name]
    if (value === undefined) return
    const option = options.find(item => item === value)
    if (option === undefined) throw new Error(`The profile has an invalid ${name.replace(/-/g, " ")} setting.`)
    apply(option)
    supported++
  }
  function boolean(name: string, apply: (value: boolean) => void) {
    const raw = profile.settings?.[name]
    if (raw === undefined) return
    const normalized = raw.trim().toLowerCase()
    if (!["on", "off", "true", "false", "yes", "no"].includes(normalized)) {
      throw new Error(`The profile has an invalid ${name.replace(/-/g, " ")} setting.`)
    }
    apply(normalized === "on" || normalized === "true" || normalized === "yes")
    supported++
  }
  choice("theme", ["system", "light", "dark"], value => { preferences.themeMode = value })
  choice("density", ["default", "compact"], value => { preferences.modernDensity = value === "default" ? "regular" : value })
  choice("panel-style", PANEL_STYLES, value => {
    preferences.modernAppearance = { ...current.modernAppearance, panelStyle: value }
  })
  choice("shadow-color", SHADOW_COLORS, value => {
    preferences.modernAppearance = { ...current.modernAppearance, ...preferences.modernAppearance, shadowColor: value }
  })
  choice("time-format", ["auto", "12-hour", "24-hour"], value => {
    preferences.timeFormatMode = value === "auto" ? value : value === "12-hour" ? "12h" : "24h"
  })
  choice("reset-times", ["countdown", "exact-time"], value => {
    preferences.resetTimerDisplayMode = value === "countdown" ? "relative" : "absolute"
  })
  choice("show-usage-as", ["used", "left"], value => { preferences.displayMode = value })
  choice("spend-focus", ["api-cost", "tokens"], value => {
    preferences.totalSpendMetric = value === "tokens" ? value : "apiSpend"
  })
  boolean("reduce-animations", value => { preferences.reduceAnimations = value })
  boolean("always-show-pacing", value => { usage.alwaysShowPacing = value })
  boolean("show-turned-off-providers", value => { usage.showTurnedOffUsage = value })
  boolean("show-provider-breakdown", value => { usage.showProviderBreakdown = value })
  boolean("show-total-spend", value => { preferences.showTotalSpend = value })

  for (const slot of SPEND_PERIOD_SLOTS) {
    const rawValue = profile.settings?.[`${slot}-period`]
    if (rawValue === undefined) continue
    const value = rawValue.trim().toLowerCase()
    const days = /^(?:last(?: +|-))?([1-9]\d*)(?:(?: +|-)?days?)?$/.exec(value)
    const period = value === "today" ? "Today" : value === "yesterday" ? "Yesterday"
      : days ? spendPeriodFromDays(Number(days[1])) : null
    if (!period) {
      if (!days || !Number.isSafeInteger(Number(days[1]))) throw new Error("The profile has an invalid spend period.")
      skipped++
      continue
    }
    usage.spendPeriods = { ...(usage.spendPeriods ?? currentUsage.spendPeriods ?? DEFAULT_CUSTOM_SPEND_PERIODS), [slot]: period }
    supported++
  }
  if (usage.spendPeriods) usage.spendPeriods = uniqueSpendPeriods(usage.spendPeriods)
  if (profile.windowsDefaultSpendPeriods === true) {
    if (SPEND_PERIOD_SLOTS.some(slot => profile.settings?.[`${slot}-period`] !== undefined)) {
      throw new Error("The profile mixes fixed and custom spend periods.")
    }
    usage.spendPeriods = null
    supported++
  }
  skipped += Object.keys(profile.settings ?? {}).filter(key => !PORTABLE_SETTINGS.has(key)).length
  return { preferences, usage, supported, skipped }
}
