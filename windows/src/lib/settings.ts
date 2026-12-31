import { useSettingsSaveStore } from "@/stores/settings-save-store";
import type { LocalModelName } from "@/stores/model-name-store";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { parseSpeedPeriod, type SpeedFocus, type SpeedPeriod } from "@/lib/generation-speed";
import { LazyStore } from "@tauri-apps/plugin-store";
import type { PluginMeta, ProbeTarget } from "@/lib/plugin-types";
import {
  SHARED_DEFAULT_ENABLED_PROVIDERS,
  SHARED_PROVIDER_ORDER_HEAD,
} from "@/lib/customization-client";
import {
  EMPTY_MODERN_LAYOUT, migrateCombinedAntigravityLayout, migrateModernPlacedToTrayLines, normalizeModernLayout,
  type ModernLayoutState,
} from "@/lib/modern-layout";
import { DEFAULT_MODERN_APPEARANCE, normalizeModernAppearance, type ModernAppearance } from "@/lib/modern-appearance";
import { migrateAntigravityLineLabel } from "@/lib/antigravity-label-migration";
import { migrateCursorLineLabel } from "@/lib/cursor-label-migration";
import { DEFAULT_TRAY_SNOOZE, normalizeTraySnooze, type TraySnoozePreferences } from "@/lib/tray-snooze-preferences";
import { normalizeSpendPeriods, type SpendPeriods } from "@/lib/spend-periods";
import type { SavedLayoutLibrary } from "@/lib/saved-layouts";
import {
  DEFAULT_APP_LOCALE,
  DEFAULT_DISPLAY_CURRENCY,
  SUPPORTED_DISPLAY_CURRENCIES,
  SUPPORTED_UI_LOCALES,
  type AppLocale,
  type DisplayCurrency,
  type DisplayCurrencyCode,
  type SupportedUiLocale,
} from "@/i18n/locale-meta";

// Refresh cooldown duration in milliseconds (5 minutes)
export const REFRESH_COOLDOWN_MS = 300_000;

// Spec: persist plugin order + disabled list; new plugins append, default disabled unless in DEFAULT_ENABLED_PLUGINS.
export type ProviderInstanceSettings = {
  baseProviderId: string;
  label: string;
};

export type PluginSettings = {
  order: string[];
  disabled: string[];
  trayLines?: Record<string, string[]>;
  providerInstances?: Record<string, ProviderInstanceSettings>;
  /** Display-only labels for base provider rows. Does not touch credentials. */
  providerLabels?: Record<string, string>;
  /** Original settings for the retired combined-history alias, retained without credentials. */
  antigravityLegacySettings?: Omit<PluginSettings, "antigravityLegacySettings">;
};

export type AutoUpdateIntervalMinutes = 5 | 15 | 30 | 60;

export type ThemeMode = "system" | "light" | "dark" | "glass";

export type DisplayMode = "used" | "left";

export type ResetTimerDisplayMode = "relative" | "absolute";

export type TimeFormatMode = "auto" | "12h" | "24h";

export type { AppLocale, DisplayCurrency, DisplayCurrencyCode, SupportedUiLocale };
export {
  DEFAULT_APP_LOCALE,
  DEFAULT_DISPLAY_CURRENCY,
  SUPPORTED_DISPLAY_CURRENCIES,
  SUPPORTED_UI_LOCALES,
  UI_LOCALE_LABELS,
} from "@/i18n/locale-meta";

export type MenubarIconStyle = "provider" | "logoBar" | "logoGrid" | "bars" | "donut";

export type UILayout = "classic" | "modern";

export type ModernDensity = "regular" | "compact";

export type GlobalShortcut = string | null;

export type UsageAlertThreshold = 10 | 20 | 30 | "custom";

export type UsageAlertSound =
  | "Basso"
  | "Ping"
  | "Funk"
  | "Frog"
  | "Tink"
  | "Pop"
  | "Bottle"
  | "Blow"
  | "Glass"
  | "Hero"
  | "Morse"
  | "Purr"
  | "Submarine"
  | "Sosumi";

const SETTINGS_STORE_PATH = "settings.json";
const SAVED_LAYOUTS_KEY = "savedLayouts.v1";
const PLUGIN_SETTINGS_KEY = "plugins";
const AUTO_UPDATE_SETTINGS_KEY = "autoUpdateInterval";
const THEME_MODE_KEY = "themeMode";
const DISPLAY_MODE_KEY = "displayMode";
const RESET_TIMER_DISPLAY_MODE_KEY = "resetTimerDisplayMode";
const TIME_FORMAT_MODE_KEY = "timeFormatMode";
const APP_LOCALE_KEY = "appLocale";
const DISPLAY_CURRENCY_KEY = "displayCurrency";
const MENUBAR_ICON_STYLE_KEY = "menubarIconStyle";
const PREFER_MENUBAR_WEEKLY_LIMIT_KEY = "preferMenubarWeeklyLimit";
const LEGACY_TRAY_ICON_STYLE_KEY = "trayIconStyle";
const LEGACY_TRAY_SHOW_PERCENTAGE_KEY = "trayShowPercentage";
const GLOBAL_SHORTCUT_KEY = "globalShortcut";
const START_ON_LOGIN_KEY = "startOnLogin";
const START_HIDDEN_KEY = "startHidden";
const HIDE_FROM_SCREEN_SHARE_KEY = "hideFromScreenShare";
const ALWAYS_UPDATE_KEY = "alwaysUpdate";
const LAST_AUTO_UPDATE_KEY = "lastAutoUpdateVersion";
// Read and cleared by the desktop shell at launch (`LAUNCH_HIDDEN_ONCE_STORE_KEY` in lib.rs).
const LAUNCH_HIDDEN_ONCE_KEY = "launchHiddenOnce";
export const USAGE_ALERT_ENABLED_KEY = "usageAlertEnabled";
export const USAGE_ALERT_THRESHOLD_KEY = "usageAlertThreshold";
export const USAGE_ALERT_CUSTOM_THRESHOLD_KEY = "usageAlertCustomThreshold";
export const USAGE_ALERT_SOUND_KEY = "usageAlertSound";
export const USAGE_PACE_ALERT_ENABLED_KEY = "usagePaceAlertEnabled";
export const USAGE_SPIKE_ALERT_ENABLED_KEY = "usageSpikeAlertEnabled";
export const USAGE_SPIKE_ALERT_THRESHOLD_PCT_KEY = "usageSpikeAlertThresholdPct";

const UI_SCALE_KEY = "uiScale";
const REDUCE_ANIMATIONS_KEY = "reduceAnimations";
const SHOW_TRAY_ICON_KEY = "showTrayIcon";
const SHOW_TRAY_INSIGHT_KEY = "showTrayInsight";
const SHOW_TOTAL_SPEND_KEY = "showTotalSpend";
const ALWAYS_SHOW_PACING_KEY = "alwaysShowPacing";
const TOTAL_SPEND_PERIODS_KEY = "totalSpendPeriods";
const SHOW_TURNED_OFF_USAGE_KEY = "showTurnedOffUsage";
const SHOW_PROVIDER_BREAKDOWN_KEY = "showProviderBreakdown";
const COST_FOCUSED_CARDS_KEY = "costFocusedCards";
const TRAY_SNOOZE_KEY = "traySnooze";
const TOTAL_SPEND_METRIC_KEY = "totalSpendMetric";
const TOKEN_SPEED_VIEW_KEY = "tokenSpeedView";
const TOKEN_SPEED_MODEL_LIMIT_KEY = "tokenSpeedModelLimit";
const SHOW_ACCOUNT_IDENTITY_KEY = "showAccountIdentity";
const PERSIST_USAGE_HISTORY_KEY = "persistUsageHistory";
const USAGE_HISTORY_RETENTION_DAYS_KEY = "usageHistoryRetentionDays";
const ONBOARDING_COMPLETE_V1_KEY = "onboardingCompleteV1";
/** App version recorded by earlier builds when the user finished onboarding. */
const DUAL_UI_ONBOARDING_VERSION_KEY = "dualUiOnboardingVersion";
const UI_LAYOUT_KEY = "uiLayout";
const MODERN_LAYOUT_KEY = "modernLayout";
const MODERN_DENSITY_KEY = "modernDensity";
const MODERN_APPEARANCE_KEY = "modernAppearance";

export const DEFAULT_AUTO_UPDATE_INTERVAL: AutoUpdateIntervalMinutes = 15;
export const DEFAULT_THEME_MODE: ThemeMode = "system";
export const DEFAULT_DISPLAY_MODE: DisplayMode = "left";
export const DEFAULT_RESET_TIMER_DISPLAY_MODE: ResetTimerDisplayMode = "relative";
export const DEFAULT_TIME_FORMAT_MODE: TimeFormatMode = "auto";
/** Default tray appearance for new installs and store reset (Plugin / provider style). */
export const DEFAULT_MENUBAR_ICON_STYLE: MenubarIconStyle = "provider";
export const DEFAULT_PREFER_MENUBAR_WEEKLY_LIMIT = false;
export const DEFAULT_GLOBAL_SHORTCUT: GlobalShortcut = null;
export const DEFAULT_START_ON_LOGIN = false;
/** Off keeps the current Windows/Linux behavior: the main window opens on launch. */
export const DEFAULT_START_HIDDEN = false;
export const DEFAULT_USAGE_ALERT_ENABLED = false;
export const DEFAULT_USAGE_ALERT_THRESHOLD: UsageAlertThreshold = 20;
export const DEFAULT_USAGE_ALERT_CUSTOM_THRESHOLD: number | null = null;
export const DEFAULT_USAGE_ALERT_SOUND: UsageAlertSound = "Basso";
export const DEFAULT_USAGE_PACE_ALERT_ENABLED = true;
export type UsageSpikeAlertThresholdPct = 25 | 50 | 100;
export const DEFAULT_USAGE_SPIKE_ALERT_ENABLED = false;
export const DEFAULT_USAGE_SPIKE_ALERT_THRESHOLD_PCT: UsageSpikeAlertThresholdPct = 50;

export type UIScale = "normal" | "small" | "compact";
export const DEFAULT_UI_SCALE: UIScale = "normal";
export const DEFAULT_REDUCE_ANIMATIONS = false;
const UI_SCALE_VALUES: UIScale[] = ["normal", "small", "compact"];
export const UI_SCALE_OPTIONS: { value: UIScale; label: string }[] = [
  { value: "normal", label: "Normal" },
  { value: "small", label: "Small" },
  { value: "compact", label: "Compact" },
];

export const UI_LAYOUT_OPTIONS: { value: UILayout; label: string }[] = [
  { value: "classic", label: "Classic" },
  { value: "modern", label: "Modern" },
];

export const MODERN_DENSITY_OPTIONS: { value: ModernDensity; label: string }[] = [
  { value: "regular", label: "Regular" },
  { value: "compact", label: "Compact" },
];

export const DEFAULT_SHOW_TRAY_ICON = true;
export const DEFAULT_SHOW_TRAY_INSIGHT = true;
export const DEFAULT_SHOW_TOTAL_SPEND = true;
export const DEFAULT_TOTAL_SPEND_METRIC = "tokens";
export type TokenSpeedView = { focus: SpeedFocus; period: SpeedPeriod };
export const DEFAULT_TOKEN_SPEED_VIEW: TokenSpeedView = { focus: "speed", period: "7 Days" };

export const TOKEN_SPEED_MODEL_LIMITS = [3, 4, 5, 10, 20] as const;
export type TokenSpeedModelLimit = (typeof TOKEN_SPEED_MODEL_LIMITS)[number];
export const DEFAULT_TOKEN_SPEED_MODEL_LIMIT: TokenSpeedModelLimit = 3;
/** Modern on Windows and Linux (WebKitGTK reports `X11;`, also under Wayland). */
export const DEFAULT_UI_LAYOUT: UILayout =
  typeof navigator !== "undefined" && /Windows NT|X11;/i.test(navigator.userAgent)
    ? "modern"
    : "classic";
export const DEFAULT_MODERN_DENSITY: ModernDensity = "regular";
export const DEFAULT_SHOW_ACCOUNT_IDENTITY = false;
/** `0` = keep forever (row cap still applies in SQLite). */
export const DEFAULT_USAGE_HISTORY_RETENTION_DAYS = 90;
export const USAGE_HISTORY_RETENTION_OPTIONS: { value: number; label: string }[] = [
  { value: 30, label: "30 days" },
  { value: 90, label: "90 days" },
  { value: 365, label: "1 year" },
  { value: 0, label: "Forever" },
];

const AUTO_UPDATE_INTERVALS: AutoUpdateIntervalMinutes[] = [5, 15, 30, 60];
const THEME_MODES: ThemeMode[] = ["system", "light", "dark", "glass"];
const DISPLAY_MODES: DisplayMode[] = ["used", "left"];
const RESET_TIMER_DISPLAY_MODES: ResetTimerDisplayMode[] = ["relative", "absolute"];
const TIME_FORMAT_MODES: TimeFormatMode[] = ["auto", "12h", "24h"];
const MENUBAR_ICON_STYLES: MenubarIconStyle[] = [
  "provider",
  "logoBar",
  "logoGrid",
  "donut",
  "bars",
];
const USAGE_ALERT_SOUNDS: UsageAlertSound[] = [
  "Basso",
  "Ping",
  "Funk",
  "Frog",
  "Tink",
  "Pop",
  "Bottle",
  "Blow",
  "Glass",
  "Hero",
  "Morse",
  "Purr",
  "Submarine",
  "Sosumi",
];

export const USAGE_ALERT_THRESHOLD_OPTIONS: { value: UsageAlertThreshold; label: string }[] = [
  { value: 10, label: "10%" },
  { value: 20, label: "20%" },
  { value: 30, label: "30%" },
  { value: "custom", label: "Custom" },
];

export const USAGE_ALERT_SOUND_OPTIONS: { value: UsageAlertSound; label: string }[] =
  USAGE_ALERT_SOUNDS.map((value) => ({ value, label: value }));

export const MENUBAR_ICON_STYLE_OPTIONS: { value: MenubarIconStyle; label: string }[] = [
  { value: "provider", label: "Logo + %" },
  { value: "logoBar", label: "Logo fill" },
  { value: "logoGrid", label: "All logos" },
  { value: "donut", label: "Pie chart" },
  { value: "bars", label: "Battery bars" },
];

export const AUTO_UPDATE_OPTIONS: { value: AutoUpdateIntervalMinutes; label: string }[] =
  AUTO_UPDATE_INTERVALS.map((value) => ({
    value,
    label: value === 60 ? "1 hour" : `${value} min`,
  }));

export const THEME_OPTIONS: { value: ThemeMode; label: string }[] =
  THEME_MODES.map((value) => ({
    value,
    label: value.charAt(0).toUpperCase() + value.slice(1),
  }));

export const DISPLAY_MODE_OPTIONS: { value: DisplayMode; label: string }[] = [
  { value: "left", label: "Left" },
  { value: "used", label: "Used" },
];

export const RESET_TIMER_DISPLAY_OPTIONS: { value: ResetTimerDisplayMode; label: string }[] = [
  { value: "relative", label: "Relative" },
  { value: "absolute", label: "Absolute" },
];

export const TIME_FORMAT_OPTIONS: { value: TimeFormatMode; label: string }[] = [
  { value: "auto", label: "Auto" },
  { value: "12h", label: "12-hour" },
  { value: "24h", label: "24-hour" },
];

const store = new LazyStore(SETTINGS_STORE_PATH, { defaults: {}, autoSave: false });

// QuotaBar's owner-selected defaults (shared with macOS via customization_catalog.json).
const DEFAULT_ENABLED_PLUGINS = new Set(SHARED_DEFAULT_ENABLED_PROVIDERS);

export { DEFAULT_ENABLED_PLUGINS };

export const DEFAULT_PLUGIN_SETTINGS: PluginSettings = {
  // QuotaBar ordering: established providers first, alphabetical tail appends below.
  order: [...SHARED_PROVIDER_ORDER_HEAD],
  disabled: [],
  trayLines: {},
  providerInstances: {},
  providerLabels: {},
};

export async function loadPluginSettings(): Promise<PluginSettings> {
  const stored = await store.get<PluginSettings>(PLUGIN_SETTINGS_KEY);
  const settings: PluginSettings = stored ? {
    order: Array.isArray(stored.order) ? stored.order : [],
    disabled: Array.isArray(stored.disabled) ? stored.disabled : [],
    trayLines: stored.trayLines && typeof stored.trayLines === "object" ? stored.trayLines : {},
    providerInstances:
      stored.providerInstances && typeof stored.providerInstances === "object"
        ? stored.providerInstances
        : {},
    providerLabels:
      stored.providerLabels && typeof stored.providerLabels === "object"
        ? stored.providerLabels
        : {},
    ...(stored.antigravityLegacySettings ? { antigravityLegacySettings: stored.antigravityLegacySettings } : {}),
  } : { ...DEFAULT_PLUGIN_SETTINGS };
  try {
    return await migrateLegacyModernPlacement(settings);
  } catch (error) {
    console.error("Failed to migrate Modern dashboard placement:", error);
    // Keep the legacy selection visible during a transient save failure. Any
    // subsequent plugin settings write consumes the marker in the same save.
    // Never reconstruct placement from legacy IDs after the UI can edit it.
    const layout = await readModernLayout();
    return layout.initialized ? migrateModernPlacedToTrayLines(settings, layout.placedMetricIds) : settings;
  }
}

let pendingSettingsWrite = Promise.resolve();
const DELETE_SETTING = Symbol("delete setting");
type SettingChange = readonly [key: string, value: unknown];

function saveSettings(changes: readonly SettingChange[] | (() => Promise<readonly SettingChange[]>)): Promise<void> {
  const operation = pendingSettingsWrite.then(async () => {
    const entries = typeof changes === "function" ? await changes() : changes;
    if (entries.length === 0) return;
    if (isTauri()) {
      // Native tray/timer settings writes use the same lock as this command.
      await invoke("save_settings_changes", {
        changes: entries.map(([key, value]) => value === DELETE_SETTING
          ? { operation: "delete", key }
          : { operation: "set", key, value }),
      });
      return;
    }
    const previous = new Map<string, unknown>();
    try {
      for (const [key, value] of entries) {
        if (!previous.has(key)) previous.set(key, await store.get<unknown>(key));
        if (value === DELETE_SETTING) await deleteStoreKey(key);
        else await store.set(key, value);
      }
      await store.save();
    } catch (failure) {
      // The next JS settings write must not flush this rejected mutation.
      // Restoring memory and attempting to save are best effort if IPC/disk fails.
      for (const [key, value] of previous) {
        try {
          if (value === undefined) await deleteStoreKey(key);
          else await store.set(key, value);
        } catch (rollbackError) {
          console.error("Failed to restore setting:", key, rollbackError);
        }
      }
      try { await store.save(); } catch { /* Keep the original failure. */ }
      throw failure;
    }
  });
  // Most callers only log a rejection, so the panel reports it from here.
  pendingSettingsWrite = operation.then(
    () => useSettingsSaveStore.getState().setFailed(false),
    () => useSettingsSaveStore.getState().setFailed(true),
  );
  return operation;
}

function saveSettingWithRollback<T>(key: string, value: T): Promise<void> {
  return saveSettings([[key, value]]);
}

export function savePluginSettings(settings: PluginSettings): Promise<void> {
  return saveSettings(async () => {
    const layout = await readModernLayout();
    const changes: SettingChange[] = [[PLUGIN_SETTINGS_KEY, settings]];
    // Layout placement has already been projected at startup; after that,
    // the current plugin settings (including an intentional empty selection)
    // are authoritative. Save them and consume the legacy marker together.
    if (layout.initialized && layout.placedMetricIds.length > 0) {
      changes.push([MODERN_LAYOUT_KEY, { ...layout, placedMetricIds: [] }]);
    }
    return changes;
  });
}

export type ProfilePreferences = {
  themeMode: ThemeMode;
  modernDensity: ModernDensity;
  modernAppearance: ModernAppearance;
  displayMode: DisplayMode;
  resetTimerDisplayMode: ResetTimerDisplayMode;
  timeFormatMode: TimeFormatMode;
  reduceAnimations: boolean;
  showTotalSpend: boolean;
  totalSpendMetric: string;
};

export type ProfileUsagePreferences = {
  alwaysShowPacing: boolean;
  showTurnedOffUsage: boolean;
  showProviderBreakdown: boolean;
  spendPeriods: SpendPeriods | null;
};

export function saveProfileSettings(
  preferences: Partial<ProfilePreferences>,
  usage: Partial<ProfileUsagePreferences>,
  plugins?: PluginSettings,
  layout?: ModernLayoutState,
  savedLayouts?: SavedLayoutLibrary,
): Promise<void> {
  const entries: SettingChange[] = [
    [THEME_MODE_KEY, preferences.themeMode],
    [MODERN_DENSITY_KEY, preferences.modernDensity],
    [MODERN_APPEARANCE_KEY, preferences.modernAppearance],
    [DISPLAY_MODE_KEY, preferences.displayMode],
    [RESET_TIMER_DISPLAY_MODE_KEY, preferences.resetTimerDisplayMode],
    [TIME_FORMAT_MODE_KEY, preferences.timeFormatMode],
    [REDUCE_ANIMATIONS_KEY, preferences.reduceAnimations],
    [SHOW_TOTAL_SPEND_KEY, preferences.showTotalSpend],
    [TOTAL_SPEND_METRIC_KEY, preferences.totalSpendMetric],
    [ALWAYS_SHOW_PACING_KEY, usage.alwaysShowPacing],
    [SHOW_TURNED_OFF_USAGE_KEY, usage.showTurnedOffUsage],
    [SHOW_PROVIDER_BREAKDOWN_KEY, usage.showProviderBreakdown],
    [TOTAL_SPEND_PERIODS_KEY, usage.spendPeriods],
    [PLUGIN_SETTINGS_KEY, plugins],
    [MODERN_LAYOUT_KEY, layout],
    [SAVED_LAYOUTS_KEY, savedLayouts],
  ];
  return saveSettings(entries.filter(([, value]) => value !== undefined));
}

export function loadSavedLayouts(): Promise<unknown> {
  return store.get<unknown>(SAVED_LAYOUTS_KEY);
}

export function saveSavedLayouts(value: SavedLayoutLibrary): Promise<void> {
  return saveSettingWithRollback(SAVED_LAYOUTS_KEY, value);
}

// TODO(remove after 2026-09-01): One-time Windsurf -> Devin settings migration.
export function migrateWindsurfToDevin(settings: PluginSettings): PluginSettings {
  const hasDevin = settings.order.includes("devin");
  const hasWindsurf = settings.order.includes("windsurf");
  const windsurfWasDisabled = settings.disabled.includes("windsurf");
  const order = Array.from(
    new Set(settings.order.map((id) => (id === "windsurf" ? "devin" : id)))
  );
  let disabled = settings.disabled.filter((id) => id !== "windsurf");

  if (hasWindsurf && !windsurfWasDisabled) {
    disabled = disabled.filter((id) => id !== "devin");
  }

  if (!hasDevin && windsurfWasDisabled && !disabled.includes("devin")) {
    disabled.push("devin");
  }

  return {
    ...settings,
    order,
    disabled: Array.from(new Set(disabled)),
  };
}

function isAutoUpdateInterval(value: unknown): value is AutoUpdateIntervalMinutes {
  return (
    typeof value === "number" &&
    AUTO_UPDATE_INTERVALS.includes(value as AutoUpdateIntervalMinutes)
  );
}

export async function loadAutoUpdateInterval(): Promise<AutoUpdateIntervalMinutes> {
  const stored = await store.get<unknown>(AUTO_UPDATE_SETTINGS_KEY);
  if (isAutoUpdateInterval(stored)) return stored;
  return DEFAULT_AUTO_UPDATE_INTERVAL;
}

export async function saveAutoUpdateInterval(
  interval: AutoUpdateIntervalMinutes
): Promise<void> {
  await saveSettingWithRollback(AUTO_UPDATE_SETTINGS_KEY, interval);
}

function isRetiredAntigravityId(id: string, plugins: PluginMeta[]): boolean {
  const combinedActive =
    plugins.some((p) => p.id === "antigravity") &&
    !plugins.some((p) => p.id === "antigravity-cli");
  if (!combinedActive) return false;
  return (
    id === "antigravity-cli" ||
    id.startsWith("antigravity-cli:") ||
    id.startsWith("antigravity:")
  );
}

// One-time combination of the two machine-history cards. Keep the original settings
// so conflicting visibility or label preferences are recoverable rather than discarded.
export function migrateAntigravitySettings(settings: PluginSettings, plugins: PluginMeta[]): PluginSettings {
  if (!plugins.some(p => p.id === "antigravity") || plugins.some(p => p.id === "antigravity-cli")) return settings
  if (settings.antigravityLegacySettings) return settings
  const legacy = "antigravity-cli"
  const canonical = "antigravity"
  const isExtra = (id: string) => id.startsWith(`${legacy}:`) || id.startsWith(`${canonical}:`)
  const isLegacy = (id: string) => id === legacy || isExtra(id)
  const hadLegacy = [...settings.order, ...settings.disabled, ...Object.keys(settings.trayLines ?? {}),
      ...Object.keys(settings.providerLabels ?? {}), ...Object.keys(settings.providerInstances ?? {})].some(isLegacy)
    || Object.entries(settings.providerInstances ?? {}).some(([id,p]) => p?.baseProviderId === legacy || (p?.baseProviderId === canonical && id !== canonical))
  if (!hadLegacy) return settings
  const enabled = [canonical, legacy].some(id => settings.order.includes(id) && !settings.disabled.includes(id))
  const preferLegacy = enabled && settings.order.includes(legacy) && !settings.disabled.includes(legacy)
    && (!settings.order.includes(canonical) || settings.disabled.includes(canonical))
  const order = [...new Set(settings.order
    .filter(id => !isExtra(id) && (!preferLegacy || id !== canonical))
    .map(id => id === legacy ? canonical : id))]
  if (!order.includes(canonical)) order.push(canonical)
  const disabled = settings.disabled.filter(id => !isLegacy(id) && id !== canonical)
  if (!enabled) disabled.push(canonical)
  const trayLines = { ...(settings.trayLines ?? {}) }
  // If only the CLI was enabled, preserve its tray choice. If both were enabled,
  // the app's explicit choice is authoritative, with CLI as fallback.
  if (preferLegacy) {
    if (trayLines[legacy]) trayLines[canonical] = trayLines[legacy]
    else delete trayLines[canonical]
  } else if (!trayLines[canonical] && trayLines[legacy]) trayLines[canonical] = trayLines[legacy]
  delete trayLines[legacy]
  for (const key of Object.keys(trayLines)) {
    if (isExtra(key)) delete trayLines[key]
  }
  const providerLabels = { ...(settings.providerLabels ?? {}) }
  if ((preferLegacy || !providerLabels[canonical]) && providerLabels[legacy]) providerLabels[canonical] = providerLabels[legacy]
  delete providerLabels[legacy]
  for (const key of Object.keys(providerLabels)) {
    if (isExtra(key)) delete providerLabels[key]
  }
  const providerInstances: Record<string, ProviderInstanceSettings> = {}
  for (const [id, instance] of Object.entries(settings.providerInstances ?? {})) {
    if (isLegacy(id) || instance?.baseProviderId === legacy || (instance?.baseProviderId === canonical && id !== canonical)) continue
    providerInstances[id] = instance
  }
  return { ...settings, order, disabled, trayLines, providerLabels, providerInstances, antigravityLegacySettings: settings }
}

export function normalizePluginSettings(
  settings: PluginSettings,
  plugins: PluginMeta[]
): PluginSettings {
  settings = migrateAntigravitySettings(settings, plugins);
  const knownBaseIds = plugins.map((plugin) => plugin.id);
  const knownBaseSet = new Set(knownBaseIds);

  // Preserve dormant provider instances for temporarily absent base plugins instead of pruning
  // them destructively. Only drop structurally invalid entries or retired antigravity extras.
  const providerInstances: Record<string, ProviderInstanceSettings> = {};
  for (const [instanceId, instance] of Object.entries(settings.providerInstances ?? {})) {
    const id = instanceId.trim();
    const baseProviderId = instance?.baseProviderId?.trim();
    if (!id || !baseProviderId) continue;
    if (isRetiredAntigravityId(id, plugins) || isRetiredAntigravityId(baseProviderId, plugins)) continue;
    if (baseProviderId === "antigravity" && id !== baseProviderId && !knownBaseSet.has("antigravity-cli")) continue;
    if (knownBaseSet.has(id) && id !== baseProviderId) continue;
    const label = instance.label?.trim() || defaultProviderInstanceLabel(baseProviderId, id);
    providerInstances[id] = { baseProviderId, label };
  }

  // Keep every existing non-empty ID in `order` (including dormant providers/instances) at its
  // exact relative position so transient plugin/build gaps never lose provider order or settings.
  const order: string[] = [];
  const seen = new Set<string>();
  for (const rawId of settings.order) {
    const id = typeof rawId === "string" ? rawId.trim() : "";
    if (!id || seen.has(id)) continue;
    if (isRetiredAntigravityId(id, plugins)) continue;
    seen.add(id);
    order.push(id);
  }
  const newlyAdded: string[] = [];
  for (const id of knownBaseIds) {
    if (!seen.has(id)) {
      seen.add(id);
      order.push(id);
      newlyAdded.push(id);
    }
  }
  for (const id of Object.keys(providerInstances).sort()) {
    if (!seen.has(id)) {
      seen.add(id);
      order.push(id);
      newlyAdded.push(id);
    }
  }

  const disabledSet = new Set<string>();
  const disabled: string[] = [];
  for (const rawId of settings.disabled) {
    const id = typeof rawId === "string" ? rawId.trim() : "";
    if (!id || disabledSet.has(id)) continue;
    if (isRetiredAntigravityId(id, plugins)) continue;
    disabledSet.add(id);
    disabled.push(id);
  }
  for (const id of newlyAdded) {
    const baseProviderId = getBaseProviderId(id, { ...settings, providerInstances });
    if (!DEFAULT_ENABLED_PLUGINS.has(baseProviderId) && !disabledSet.has(id)) {
      disabledSet.add(id);
      disabled.push(id);
    }
  }
  const trayLines = { ...(settings.trayLines ?? {}) };
  for (const key in trayLines) {
    if (isRetiredAntigravityId(key, plugins)) {
      delete trayLines[key];
      continue;
    }
    const lines = trayLines[key];
    if (!Array.isArray(lines)) {
      delete trayLines[key];
      continue;
    }
    // Fix corrupted state: ['__NONE__', 'Credits'] kept trayLines[0] === '__NONE__' and broke Settings UI
    const real = lines.filter((l) => l !== "__NONE__");
    if (real.length > 0) {
      trayLines[key] = real;
    } else if (lines.includes("__NONE__")) {
      trayLines[key] = ["__NONE__"];
    }
    const normalizedLines = trayLines[key];
    if (
      Array.isArray(normalizedLines) &&
      normalizedLines[0] !== "__NONE__"
    ) {
      trayLines[key] = [
        ...new Set(
          normalizedLines.map((l) =>
            l === "All usage" || l === "Total usage" ? "Total usage" : l
          )
        ),
      ];
    }
    // Migrate old Antigravity/Cursor line labels to new overview equivalents
    const migratedLines = trayLines[key];
    if (Array.isArray(migratedLines) && migratedLines[0] !== "__NONE__") {
      trayLines[key] = [
        ...new Set(
          migratedLines.map((l) =>
            migrateCursorLineLabel(key, migrateAntigravityLineLabel(key, l)),
          )
        ),
      ];
    }
  }

  const providerLabels = normalizeProviderLabels(settings.providerLabels, providerInstances, plugins);

  return { order, disabled, trayLines, providerInstances, providerLabels,
    ...(settings.antigravityLegacySettings ? { antigravityLegacySettings: settings.antigravityLegacySettings } : {}),
  };
}

function normalizeProviderLabels(
  raw: Record<string, string> | undefined,
  providerInstances: Record<string, ProviderInstanceSettings>,
  plugins: PluginMeta[],
): Record<string, string> {
  const providerLabels: Record<string, string> = {};
  for (const [instanceId, value] of Object.entries(raw ?? {})) {
    const id = instanceId.trim();
    const label = typeof value === "string" ? value.trim() : "";
    // Extra account instances store their labels in `providerInstances`; keep `providerLabels`
    // scoped to base provider IDs (including dormant base providers).
    if (!id || !label || id.includes(":") || Object.prototype.hasOwnProperty.call(providerInstances, id)) continue;
    if (isRetiredAntigravityId(id, plugins)) continue;
    providerLabels[id] = label;
  }
  return providerLabels;
}

/**
 * Base plugin ids present in `plugins` but missing from stored `order`
 * (e.g. newly bundled after an app update). Used for #838-style notify-once UX.
 */
export function listNewlyBundledPluginIds(
  storedOrder: string[],
  plugins: PluginMeta[],
): string[] {
  const seen = new Set(storedOrder.map((id) => id.trim()).filter(Boolean));
  if (seen.has("antigravity-cli") && !plugins.some(p => p.id === "antigravity-cli")) seen.add("antigravity");
  return plugins.map((p) => p.id).filter((id) => id && !seen.has(id));
}

export function arePluginSettingsEqual(
  a: PluginSettings,
  b: PluginSettings
): boolean {
  if (Boolean(a.antigravityLegacySettings) !== Boolean(b.antigravityLegacySettings)) return false;
  if (a.order.length !== b.order.length) return false;
  if (a.disabled.length !== b.disabled.length) return false;
  for (let i = 0; i < a.order.length; i += 1) {
    if (a.order[i] !== b.order[i]) return false;
  }
  for (let i = 0; i < a.disabled.length; i += 1) {
    if (a.disabled[i] !== b.disabled[i]) return false;
  }

  const aLines = a.trayLines || {};
  const bLines = b.trayLines || {};
  const aKeys = Object.keys(aLines);
  const bKeys = Object.keys(bLines);
  if (aKeys.length !== bKeys.length) return false;

  for (const key of aKeys) {
    if (!Object.prototype.hasOwnProperty.call(bLines, key)) return false;
    const aArr = aLines[key] || [];
    const bArr = bLines[key] || [];
    if (aArr.length !== bArr.length) return false;
    for (let i = 0; i < aArr.length; i += 1) {
      if (aArr[i] !== bArr[i]) return false;
    }
  }

  const aInstances = a.providerInstances || {};
  const bInstances = b.providerInstances || {};
  const aInstanceKeys = Object.keys(aInstances).sort();
  const bInstanceKeys = Object.keys(bInstances).sort();
  if (aInstanceKeys.length !== bInstanceKeys.length) return false;
  for (let i = 0; i < aInstanceKeys.length; i += 1) {
    if (aInstanceKeys[i] !== bInstanceKeys[i]) return false;
    const key = aInstanceKeys[i];
    if (aInstances[key]?.baseProviderId !== bInstances[key]?.baseProviderId) return false;
    if (aInstances[key]?.label !== bInstances[key]?.label) return false;
  }

  const aLabels = a.providerLabels || {};
  const bLabels = b.providerLabels || {};
  const aLabelKeys = Object.keys(aLabels).sort();
  const bLabelKeys = Object.keys(bLabels).sort();
  if (aLabelKeys.length !== bLabelKeys.length) return false;
  for (let i = 0; i < aLabelKeys.length; i += 1) {
    if (aLabelKeys[i] !== bLabelKeys[i]) return false;
    if (aLabels[aLabelKeys[i]] !== bLabels[bLabelKeys[i]]) return false;
  }

  return true;
}

function isThemeMode(value: unknown): value is ThemeMode {
  return typeof value === "string" && THEME_MODES.includes(value as ThemeMode);
}

export async function loadThemeMode(): Promise<ThemeMode> {
  const stored = await store.get<unknown>(THEME_MODE_KEY);
  if (isThemeMode(stored)) return stored;
  return DEFAULT_THEME_MODE;
}

export async function saveThemeMode(mode: ThemeMode): Promise<void> {
  await saveSettingWithRollback(THEME_MODE_KEY, mode);
}

function isDisplayMode(value: unknown): value is DisplayMode {
  return typeof value === "string" && DISPLAY_MODES.includes(value as DisplayMode);
}

export async function loadDisplayMode(): Promise<DisplayMode> {
  const stored = await store.get<unknown>(DISPLAY_MODE_KEY);
  if (isDisplayMode(stored)) return stored;
  return DEFAULT_DISPLAY_MODE;
}

export async function saveDisplayMode(mode: DisplayMode): Promise<void> {
  await saveSettingWithRollback(DISPLAY_MODE_KEY, mode);
}

function isResetTimerDisplayMode(value: unknown): value is ResetTimerDisplayMode {
  return (
    typeof value === "string" &&
    RESET_TIMER_DISPLAY_MODES.includes(value as ResetTimerDisplayMode)
  );
}

export async function loadResetTimerDisplayMode(): Promise<ResetTimerDisplayMode> {
  const stored = await store.get<unknown>(RESET_TIMER_DISPLAY_MODE_KEY);
  if (isResetTimerDisplayMode(stored)) return stored;
  return DEFAULT_RESET_TIMER_DISPLAY_MODE;
}

export async function saveResetTimerDisplayMode(mode: ResetTimerDisplayMode): Promise<void> {
  await saveSettingWithRollback(RESET_TIMER_DISPLAY_MODE_KEY, mode);
}

function isTimeFormatMode(value: unknown): value is TimeFormatMode {
  return (
    typeof value === "string" &&
    TIME_FORMAT_MODES.includes(value as TimeFormatMode)
  );
}

export async function loadTimeFormatMode(): Promise<TimeFormatMode> {
  const stored = await store.get<unknown>(TIME_FORMAT_MODE_KEY);
  if (isTimeFormatMode(stored)) return stored;
  return DEFAULT_TIME_FORMAT_MODE;
}

export async function saveTimeFormatMode(mode: TimeFormatMode): Promise<void> {
  await saveSettingWithRollback(TIME_FORMAT_MODE_KEY, mode);
}

function isAppLocale(value: unknown): value is AppLocale {
  return value === "auto" || (typeof value === "string" && SUPPORTED_UI_LOCALES.includes(value as SupportedUiLocale));
}

export async function loadAppLocale(): Promise<AppLocale> {
  const stored = await store.get<unknown>(APP_LOCALE_KEY);
  if (isAppLocale(stored)) return stored;
  return DEFAULT_APP_LOCALE;
}

export async function saveAppLocale(locale: AppLocale): Promise<void> {
  await saveSettingWithRollback(APP_LOCALE_KEY, locale);
}

function isDisplayCurrency(value: unknown): value is DisplayCurrency {
  return (
    value === "auto" ||
    (typeof value === "string" && SUPPORTED_DISPLAY_CURRENCIES.includes(value as DisplayCurrencyCode))
  );
}

export async function loadDisplayCurrency(): Promise<DisplayCurrency> {
  const stored = await store.get<unknown>(DISPLAY_CURRENCY_KEY);
  if (isDisplayCurrency(stored)) return stored;
  return DEFAULT_DISPLAY_CURRENCY;
}

export async function saveDisplayCurrency(currency: DisplayCurrency): Promise<void> {
  await saveSettingWithRollback(DISPLAY_CURRENCY_KEY, currency);
}

function isMenubarIconStyle(value: unknown): value is MenubarIconStyle {
  return (
    typeof value === "string" &&
    MENUBAR_ICON_STYLES.includes(value as MenubarIconStyle)
  );
}

export async function loadMenubarIconStyle(): Promise<MenubarIconStyle> {
  const stored = await store.get<unknown>(MENUBAR_ICON_STYLE_KEY);
  if (isMenubarIconStyle(stored)) return stored;
  return DEFAULT_MENUBAR_ICON_STYLE;
}

export async function saveMenubarIconStyle(style: MenubarIconStyle): Promise<void> {
  await saveSettingWithRollback(MENUBAR_ICON_STYLE_KEY, style);
}

export async function loadPreferMenubarWeeklyLimit(): Promise<boolean> {
  const stored = await store.get<unknown>(PREFER_MENUBAR_WEEKLY_LIMIT_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_PREFER_MENUBAR_WEEKLY_LIMIT;
}

export async function savePreferMenubarWeeklyLimit(value: boolean): Promise<void> {
  await saveSettingWithRollback(PREFER_MENUBAR_WEEKLY_LIMIT_KEY, value);
}

type LegacyStoreWithDelete = {
  delete?: (key: string) => Promise<void>;
};

async function deleteStoreKey(key: string): Promise<void> {
  const maybeDelete = (store as unknown as LegacyStoreWithDelete).delete;
  if (typeof maybeDelete === "function") {
    await maybeDelete.call(store, key);
    return;
  }
  // Fallback for store implementations without delete support.
  await store.set(key, null);
}

export async function migrateLegacyTraySettings(): Promise<void> {
  await saveSettings(async () => {
    const [legacyTrayStyle, legacyShowPercentage, currentMenubarStyle] = await Promise.all([
      store.get<unknown>(LEGACY_TRAY_ICON_STYLE_KEY),
      store.get<unknown>(LEGACY_TRAY_SHOW_PERCENTAGE_KEY),
      store.get<unknown>(MENUBAR_ICON_STYLE_KEY),
    ]);
    const changes: SettingChange[] = [];
    if (currentMenubarStyle == null) {
      if (legacyTrayStyle === "bars") changes.push([MENUBAR_ICON_STYLE_KEY, "bars"]);
      else if (legacyTrayStyle === "circle") changes.push([MENUBAR_ICON_STYLE_KEY, "donut"]);
    }
    if (legacyTrayStyle != null) changes.push([LEGACY_TRAY_ICON_STYLE_KEY, DELETE_SETTING]);
    if (legacyShowPercentage != null) changes.push([LEGACY_TRAY_SHOW_PERCENTAGE_KEY, DELETE_SETTING]);
    return changes;
  });
}

export function getEnabledPluginIds(
  settings: PluginSettings,
  pluginsMeta?: readonly Pick<PluginMeta, "id">[],
): string[] {
  const disabledSet = new Set(settings.disabled);
  const enabled = settings.order.filter((id) => !disabledSet.has(id));
  if (!pluginsMeta || pluginsMeta.length === 0) return enabled;
  const knownBaseIds = new Set(pluginsMeta.map((plugin) => plugin.id));
  return enabled.filter((id) => knownBaseIds.has(getBaseProviderId(id, settings)));
}

export function getBaseProviderId(instanceId: string, settings: PluginSettings | null): string {
  return settings?.providerInstances?.[instanceId]?.baseProviderId ?? instanceId;
}

export function getProviderInstanceLabel(instanceId: string, settings: PluginSettings | null): string | null {
  return settings?.providerInstances?.[instanceId]?.label ?? null;
}

/** Label shown on cards and lists. Base rows use providerLabels; extra accounts use their instance label. */
export function getProviderDisplayLabel(instanceId: string, settings: PluginSettings | null): string | null {
  const baseProviderId = getBaseProviderId(instanceId, settings);
  if (instanceId === baseProviderId) {
    const label = settings?.providerLabels?.[instanceId]?.trim();
    return label || null;
  }
  return getProviderInstanceLabel(instanceId, settings);
}

export function getProviderDisplayName(
  instanceId: string,
  settings: PluginSettings | null,
  plugins: PluginMeta[]
): string {
  const baseProviderId = getBaseProviderId(instanceId, settings);
  const baseName = plugins.find((plugin) => plugin.id === baseProviderId)?.name ?? baseProviderId;
  const label = getProviderDisplayLabel(instanceId, settings);
  if (!label) return baseName;
  return `${baseName} (${label})`;
}

export function getProviderInstanceMeta(
  instanceId: string,
  settings: PluginSettings | null,
  plugins: PluginMeta[]
): PluginMeta | null {
  const baseProviderId = getBaseProviderId(instanceId, settings);
  const base = plugins.find((plugin) => plugin.id === baseProviderId);
  if (!base) return null;
  const label = getProviderDisplayLabel(instanceId, settings) ?? undefined;
  return {
    ...base,
    id: instanceId,
    baseProviderId,
    instanceLabel: label,
    name: label ? `${base.name} (${label})` : base.name,
  };
}

export function getProbeTargets(
  instanceIds: string[] | undefined,
  settings: PluginSettings | null
): ProbeTarget[] | undefined {
  if (!settings) return undefined;
  const ids = instanceIds ?? getEnabledPluginIds(settings);
  return ids.map((instanceId) => {
    const baseProviderId = getBaseProviderId(instanceId, settings);
    const label = getProviderInstanceLabel(instanceId, settings) ?? undefined;
    return { instanceId, baseProviderId, label };
  });
}

export function buildProviderInstanceId(baseProviderId: string, label: string): string {
  const slug = label
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  const suffix = slug || `account-${Date.now().toString(36)}`;
  return `${baseProviderId}:${suffix}`;
}

const RETIRED_PROVIDER_INSTANCES_KEY = "retiredProviderInstanceIds";

/** Ids of removed accounts. Their saved history and layout must never pass to a new account. */
export async function loadRetiredProviderInstanceIds(): Promise<string[]> {
  const stored = await store.get<unknown>(RETIRED_PROVIDER_INSTANCES_KEY);
  return Array.isArray(stored) ? stored.filter((id): id is string => typeof id === "string") : [];
}

export async function retireProviderInstanceId(id: string): Promise<void> {
  await saveSettings(async () => {
    const retired = await loadRetiredProviderInstanceIds();
    if (retired.includes(id)) return [];
    return [[RETIRED_PROVIDER_INSTANCES_KEY, [...retired, id]]];
  });
}

function defaultProviderInstanceLabel(baseProviderId: string, instanceId: string): string {
  if (instanceId === baseProviderId) return "";
  const suffix = instanceId.startsWith(`${baseProviderId}:`)
    ? instanceId.slice(baseProviderId.length + 1)
    : instanceId;
  return suffix || "Account";
}

export function insertProviderInstanceInOrder(
  order: string[],
  instanceId: string,
  baseProviderId: string,
  settings: PluginSettings | null,
): string[] {
  if (order.includes(instanceId)) return order
  const baseIndex = order.indexOf(baseProviderId)
  if (baseIndex === -1) return [...order, instanceId]

  let insertAt = baseIndex + 1
  while (insertAt < order.length) {
    const candidate = order[insertAt]
    if (getBaseProviderId(candidate, settings) === baseProviderId) {
      insertAt += 1
      continue
    }
    break
  }

  const next = [...order]
  next.splice(insertAt, 0, instanceId)
  return next
}

export type StoredProviderAccountSummary = {
  instanceId: string
  baseProviderId: string
  label: string
}

/** Reconcile plugin settings with persisted provider_accounts.json on startup. */
export function mergeStoredProviderAccounts(
  settings: PluginSettings,
  accounts: StoredProviderAccountSummary[],
  plugins: PluginMeta[],
): PluginSettings {
  if (accounts.length === 0) return settings

  let order = [...settings.order]
  const providerInstances = { ...(settings.providerInstances ?? {}) }
  let changed = false

  for (const account of accounts) {
    const instanceId = account.instanceId?.trim()
    const baseProviderId = account.baseProviderId?.trim()
    const label = account.label?.trim()
    if (!instanceId || !baseProviderId || !label) continue
    if (isRetiredAntigravityId(instanceId, plugins) || isRetiredAntigravityId(baseProviderId, plugins)) continue

    const existing = providerInstances[instanceId]
    if (
      !existing ||
      existing.baseProviderId !== baseProviderId ||
      existing.label !== label
    ) {
      providerInstances[instanceId] = { baseProviderId, label }
      changed = true
    }
    if (!order.includes(instanceId)) {
      order = insertProviderInstanceInOrder(order, instanceId, baseProviderId, {
        ...settings,
        order,
        providerInstances,
      })
      changed = true
    }
  }

  if (!changed) return settings
  return normalizePluginSettings({ ...settings, order, providerInstances }, plugins)
}

function isGlobalShortcut(value: unknown): value is GlobalShortcut {
  if (value === null) return true;
  return typeof value === "string";
}

export async function loadGlobalShortcut(): Promise<GlobalShortcut> {
  const stored = await store.get<unknown>(GLOBAL_SHORTCUT_KEY);
  if (isGlobalShortcut(stored)) return stored;
  return DEFAULT_GLOBAL_SHORTCUT;
}

export function saveGlobalShortcut(shortcut: GlobalShortcut): Promise<void> {
  return saveSettingWithRollback(GLOBAL_SHORTCUT_KEY, shortcut);
}

export async function loadStartOnLogin(): Promise<boolean> {
  const stored = await store.get<unknown>(START_ON_LOGIN_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_START_ON_LOGIN;
}

export async function saveStartOnLogin(value: boolean): Promise<void> {
  await saveSettingWithRollback(START_ON_LOGIN_KEY, value);
}

export async function loadStartHidden(): Promise<boolean> {
  const stored = await store.get<unknown>(START_HIDDEN_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_START_HIDDEN;
}

export async function saveStartHidden(value: boolean): Promise<void> {
  await saveSettingWithRollback(START_HIDDEN_KEY, value);
}

export async function loadAlwaysUpdate(): Promise<boolean> {
  return (await store.get<unknown>(ALWAYS_UPDATE_KEY)) === true;
}

export async function saveAlwaysUpdate(value: boolean): Promise<void> {
  await saveSettingWithRollback(ALWAYS_UPDATE_KEY, value);
}

/**
 * Records an automatic install before it starts. Returns false when this version was already tried:
 * being offered it again means the install did not take, and repeating it would restart forever.
 */
export async function claimAutoUpdate(version: string): Promise<boolean> {
  let claimed = false;
  // Check and record inside the same queue as toggle changes and other claims.
  await saveSettings(async () => {
    if (!(await loadAlwaysUpdate()) || (await store.get<unknown>(LAST_AUTO_UPDATE_KEY)) === version) return [];
    claimed = true;
    return [
      [LAST_AUTO_UPDATE_KEY, version],
      [LAUNCH_HIDDEN_ONCE_KEY, version],
    ];
  });
  return claimed;
}

/** A cancelled attempt may be retried. A failed installer must not cause a restart loop. */
export async function releaseAutoUpdate(version: string, attempted: boolean): Promise<void> {
  await saveSettings(async () => {
    if ((await store.get<unknown>(LAUNCH_HIDDEN_ONCE_KEY)) !== version) return [];
    const changes: SettingChange[] = [[LAUNCH_HIDDEN_ONCE_KEY, DELETE_SETTING]];
    if (!attempted && (await store.get<unknown>(LAST_AUTO_UPDATE_KEY)) === version) {
      changes.push([LAST_AUTO_UPDATE_KEY, DELETE_SETTING]);
    }
    return changes;
  });
}

export async function loadHideFromScreenShare(): Promise<boolean> {
  return (await store.get<unknown>(HIDE_FROM_SCREEN_SHARE_KEY)) === true;
}

export async function saveHideFromScreenShare(value: boolean): Promise<void> {
  await saveSettingWithRollback(HIDE_FROM_SCREEN_SHARE_KEY, value);
}

export function isUsageAlertThreshold(value: unknown): value is UsageAlertThreshold {
  return value === "custom" || (typeof value === "number" && [10, 20, 30].includes(value));
}

function isUsageAlertSound(value: unknown): value is UsageAlertSound {
  return typeof value === "string" && USAGE_ALERT_SOUNDS.includes(value as UsageAlertSound);
}

export async function loadUsageAlertEnabled(): Promise<boolean> {
  const stored = await store.get<unknown>(USAGE_ALERT_ENABLED_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_USAGE_ALERT_ENABLED;
}

export async function saveUsageAlertEnabled(value: boolean): Promise<void> {
  await saveSettingWithRollback(USAGE_ALERT_ENABLED_KEY, value);
}

export async function loadUsageAlertThreshold(): Promise<UsageAlertThreshold> {
  const stored = await store.get<unknown>(USAGE_ALERT_THRESHOLD_KEY);
  if (isUsageAlertThreshold(stored)) return stored;
  return DEFAULT_USAGE_ALERT_THRESHOLD;
}

export async function saveUsageAlertThreshold(value: UsageAlertThreshold): Promise<void> {
  await saveSettingWithRollback(USAGE_ALERT_THRESHOLD_KEY, value);
}

export async function loadUsageAlertCustomThreshold(): Promise<number | null> {
  const stored = await store.get<unknown>(USAGE_ALERT_CUSTOM_THRESHOLD_KEY);
  if (typeof stored === "number" && Number.isFinite(stored)) {
    if (stored < 1 || stored > 99) return DEFAULT_USAGE_ALERT_CUSTOM_THRESHOLD;
    return stored;
  }
  return DEFAULT_USAGE_ALERT_CUSTOM_THRESHOLD;
}

export async function saveUsageAlertCustomThreshold(value: number | null): Promise<void> {
  if (value == null) {
    await saveSettingWithRollback(USAGE_ALERT_CUSTOM_THRESHOLD_KEY, DELETE_SETTING);
    return;
  }
  const clamped = Math.max(1, Math.min(99, Math.round(value)));
  await saveSettingWithRollback(USAGE_ALERT_CUSTOM_THRESHOLD_KEY, clamped);
}

export async function loadUsageAlertSound(): Promise<UsageAlertSound> {
  const stored = await store.get<unknown>(USAGE_ALERT_SOUND_KEY);
  if (isUsageAlertSound(stored)) return stored;
  return DEFAULT_USAGE_ALERT_SOUND;
}

export async function saveUsageAlertSound(value: UsageAlertSound): Promise<void> {
  await saveSettingWithRollback(USAGE_ALERT_SOUND_KEY, value);
}

export async function loadUsagePaceAlertEnabled(): Promise<boolean> {
  const stored = await store.get<unknown>(USAGE_PACE_ALERT_ENABLED_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_USAGE_PACE_ALERT_ENABLED;
}

export async function saveUsagePaceAlertEnabled(value: boolean): Promise<void> {
  await saveSettingWithRollback(USAGE_PACE_ALERT_ENABLED_KEY, value);
}

export function isUsageSpikeAlertThresholdPct(
  value: unknown,
): value is UsageSpikeAlertThresholdPct {
  return value === 25 || value === 50 || value === 100;
}

export async function loadUsageSpikeAlertEnabled(): Promise<boolean> {
  const stored = await store.get<unknown>(USAGE_SPIKE_ALERT_ENABLED_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_USAGE_SPIKE_ALERT_ENABLED;
}

export async function saveUsageSpikeAlertEnabled(value: boolean): Promise<void> {
  await saveSettingWithRollback(USAGE_SPIKE_ALERT_ENABLED_KEY, value);
}

export async function loadUsageSpikeAlertThresholdPct(): Promise<UsageSpikeAlertThresholdPct> {
  const stored = await store.get<unknown>(USAGE_SPIKE_ALERT_THRESHOLD_PCT_KEY);
  if (isUsageSpikeAlertThresholdPct(stored)) return stored;
  return DEFAULT_USAGE_SPIKE_ALERT_THRESHOLD_PCT;
}

export async function saveUsageSpikeAlertThresholdPct(
  value: UsageSpikeAlertThresholdPct,
): Promise<void> {
  await saveSettingWithRollback(USAGE_SPIKE_ALERT_THRESHOLD_PCT_KEY, value);
}

export function isUIScale(value: unknown): value is UIScale {
  return typeof value === "string" && UI_SCALE_VALUES.includes(value as UIScale);
}

export async function loadUIScale(): Promise<UIScale> {
  const stored = await store.get<unknown>(UI_SCALE_KEY);
  if (isUIScale(stored)) return stored;
  return DEFAULT_UI_SCALE;
}

export async function saveUIScale(value: UIScale): Promise<void> {
  await saveSettingWithRollback(UI_SCALE_KEY, value);
}

export async function loadReduceAnimations(): Promise<boolean> {
  const stored = await store.get<unknown>(REDUCE_ANIMATIONS_KEY);
  return typeof stored === "boolean" ? stored : DEFAULT_REDUCE_ANIMATIONS;
}

export async function saveReduceAnimations(value: boolean): Promise<void> {
  await saveSettingWithRollback(REDUCE_ANIMATIONS_KEY, value);
}

export async function loadShowTrayIcon(): Promise<boolean> {
  const stored = await store.get<unknown>(SHOW_TRAY_ICON_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_SHOW_TRAY_ICON;
}

export async function saveShowTrayIcon(value: boolean): Promise<void> {
  await saveSettingWithRollback(SHOW_TRAY_ICON_KEY, value);
}

export async function loadShowTrayInsight(): Promise<boolean> {
  const stored = await store.get<unknown>(SHOW_TRAY_INSIGHT_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_SHOW_TRAY_INSIGHT;
}

export async function saveShowTrayInsight(value: boolean): Promise<void> {
  await saveSettingWithRollback(SHOW_TRAY_INSIGHT_KEY, value);
}

export async function loadShowTotalSpend(): Promise<boolean> {
  const stored = await store.get<unknown>(SHOW_TOTAL_SPEND_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_SHOW_TOTAL_SPEND;
}

export async function saveShowTotalSpend(value: boolean): Promise<void> {
  await saveSettingWithRollback(SHOW_TOTAL_SPEND_KEY, value);
}

export async function loadAlwaysShowPacing(): Promise<boolean> {
  return (await store.get<unknown>(ALWAYS_SHOW_PACING_KEY)) === true;
}

export async function saveAlwaysShowPacing(value: boolean): Promise<void> {
  await saveSettingWithRollback(ALWAYS_SHOW_PACING_KEY, value);
}

export async function loadShowTurnedOffUsage(): Promise<boolean> {
  const stored = await store.get<unknown>(SHOW_TURNED_OFF_USAGE_KEY);
  return typeof stored === "boolean" ? stored : true;
}

export async function saveShowTurnedOffUsage(value: boolean): Promise<void> {
  await saveSettingWithRollback(SHOW_TURNED_OFF_USAGE_KEY, value);
}

export async function loadShowProviderBreakdown(): Promise<boolean> {
  return (await store.get<unknown>(SHOW_PROVIDER_BREAKDOWN_KEY)) === true;
}

export async function saveShowProviderBreakdown(value: boolean): Promise<void> {
  await saveSettingWithRollback(SHOW_PROVIDER_BREAKDOWN_KEY, value);
}

/** Provider cards switched to API cost. Every other card leads with tokens. */
export async function loadCostFocusedCards(): Promise<string[]> {
  const stored = await store.get<unknown>(COST_FOCUSED_CARDS_KEY);
  return Array.isArray(stored) ? stored.filter((id): id is string => typeof id === "string") : [];
}

export async function saveCostFocusedCards(value: string[]): Promise<void> {
  await saveSettingWithRollback(COST_FOCUSED_CARDS_KEY, value);
}

export async function loadTotalSpendPeriods(): Promise<SpendPeriods | null> {
  return normalizeSpendPeriods(await store.get<unknown>(TOTAL_SPEND_PERIODS_KEY));
}

export function saveTotalSpendPeriods(value: SpendPeriods | null): Promise<void> {
  return saveSettingWithRollback(TOTAL_SPEND_PERIODS_KEY, value);
}

export async function loadTraySnooze(): Promise<TraySnoozePreferences> {
  return normalizeTraySnooze(await store.get<Partial<TraySnoozePreferences>>(TRAY_SNOOZE_KEY));
}

export async function saveTraySnooze(value: TraySnoozePreferences): Promise<void> {
  await saveSettingWithRollback(TRAY_SNOOZE_KEY, value);
}

export async function loadTotalSpendMetric(): Promise<string> {
  const stored = await store.get<unknown>(TOTAL_SPEND_METRIC_KEY);
  if (stored === "apiSpend" || stored === "tokens") {
    return stored;
  }
  return DEFAULT_TOTAL_SPEND_METRIC;
}

export async function saveTotalSpendMetric(value: string): Promise<void> {
  await saveSettingWithRollback(TOTAL_SPEND_METRIC_KEY, value);
}

// Display labels can contain private names. Never add these to portable profiles.
const MODEL_NAMES_KEY = "localModelNames";

export async function loadLocalModelNames(): Promise<LocalModelName[]> {
  return (await store.get<LocalModelName[]>(MODEL_NAMES_KEY)) ?? [];
}

export async function saveLocalModelNames(source: string, model: string, name: string | null): Promise<LocalModelName[]> {
  let entries: LocalModelName[] = [];
  // Read inside the serialized settings operation so two open editors cannot
  // overwrite one another. A failed write is rolled back before the next edit.
  await saveSettings(async () => {
    const prior = await loadLocalModelNames();
    entries = prior.filter(entry => entry.source !== source || entry.model !== model);
    if (name != null) entries.push({ source, model, name });
    return [[MODEL_NAMES_KEY, entries]];
  });
  return entries;
}

async function readTokenSpeedView(): Promise<TokenSpeedView> {
  const stored = await store.get<Partial<TokenSpeedView>>(TOKEN_SPEED_VIEW_KEY);
  return {
    focus: stored?.focus === "responseTime" ? "responseTime" : DEFAULT_TOKEN_SPEED_VIEW.focus,
    period: parseSpeedPeriod(stored?.period) ?? DEFAULT_TOKEN_SPEED_VIEW.period,
  };
}

export async function loadTokenSpeedView(): Promise<TokenSpeedView> {
  await pendingSettingsWrite;
  return readTokenSpeedView();
}

export async function saveTokenSpeedView(changes: Partial<TokenSpeedView>): Promise<TokenSpeedView> {
  let view!: TokenSpeedView;
  await saveSettings(async () => {
    view = { ...await readTokenSpeedView(), ...changes };
    return [[TOKEN_SPEED_VIEW_KEY, view]];
  });
  return view;
}

export async function loadTokenSpeedModelLimit(): Promise<TokenSpeedModelLimit> {
  const stored = await store.get<unknown>(TOKEN_SPEED_MODEL_LIMIT_KEY);
  return TOKEN_SPEED_MODEL_LIMITS.find((limit) => limit === stored) ?? DEFAULT_TOKEN_SPEED_MODEL_LIMIT;
}

export async function saveTokenSpeedModelLimit(value: TokenSpeedModelLimit): Promise<void> {
  await saveSettingWithRollback(TOKEN_SPEED_MODEL_LIMIT_KEY, value);
}

export async function loadShowAccountIdentity(): Promise<boolean> {
  const stored = await store.get<unknown>(SHOW_ACCOUNT_IDENTITY_KEY);
  if (typeof stored === "boolean") return stored;
  return DEFAULT_SHOW_ACCOUNT_IDENTITY;
}

export async function saveShowAccountIdentity(value: boolean): Promise<void> {
  await saveSettingWithRollback(SHOW_ACCOUNT_IDENTITY_KEY, value);
}

/** When true, successful probes write normalized snapshots to local SQLite. */
export async function loadPersistUsageHistory(): Promise<boolean> {
  const stored = await store.get<unknown>(PERSIST_USAGE_HISTORY_KEY);
  return typeof stored === "boolean" ? stored : false;
}

export async function savePersistUsageHistory(value: boolean): Promise<void> {
  await saveSettingWithRollback(PERSIST_USAGE_HISTORY_KEY, value);
}

export function watchPersistUsageHistory(onChange: () => void): Promise<() => void> {
  return store.onKeyChange(PERSIST_USAGE_HISTORY_KEY, onChange);
}

const MAX_USAGE_HISTORY_RETENTION_DAYS = 3650;

export async function loadUsageHistoryRetentionDays(): Promise<number> {
  const stored = await store.get<unknown>(USAGE_HISTORY_RETENTION_DAYS_KEY);
  if (
    typeof stored === "number" &&
    Number.isInteger(stored) &&
    stored >= 0 &&
    stored <= MAX_USAGE_HISTORY_RETENTION_DAYS
  ) {
    return stored;
  }
  return DEFAULT_USAGE_HISTORY_RETENTION_DAYS;
}

export async function saveUsageHistoryRetentionDays(value: number): Promise<void> {
  await saveSettingWithRollback(USAGE_HISTORY_RETENTION_DAYS_KEY, value);
}

/** Keep onboarding complete across updates and recognize older saved preferences. */
export async function resolveOnboardingComplete(): Promise<boolean> {
  const [completed, seenVersion] = await Promise.all([
    store.get<unknown>(ONBOARDING_COMPLETE_V1_KEY),
    store.get<unknown>(DUAL_UI_ONBOARDING_VERSION_KEY),
  ]);
  if (typeof completed === "boolean") return completed;
  return typeof seenVersion === "string" && seenVersion.trim().length > 0;
}

export async function saveDualUiOnboardingComplete(appVersion: string): Promise<void> {
  await saveSettings([
    [ONBOARDING_COMPLETE_V1_KEY, true],
    [DUAL_UI_ONBOARDING_VERSION_KEY, appVersion],
  ]);
}

const UI_LAYOUTS: UILayout[] = ["classic", "modern"];
const MODERN_DENSITIES: ModernDensity[] = ["regular", "compact"];

function isUILayout(value: unknown): value is UILayout {
  return typeof value === "string" && UI_LAYOUTS.includes(value as UILayout);
}

function isModernDensity(value: unknown): value is ModernDensity {
  return typeof value === "string" && MODERN_DENSITIES.includes(value as ModernDensity);
}

export async function loadUILayout(): Promise<UILayout> {
  const stored = await store.get<unknown>(UI_LAYOUT_KEY);
  if (isUILayout(stored)) return stored;
  return DEFAULT_UI_LAYOUT;
}

export async function saveUILayout(value: UILayout): Promise<void> {
  await saveSettingWithRollback(UI_LAYOUT_KEY, value);
}

/** The saved layout as recorded, before the combined Antigravity migration. Safe inside a queued save. */
async function readModernLayout(): Promise<ModernLayoutState> {
  return normalizeModernLayout(await store.get<unknown>(MODERN_LAYOUT_KEY));
}

export async function loadModernLayout(): Promise<ModernLayoutState> {
  const stored = await store.get<unknown>(MODERN_LAYOUT_KEY);
  const normalized = normalizeModernLayout(stored);
  if (migrateCombinedAntigravityLayout(normalized) === normalized) return normalized;
  const settings = await loadPluginSettings();
  const original = settings.antigravityLegacySettings ?? settings;
  const preferLegacy = original.order.includes("antigravity-cli") && !original.disabled.includes("antigravity-cli")
    && (!original.order.includes("antigravity") || original.disabled.includes("antigravity"));
  let migrated = normalized;
  await saveSettings(async () => {
    // Loading the plugin settings may just have consumed the legacy placement, so read again.
    const current = await readModernLayout();
    migrated = migrateCombinedAntigravityLayout(current, preferLegacy);
    if (migrated === current) return [];
    const backupKey = "antigravityLegacyModernLayout";
    const changes: SettingChange[] = [[MODERN_LAYOUT_KEY, migrated]];
    if (await store.get<unknown>(backupKey) == null) changes.unshift([backupKey, stored]);
    return changes;
  });
  return migrated;
}

/** Import the legacy dashboard selection once, before either desktop layout or the CLI can edit it. */
export async function migrateLegacyModernPlacement(settings: PluginSettings): Promise<PluginSettings> {
  let next = settings;
  await saveSettings(async () => {
    const layout = await readModernLayout();
    if (!layout.initialized || layout.placedMetricIds.length === 0) return [];

    next = migrateModernPlacedToTrayLines(settings, layout.placedMetricIds);
    const changes: SettingChange[] = [[MODERN_LAYOUT_KEY, { ...layout, placedMetricIds: [] }]];
    if (next !== settings) changes.push([PLUGIN_SETTINGS_KEY, next]);
    return changes;
  });
  return next;
}

export async function saveModernLayout(value: ModernLayoutState): Promise<void> {
  await saveSettings(async () => {
    const layout = await readModernLayout();
    // Ordinary layout edits neither consume nor recreate the migration marker.
    // A stale queued layout snapshot cannot bring it back after the atomic
    // plugin settings save has cleared it.
    return [[MODERN_LAYOUT_KEY, { ...value, placedMetricIds: layout.initialized ? layout.placedMetricIds : [] }]];
  });
}

export async function loadModernDensity(): Promise<ModernDensity> {
  const stored = await store.get<unknown>(MODERN_DENSITY_KEY);
  if (isModernDensity(stored)) return stored;
  return DEFAULT_MODERN_DENSITY;
}

export async function loadModernAppearance(): Promise<ModernAppearance> {
  return normalizeModernAppearance(await store.get<unknown>(MODERN_APPEARANCE_KEY));
}

export async function saveModernAppearance(value: ModernAppearance): Promise<void> {
  await saveSettingWithRollback(MODERN_APPEARANCE_KEY, value);
}

export async function saveModernDensity(value: ModernDensity): Promise<void> {
  await saveSettingWithRollback(MODERN_DENSITY_KEY, value);
}

/** Plugin ids we already notified about after an update (#838). */
const NOTIFIED_NEW_PROVIDERS_KEY = "notifiedNewProviders";

export async function loadNotifiedNewProviders(): Promise<string[]> {
  const stored = await store.get<unknown>(NOTIFIED_NEW_PROVIDERS_KEY);
  if (!Array.isArray(stored)) return [];
  return stored.filter((id): id is string => typeof id === "string" && id.length > 0);
}

export async function saveNotifiedNewProviders(ids: string[]): Promise<void> {
  const unique = [...new Set(ids.filter(Boolean))];
  await saveSettingWithRollback(NOTIFIED_NEW_PROVIDERS_KEY, unique);
}

/** Restore UI preferences to defaults. Does not wipe plugin enablement, credentials, or poll identity. */
export async function resetAllUserPreferences(): Promise<void> {
  await saveSettings([
    [AUTO_UPDATE_SETTINGS_KEY, DEFAULT_AUTO_UPDATE_INTERVAL],
    [THEME_MODE_KEY, DEFAULT_THEME_MODE],
    [DISPLAY_MODE_KEY, DEFAULT_DISPLAY_MODE],
    [RESET_TIMER_DISPLAY_MODE_KEY, DEFAULT_RESET_TIMER_DISPLAY_MODE],
    [TIME_FORMAT_MODE_KEY, DEFAULT_TIME_FORMAT_MODE],
    [APP_LOCALE_KEY, DEFAULT_APP_LOCALE],
    [DISPLAY_CURRENCY_KEY, DEFAULT_DISPLAY_CURRENCY],
    [MENUBAR_ICON_STYLE_KEY, DEFAULT_MENUBAR_ICON_STYLE],
    [PREFER_MENUBAR_WEEKLY_LIMIT_KEY, DEFAULT_PREFER_MENUBAR_WEEKLY_LIMIT],
    [GLOBAL_SHORTCUT_KEY, DEFAULT_GLOBAL_SHORTCUT],
    [START_ON_LOGIN_KEY, DEFAULT_START_ON_LOGIN],
    [START_HIDDEN_KEY, DEFAULT_START_HIDDEN],
    [USAGE_ALERT_ENABLED_KEY, DEFAULT_USAGE_ALERT_ENABLED],
    [USAGE_ALERT_THRESHOLD_KEY, DEFAULT_USAGE_ALERT_THRESHOLD],
    [USAGE_ALERT_CUSTOM_THRESHOLD_KEY, DEFAULT_USAGE_ALERT_CUSTOM_THRESHOLD],
    [USAGE_ALERT_SOUND_KEY, DEFAULT_USAGE_ALERT_SOUND],
    [USAGE_PACE_ALERT_ENABLED_KEY, DEFAULT_USAGE_PACE_ALERT_ENABLED],
    [USAGE_SPIKE_ALERT_ENABLED_KEY, DEFAULT_USAGE_SPIKE_ALERT_ENABLED],
    [USAGE_SPIKE_ALERT_THRESHOLD_PCT_KEY, DEFAULT_USAGE_SPIKE_ALERT_THRESHOLD_PCT],
    [UI_SCALE_KEY, DEFAULT_UI_SCALE],
    [REDUCE_ANIMATIONS_KEY, DEFAULT_REDUCE_ANIMATIONS],
    [SHOW_TRAY_ICON_KEY, DEFAULT_SHOW_TRAY_ICON],
    [SHOW_TRAY_INSIGHT_KEY, DEFAULT_SHOW_TRAY_INSIGHT],
    [SHOW_TOTAL_SPEND_KEY, DEFAULT_SHOW_TOTAL_SPEND],
    [TOTAL_SPEND_PERIODS_KEY, null],
    [ALWAYS_SHOW_PACING_KEY, false],
    [SHOW_TURNED_OFF_USAGE_KEY, true],
    [SHOW_PROVIDER_BREAKDOWN_KEY, false],
    [COST_FOCUSED_CARDS_KEY, []],
    [TRAY_SNOOZE_KEY, DEFAULT_TRAY_SNOOZE],
    [TOTAL_SPEND_METRIC_KEY, DEFAULT_TOTAL_SPEND_METRIC],
    [TOKEN_SPEED_VIEW_KEY, DEFAULT_TOKEN_SPEED_VIEW],
    [TOKEN_SPEED_MODEL_LIMIT_KEY, DEFAULT_TOKEN_SPEED_MODEL_LIMIT],
    [SHOW_ACCOUNT_IDENTITY_KEY, DEFAULT_SHOW_ACCOUNT_IDENTITY],
    [UI_LAYOUT_KEY, DEFAULT_UI_LAYOUT],
    [MODERN_DENSITY_KEY, DEFAULT_MODERN_DENSITY],
    [MODERN_APPEARANCE_KEY, DEFAULT_MODERN_APPEARANCE],
    [MODERN_LAYOUT_KEY, EMPTY_MODERN_LAYOUT],
    [PERSIST_USAGE_HISTORY_KEY, false],
    [HIDE_FROM_SCREEN_SHARE_KEY, false],
    [ALWAYS_UPDATE_KEY, false],
    [USAGE_HISTORY_RETENTION_DAYS_KEY, DEFAULT_USAGE_HISTORY_RETENTION_DAYS],
  ]);
}
