import { supportsSavedCredentials } from "@/lib/provider-account-support";
import { useId, useState, type ReactNode } from "react";
import { DndContext, closestCenter } from "@dnd-kit/core";
import { SortableContext, useSortable, verticalListSortingStrategy } from "@dnd-kit/sortable";
import { CSS } from "@dnd-kit/utilities";
import { GripVertical } from "lucide-react";
import { isTauri } from "@tauri-apps/api/core";
import { openUrl } from "@tauri-apps/plugin-opener";
import { useTranslation } from "react-i18next";
import { Checkbox } from "@/components/ui/checkbox";
import { Button } from "@/components/ui/button";
import { GlobalShortcutSection } from "@/components/global-shortcut-section";
import { AccountFormSlot, RemoveAccountDialog } from "@/components/settings/account-dialogs";
import { AlwaysUpdateSection } from "@/components/settings/always-update-section";
import { CodexAutoResetSetting } from "@/components/settings/codex-auto-reset-setting";
import { CodexEnrollment } from "@/components/settings/codex-enrollment";
import { LanguageRegionSection } from "@/components/settings/language-region-section";
import { ModernSettings } from "@/components/settings/modern/modern-settings";
import type { ProviderAccountCredentialInput } from "@/components/settings/provider-account-form";
import { ScreenShareSection } from "@/components/settings/screen-share-section";
import { SettingsRadioGroup } from "@/components/settings/settings-radio-group";
import { TrayIconStylePicker, useTrayReadout } from "@/components/settings/tray-icon-style";
import { UsageHistorySection } from "@/components/settings/usage-history-settings";
import { useDisplayOptions, useReduceAnimations } from "@/components/settings/use-display-options";
import { useProviderAccounts } from "@/components/settings/use-provider-accounts";
import { useResetAllSettings } from "@/components/settings/use-reset-all-settings";
import { LOCAL_API_BASE, LOCAL_API_ENDPOINTS, useLocalApiCopy, useSupportTools } from "@/components/settings/use-support-tools";
import { useUsageAlertTest } from "@/components/settings/use-usage-alert-test";
import { TrayReadoutDialog } from "@/components/tray-readout-dialog";
import { LayoutPreviewClassic, LayoutPreviewModern } from "@/components/ui-layout-preview";
import type { SettingsPluginState } from "@/hooks/app/use-settings-plugin-list";
import type { TraySettingsPreview } from "@/hooks/app/use-tray-icon";
import type { UpdateStatus } from "@/hooks/use-app-update";
import { useTranslatedSettingsOptions } from "@/hooks/use-translated-settings-options";
import { FORK_REPO_URL } from "@/lib/fork-meta";
import { LOG_LEVEL_OPTIONS } from "@/lib/log-level";
import { shouldApplyProviderAccountDevMock } from "@/lib/provider-account-dev-mock";
import { getTimeFormatter } from "@/lib/reset-tooltip";
import {
  USAGE_ALERT_SOUND_OPTIONS,
  USAGE_ALERT_THRESHOLD_OPTIONS,
  type AppLocale,
  type AutoUpdateIntervalMinutes,
  type DisplayCurrency,
  type DisplayMode,
  type GlobalShortcut,
  type MenubarIconStyle,
  type ModernDensity,
  type ResetTimerDisplayMode,
  type ThemeMode,
  type TimeFormatMode,
  type UILayout,
  type UIScale,
  type UsageAlertSound,
  type UsageAlertThreshold,
} from "@/lib/settings";
import type { SettingsPageId } from "@/lib/settings-pages";
import { cn } from "@/lib/utils";

export type { ProviderAccountCredentialInput };

function SortablePluginItem({
  plugin,
  onToggle,
  onTrayLineToggle,
  onAddAccount,
  onUpdateCredentials,
  onRenameAccount,
  onRemoveAccount,
  cursorRequestsLineAvailable,
  accountFormSlot,
}: {
  plugin: SettingsPluginState;
  onToggle: (id: string) => void;
  onTrayLineToggle: (id: string, lineLabel: string, checked: boolean) => void;
  onAddAccount: (baseProviderId: string, openedFromPluginId: string) => void;
  onUpdateCredentials: (id: string) => void;
  onRenameAccount: (id: string) => void;
  onRemoveAccount: (id: string) => void;
  /** When `plugin.id === "cursor"`, gates the Requests tray line (API may not expose it). */
  cursorRequestsLineAvailable: boolean | null;
  accountFormSlot: ReactNode;
}) {
  const {
    attributes,
    listeners,
    setNodeRef,
    transform,
    transition,
    isDragging,
  } = useSortable({ id: plugin.id });

  const style = {
    transform: CSS.Transform.toString(transform),
    transition,
  };

  return (
    <div
      ref={setNodeRef}
      style={style}
      className={cn(
        "flex gap-3 px-3 py-2 rounded-md bg-card",
        "border border-transparent",
        isDragging && "opacity-50 border-border"
      )}
    >
      <button
        type="button"
        onClick={(e) => e.stopPropagation()}
        className="touch-none cursor-grab active:cursor-grabbing text-muted-foreground hover:text-foreground transition-colors shrink-0 mt-0.5"
        {...attributes}
        {...listeners}
      >
        <GripVertical className="h-4 w-4" />
      </button>

      <div className="flex-1 min-w-0 space-y-2">
        {plugin.primaryCandidates.length > 0 && (
          <div
            className="space-y-1.5 pl-0.5"
            onClick={(e) => e.stopPropagation()}
            onKeyDown={(e) => e.stopPropagation()}
          >
            {plugin.primaryCandidates.map((label) => {
              const checked = plugin.trayLines.includes(label);
              const isCursorRequests =
                plugin.id === "cursor" && label === "Requests";
              const disabled =
                isCursorRequests && cursorRequestsLineAvailable === false;
              const title =
                isCursorRequests && cursorRequestsLineAvailable === false
                  ? "Requests usage is not available for this Cursor account (e.g. some Pro plans)."
                  : isCursorRequests && cursorRequestsLineAvailable === null
                    ? "Still loading Cursor usage…"
                    : undefined;
              return (
                <label
                  key={`${plugin.id}-${label}`}
                  className={cn(
                    "flex items-center gap-2 text-xs text-muted-foreground select-none",
                    disabled && "opacity-50 cursor-not-allowed"
                  )}
                  title={title}
                >
                  <Checkbox
                    checked={checked}
                    disabled={disabled}
                    onCheckedChange={(v) =>
                      onTrayLineToggle(plugin.id, label, v === true)
                    }
                  />
                  <span className="text-foreground">{label}</span>
                </label>
              );
            })}
          </div>
        )}
        <div className="flex items-center gap-2 justify-between">
          <div className="min-w-0">
            <span
              className={cn(
                "text-sm truncate block",
                !plugin.enabled && "text-muted-foreground"
              )}
            >
              {plugin.name}
            </span>
            {plugin.id !== plugin.baseProviderId && (
              <span className="text-[11px] text-muted-foreground">
                {plugin.baseProviderId}
              </span>
            )}
          </div>
          {/* Wrap to stop Base UI's internal input.click() from bubbling to the row div */}
          <span onClick={(e) => e.stopPropagation()}>
            <Checkbox
              aria-label={`Show ${plugin.name}`}
              checked={plugin.enabled}
              onCheckedChange={() => onToggle(plugin.id)}
            />
          </span>
        </div>
        {plugin.baseProviderId !== "mock" && (
          <div className="flex flex-wrap gap-1.5 pl-0.5" onClick={(e) => e.stopPropagation()}>
            {supportsSavedCredentials(plugin.baseProviderId) && (
              <Button type="button" variant="outline" size="xs" onClick={() => onUpdateCredentials(plugin.id)}>
                Set credentials
              </Button>
            )}
            {plugin.id === plugin.baseProviderId && supportsSavedCredentials(plugin.id) && (
              <Button
                type="button"
                variant="outline"
                size="xs"
                onClick={() => onAddAccount(plugin.baseProviderId, plugin.id)}
              >
                Add account
              </Button>
            )}
            <Button type="button" variant="outline" size="xs" onClick={() => onRenameAccount(plugin.id)}>
              Rename
            </Button>
            {plugin.id !== plugin.baseProviderId && (
              <Button type="button" variant="outline" size="xs" onClick={() => onRemoveAccount(plugin.id)}>
                Remove account
              </Button>
            )}
          </div>
        )}
        {accountFormSlot}
      </div>
    </div>
  );
}

function DisplayOptionsSection() {
  const { showTrayInsight, onTrayInsightChange, showTotalSpend, onTotalSpendChange } = useDisplayOptions();

  return (
    <section>
      <h3 className="text-lg font-semibold mb-2">Display Options</h3>
      <label className="flex items-center gap-2 text-sm select-none text-foreground">
        <Checkbox
          checked={showTrayInsight}
          onCheckedChange={(checked) => void onTrayInsightChange(checked === true)}
        />
        Show top insight in menu bar / tray tooltip
      </label>
      <label className="mt-2 flex items-center gap-2 text-sm select-none text-foreground">
        <Checkbox
          checked={showTotalSpend}
          onCheckedChange={(checked) => void onTotalSpendChange(checked === true)}
        />
        Show Total Spend card on Modern dashboard
      </label>
    </section>
  );
}

function ReduceAnimationsSection() {
  const { t } = useTranslation();
  const { reduceAnimations, onChange } = useReduceAnimations();

  return (
    <section>
      <h3 className="text-lg font-semibold mb-0">{t("settings.reduceAnimations.title")}</h3>
      <p className="text-sm text-muted-foreground mb-2">
        {t("settings.reduceAnimations.description")}
      </p>
      <label className="flex items-center gap-2 text-sm select-none text-foreground">
        <Checkbox
          checked={reduceAnimations}
          onCheckedChange={(checked) => void onChange(checked === true)}
        />
        {t("settings.reduceAnimations.checkbox")}
      </label>
    </section>
  );
}

function ResetAllSettingsSection({ onResetComplete }: { onResetComplete: () => void }) {
  const { t } = useTranslation();
  const { busy, reset } = useResetAllSettings(onResetComplete);

  return (
    <section>
      <h3 className="text-lg font-semibold mb-0">{t("settings.resetAll.title")}</h3>
      <p className="text-sm text-muted-foreground mb-2">
        {t("settings.resetAll.description")}
      </p>
      <Button
        type="button"
        variant="outline"
        size="sm"
        className="text-destructive border-destructive/50 hover:bg-destructive/10"
        disabled={busy}
        onClick={() => void reset()}
      >
        {t("settings.resetAll.button")}
      </Button>
    </section>
  );
}

function LocalApiSection() {
  const { message, copy } = useLocalApiCopy();

  return (
    <section>
      <h3 className="text-lg font-semibold mb-0">Local API (troubleshooting)</h3>
      <p className="text-sm text-muted-foreground mb-2">
        While the app runs, HTTP endpoints are available at{" "}
        <code className="text-xs">{LOCAL_API_BASE}</code>. The root URL returns{" "}
        <code className="text-xs">not_found</code> by design. Copy a curl command below to test in a terminal.
      </p>
      <div className="rounded-lg border border-border/60 bg-muted/30 p-3 space-y-2">
        <div className="flex flex-wrap gap-2">
          {LOCAL_API_ENDPOINTS.map((path) => (
            <Button key={path} type="button" variant="outline" size="sm" onClick={() => void copy(path)}>
              Copy {path}
            </Button>
          ))}
        </div>
        {message ? <p className="text-xs text-muted-foreground">{message}</p> : null}
      </div>
    </section>
  );
}

export interface SettingsPageProps {
  plugins: SettingsPluginState[];
  onReorder: (orderedIds: string[]) => void;
  onToggle: (id: string) => void;
  onTrayLineToggle: (id: string, lineLabel: string, checked: boolean) => void;
  onAddProviderAccount: (baseProviderId: string, input: ProviderAccountCredentialInput) => void | Promise<void>;
  onUpdateProviderAccountCredentials: (id: string, input: ProviderAccountCredentialInput) => void;
  onRenameProviderAccount: (id: string, label: string) => void;
  onRemoveProviderAccount: (id: string) => void | Promise<void>;
  onClearProviderCredentials: (id: string) => void | Promise<void>;
  autoUpdateInterval: AutoUpdateIntervalMinutes;
  onAutoUpdateIntervalChange: (value: AutoUpdateIntervalMinutes) => void;
  themeMode: ThemeMode;
  onThemeModeChange: (value: ThemeMode) => void;
  uiLayout: UILayout;
  onUILayoutChange: (value: UILayout) => void;
  modernDensity: ModernDensity;
  onModernDensityChange: (value: ModernDensity) => void;
  displayMode: DisplayMode;
  onDisplayModeChange: (value: DisplayMode) => void;
  resetTimerDisplayMode: ResetTimerDisplayMode;
  onResetTimerDisplayModeChange: (value: ResetTimerDisplayMode) => void;
  timeFormatMode: TimeFormatMode;
  onTimeFormatModeChange: (value: TimeFormatMode) => void;
  appLocale: AppLocale;
  onAppLocaleChange: (value: AppLocale) => void;
  displayCurrency: DisplayCurrency;
  onDisplayCurrencyChange: (value: DisplayCurrency) => void;
  menubarIconStyle: MenubarIconStyle;
  onMenubarIconStyleChange: (value: MenubarIconStyle) => void;
  preferMenubarWeeklyLimit: boolean;
  onPreferMenubarWeeklyLimitChange: (value: boolean) => void;
  traySettingsPreview: TraySettingsPreview;
  globalShortcut: GlobalShortcut;
  onGlobalShortcutChange: (value: GlobalShortcut) => void | Promise<void>;
  startHidden: boolean;
  onStartHiddenChange: (value: boolean) => void;
  startOnLogin: boolean;
  onStartOnLoginChange: (value: boolean) => void;
  startOnLoginError?: string | null;
  usageAlertEnabled: boolean;
  onUsageAlertEnabledChange: (value: boolean) => void;
  usageAlertThreshold: UsageAlertThreshold;
  onUsageAlertThresholdChange: (value: UsageAlertThreshold) => void;
  customUsageAlertThreshold: number | null;
  onUsageAlertCustomThresholdChange: (value: number | null) => void;
  usageAlertSound: UsageAlertSound;
  onUsageAlertSoundChange: (value: UsageAlertSound) => void;
  usagePaceAlertEnabled: boolean;
  onUsagePaceAlertEnabledChange: (value: boolean) => void;
  usageSpikeAlertEnabled: boolean;
  onUsageSpikeAlertEnabledChange: (value: boolean) => void;
  usageSpikeAlertThresholdPct: import("@/lib/settings").UsageSpikeAlertThresholdPct;
  onUsageSpikeAlertThresholdPctChange: (value: import("@/lib/settings").UsageSpikeAlertThresholdPct) => void;
  uiScale: UIScale;
  onUIScaleChange: (value: UIScale) => void;
  showAccountIdentity: boolean;
  onShowAccountIdentityChange: (value: boolean) => void;
  cursorRequestsLineAvailable: boolean | null;
  onSetTrayReadout: (pluginId: string, lineLabel: string) => void;
  presentation?: "classic" | "modern";
  compactSettings?: boolean;
  /** Modern only: the open Settings page, or undefined for the index. */
  settingsPage?: SettingsPageId;
  onOpenSettingsPage?: (page: SettingsPageId) => void;
  updateStatus?: UpdateStatus;
  onUpdateCheck?: () => void;
  onUpdateInstall?: () => void;
}

export function SettingsPage(props: SettingsPageProps) {
  if (props.presentation === "modern") {
    return <ModernSettings {...props} page={props.settingsPage} onOpenPage={(page) => props.onOpenSettingsPage?.(page)} />;
  }
  return <ClassicSettings {...props} />;
}

function ClassicSettings({
  plugins,
  onReorder,
  onToggle,
  onTrayLineToggle,
  onAddProviderAccount,
  onUpdateProviderAccountCredentials,
  onRenameProviderAccount,
  onRemoveProviderAccount,
  onClearProviderCredentials,
  autoUpdateInterval,
  onAutoUpdateIntervalChange,
  themeMode,
  onThemeModeChange,
  uiLayout,
  onUILayoutChange,
  displayMode,
  onDisplayModeChange,
  resetTimerDisplayMode,
  onResetTimerDisplayModeChange,
  timeFormatMode,
  onTimeFormatModeChange,
  appLocale,
  onAppLocaleChange,
  displayCurrency,
  onDisplayCurrencyChange,
  menubarIconStyle,
  onMenubarIconStyleChange,
  preferMenubarWeeklyLimit,
  onPreferMenubarWeeklyLimitChange,
  traySettingsPreview,
  globalShortcut,
  onGlobalShortcutChange,
  startHidden,
  onStartHiddenChange,
  startOnLogin,
  onStartOnLoginChange,
  startOnLoginError,
  usageAlertEnabled,
  onUsageAlertEnabledChange,
  usageAlertThreshold,
  onUsageAlertThresholdChange,
  customUsageAlertThreshold,
  onUsageAlertCustomThresholdChange,
  usageAlertSound,
  onUsageAlertSoundChange,
  usagePaceAlertEnabled,
  onUsagePaceAlertEnabledChange,
  usageSpikeAlertEnabled,
  onUsageSpikeAlertEnabledChange,
  usageSpikeAlertThresholdPct,
  onUsageSpikeAlertThresholdPctChange,
  uiScale,
  onUIScaleChange,
  showAccountIdentity,
  onShowAccountIdentityChange,
  cursorRequestsLineAvailable,
  onSetTrayReadout,
  compactSettings = false,
  updateStatus,
  onUpdateCheck,
  onUpdateInstall,
}: SettingsPageProps) {
  const { t } = useTranslation();
  const {
    autoUpdateOptions,
    displayModeOptions,
    resetTimerOptions,
    timeFormatOptions,
    uiLayoutOptions,
    themeOptions,
    uiScaleOptions,
    modernTabs,
  } = useTranslatedSettingsOptions();
  const tabbed = compactSettings;
  type ModernSettingsTab = "general" | "tray" | "appearance" | "providers" | "advanced";
  const [modernTab, setModernTab] = useState<ModernSettingsTab>("general");
  const alertThresholdId = useId();
  const alertSoundId = useId();
  const changeSettingsTab = (tab: ModernSettingsTab, trigger: HTMLElement) => {
    if (tab === modernTab) return;
    setModernTab(tab);
    const scrollArea = trigger.closest("[data-panel-scroll]");
    if (scrollArea) scrollArea.scrollTop = 0;
  };
  const showModernSection = (tab: ModernSettingsTab | ModernSettingsTab[]) => {
    if (!tabbed) return true;
    const tabs = Array.isArray(tab) ? tab : [tab];
    return tabs.includes(modernTab);
  };
  const accounts = useProviderAccounts({
    plugins, onReorder, onAddProviderAccount, onUpdateProviderAccountCredentials,
    onRenameProviderAccount, onRemoveProviderAccount, onClearProviderCredentials,
  });
  const support = useSupportTools();
  const alertTest = useUsageAlertTest(usageAlertSound);
  const tray = useTrayReadout({
    plugins, menubarIconStyle, onMenubarIconStyleChange, traySettingsPreview, usePins: false,
  });
  const [usageHistorySectionKey, setUsageHistorySectionKey] = useState(0);
  return (
    <div
      className={cn(
        tabbed
          ? "space-y-2 pb-2 [&_section]:rounded-xl [&_section]:border [&_section]:border-border/50 [&_section]:bg-card/30 [&_section]:px-3 [&_section]:py-2.5 [&_h3]:text-sm [&_h3]:font-semibold [&_section>p.text-sm]:text-xs [&_section>p.text-sm]:text-muted-foreground [&_section>p.text-sm]:mb-2"
          : "py-3 space-y-4",
      )}
    >
      {accounts.devMockSaveNotice ? (
        <div
          className="rounded-md border border-amber-500/40 bg-amber-500/10 px-3 py-2 text-xs text-amber-950 dark:text-amber-100"
          role="status"
        >
          {accounts.devMockSaveNotice}
        </div>
      ) : null}
      {tabbed ? (
        <nav
          className="flex flex-wrap gap-1 sticky top-0 z-10 -mx-1 px-1 py-1 bg-background/95 border-b border-border/40"
          aria-label="Settings sections"
        >
          {modernTabs.map((tab) => (
            <Button
              key={tab.id}
              type="button"
              size="sm"
              variant={modernTab === tab.id ? "default" : "ghost"}
              aria-pressed={modernTab === tab.id}
              className="shrink-0"
              onClick={(event) => changeSettingsTab(tab.id, event.currentTarget)}
            >
              {tab.label}
            </Button>
          ))}
        </nav>
      ) : null}
      {showModernSection("general") ? (
      <>
      {isTauri() && plugins.some((plugin) => plugin.id === "codex") ? (
        <div className="space-y-1">
          <h4 className="px-2 text-xs font-semibold text-muted-foreground">Codex Accounts</h4>
          <CodexEnrollment label="" onRegistered={accounts.addRegisteredCodexAccount} presentation="settings" />
        </div>
      ) : null}
      <LanguageRegionSection
        appLocale={appLocale}
        displayCurrency={displayCurrency}
        onAppLocaleChange={onAppLocaleChange}
        onDisplayCurrencyChange={onDisplayCurrencyChange}
      />
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.autoRefresh.title")}</h3>
        <p className="text-sm text-muted-foreground mb-2">
          {t("settings.autoRefresh.description")}
        </p>
        <div className="bg-muted/50 rounded-lg p-1">
          <SettingsRadioGroup className="flex gap-1" label={t("settings.autoRefresh.aria")}>
            {autoUpdateOptions.map((option) => {
              const isActive = option.value === autoUpdateInterval;
              return (
                <Button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-checked={isActive}
                  tabIndex={isActive ? 0 : -1}
                  variant={isActive ? "default" : "outline"}
                  size="sm"
                  className="flex-1"
                  onClick={() => onAutoUpdateIntervalChange(option.value)}
                >
                  {option.label}
                </Button>
              );
            })}
          </SettingsRadioGroup>
        </div>
      </section>
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.usageMode.title")}</h3>
        <p className="text-sm text-muted-foreground mb-2">
          {t("settings.usageMode.description")}
        </p>
        <div className="bg-muted/50 rounded-lg p-1">
          <SettingsRadioGroup className="flex gap-1" label={t("settings.usageMode.aria")}>
            {displayModeOptions.map((option) => {
              const isActive = option.value === displayMode;
              return (
                <Button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-checked={isActive}
                  tabIndex={isActive ? 0 : -1}
                  variant={isActive ? "default" : "outline"}
                  size="sm"
                  className="flex-1"
                  onClick={() => onDisplayModeChange(option.value)}
                >
                  {option.label}
                </Button>
              );
            })}
          </SettingsRadioGroup>
        </div>
      </section>
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.resetTimers.title")}</h3>
        <p className="text-sm text-muted-foreground mb-2">
          {t("settings.resetTimers.description")}
        </p>
        <div className="bg-muted/50 rounded-lg p-1">
          <SettingsRadioGroup className="flex gap-1" label={t("settings.resetTimers.aria")}>
            {resetTimerOptions.map((option) => {
              const isActive = option.value === resetTimerDisplayMode;
              const absoluteTimeExample = getTimeFormatter(timeFormatMode).format(new Date(2026, 1, 2, 11, 4));
              const example = option.value === "relative"
                ? t("reset.exampleRelative")
                : t("reset.exampleAbsolute", { time: absoluteTimeExample });
              return (
                <Button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-checked={isActive}
                  tabIndex={isActive ? 0 : -1}
                  variant={isActive ? "default" : "outline"}
                  size="sm"
                  className="flex-1 flex flex-col items-center gap-0 py-2 h-auto"
                  onClick={() => onResetTimerDisplayModeChange(option.value)}
                >
                  <span>{option.label}</span>
                  <span
                    className={cn(
                      "text-xs font-normal",
                      isActive ? "text-primary-foreground/80" : "text-muted-foreground"
                    )}
                  >
                    {example}
                  </span>
                </Button>
              );
            })}
          </SettingsRadioGroup>
        </div>
      </section>
      {isTauri() ? <CodexAutoResetSetting /> : null}
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.timeFormat.title")}</h3>
        <p className="text-sm text-muted-foreground mb-2">
          {t("settings.timeFormat.description")}
        </p>
        <div className="bg-muted/50 rounded-lg p-1">
          <SettingsRadioGroup className="flex gap-1" label={t("settings.timeFormat.aria")}>
            {timeFormatOptions.map((option) => {
              const isActive = option.value === timeFormatMode;
              const example = getTimeFormatter(option.value).format(new Date(2026, 1, 2, 11, 4));
              return (
                <Button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-checked={isActive}
                  tabIndex={isActive ? 0 : -1}
                  aria-label={option.label}
                  variant={isActive ? "default" : "outline"}
                  size="sm"
                  className="flex-1 flex flex-col items-center gap-0 py-2 h-auto"
                  onClick={() => onTimeFormatModeChange(option.value)}
                >
                  <span>{option.label}</span>
                  <span
                    className={cn(
                      "text-xs font-normal",
                      isActive ? "text-primary-foreground/80" : "text-muted-foreground"
                    )}
                  >
                    {example}
                  </span>
                </Button>
              );
            })}
          </SettingsRadioGroup>
        </div>
      </section>
      </>
      ) : null}
      {showModernSection("tray") ? (
      <>
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.trayIcon.title")}</h3>
          <p className="text-sm text-muted-foreground mb-2">
            {t("settings.trayIcon.descriptionClassic")}
          </p>
        <div className="bg-muted/50 rounded-lg p-1">
          <TrayIconStylePicker value={menubarIconStyle} onPick={tray.pickStyle} traySettingsPreview={traySettingsPreview} />
        </div>
        {tray.current ? (
          <Button type="button" variant="outline" size="sm" className="mt-2" onClick={tray.configure}>
            {t("settings.trayIcon.configureReadout")}
          </Button>
        ) : null}
        <p className="mt-3 text-xs text-muted-foreground">
          Tray icon % uses each provider&apos;s primary usage line. When a provider exposes a
          weekly overview limit (e.g. session weekly), enabling the option below prefers that line
          over daily or monthly lines for the tray readout.
        </p>
        <label className="mt-2 flex items-center gap-2 text-sm select-none text-foreground">
          <Checkbox
            checked={preferMenubarWeeklyLimit}
            onCheckedChange={(checked) => onPreferMenubarWeeklyLimitChange(checked === true)}
          />
          Prefer weekly limits when available
        </label>
      </section>
      </>
      ) : null}
      {showModernSection("appearance") ? (
      <>
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.uiLayout.title")}</h3>
        <p className="text-sm text-muted-foreground mb-2">
          {t("settings.uiLayout.description")}
        </p>
        <SettingsRadioGroup
          className="grid grid-cols-1 sm:grid-cols-2 gap-2"
          label={t("settings.uiLayout.title")}
        >
          {uiLayoutOptions.map((option) => {
            const isActive = option.value === uiLayout;
            const Preview =
              option.value === "modern" ? LayoutPreviewModern : LayoutPreviewClassic;
            return (
              <button
                key={option.value}
                type="button"
                role="radio"
                aria-checked={isActive}
                tabIndex={isActive ? 0 : -1}
                className={cn(
                  "rounded-lg border p-2 text-left transition-colors",
                  isActive ? "border-primary ring-1 ring-primary bg-primary/5" : "border-border hover:bg-muted/40",
                )}
                onClick={() => onUILayoutChange(option.value)}
              >
                <span className="text-sm font-medium block mb-2">{option.label}</span>
                <Preview isActive={isActive} />
              </button>
            );
          })}
        </SettingsRadioGroup>
      </section>
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.theme.title")}</h3>
        <p className="text-sm text-muted-foreground mb-2">
          {t("settings.theme.description")}
        </p>
        <div className="bg-muted/50 rounded-lg p-1">
          <SettingsRadioGroup className="flex gap-1" label={t("settings.theme.title")}>
            {themeOptions.map((option) => {
              const isActive = option.value === themeMode;
              return (
                <Button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-checked={isActive}
                  tabIndex={isActive ? 0 : -1}
                  variant={isActive ? "default" : "outline"}
                  size="sm"
                  className="flex-1"
                  onClick={() => onThemeModeChange(option.value)}
                >
                  {option.label}
                </Button>
              );
            })}
          </SettingsRadioGroup>
        </div>
      </section>
      <section>
        <h3 className="text-lg font-semibold mb-0">{t("settings.uiScale.title")}</h3>
        <p className="text-sm text-muted-foreground mb-2">
          {t("settings.uiScale.description")}
        </p>
        <div className="bg-muted/50 rounded-lg p-1">
          <SettingsRadioGroup className="flex gap-1" label={t("settings.uiScale.title")}>
            {uiScaleOptions.map((option) => {
              const isActive = option.value === uiScale;
              return (
                <Button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-checked={isActive}
                  tabIndex={isActive ? 0 : -1}
                  variant={isActive ? "default" : "outline"}
                  size="sm"
                  className="flex-1"
                  onClick={() => onUIScaleChange(option.value)}
                >
                  {option.label}
                </Button>
              );
            })}
          </SettingsRadioGroup>
        </div>
      </section>
      <ReduceAnimationsSection />
      </>
      ) : null}
      {showModernSection("advanced") ? (
      <>
      <GlobalShortcutSection
        globalShortcut={globalShortcut}
        onGlobalShortcutChange={onGlobalShortcutChange}
      />
      <section>
        <h3 className="text-lg font-semibold mb-0">Start on Login</h3>
        <p className="text-sm text-muted-foreground mb-2">
          QuotaBar starts when you sign in
        </p>
        <label className="flex items-center gap-2 text-sm select-none text-foreground">
          <Checkbox
            checked={startOnLogin}
            onCheckedChange={(checked) => onStartOnLoginChange(checked === true)}
          />
          Start on login
        </label>
        {startOnLoginError ? (
          <p className="mt-2 text-xs text-destructive" role="alert">
            Couldn&apos;t update start on login: {startOnLoginError}
          </p>
        ) : null}
      </section>
      <section>
        <h3 className="text-lg font-semibold mb-0">Start hidden</h3>
        <p className="text-sm text-muted-foreground mb-2">
          Leave the window closed when QuotaBar launches, including at sign-in.
          It stays in the tray until you open it. This applies the next time the app starts.
        </p>
        <label className="flex items-center gap-2 text-sm select-none text-foreground">
          <Checkbox
            checked={startHidden}
            onCheckedChange={(checked) => onStartHiddenChange(checked === true)}
          />
          Start hidden
        </label>
      </section>
      <AlwaysUpdateSection
        updateStatus={updateStatus}
        onUpdateCheck={onUpdateCheck}
        onUpdateInstall={onUpdateInstall}
      />
      <ScreenShareSection />
      <DisplayOptionsSection />
      <LocalApiSection />
      <UsageHistorySection
        key={usageHistorySectionKey}
        accountNames={new Map(plugins.map((plugin) => [plugin.id, plugin.name]))}
        showAccountIdentity={showAccountIdentity}
      />
      <section>
        <h3 className="text-lg font-semibold mb-0">Troubleshooting</h3>
        <p className="text-sm text-muted-foreground mb-2">
          <strong>Copy log tail</strong> copies plain text: a short header (version, OS, enabled accounts) plus
          the redacted recent log (no JSON, no issue template). Lines tagged for provider accounts you have
          disabled are omitted from the tail when your enabled list is non-empty. Add your own description when
          opening an issue on{" "}
          <button
            type="button"
            className="inline cursor-pointer border-0 bg-transparent p-0 font-inherit text-sm text-primary underline-offset-2 hover:underline align-baseline"
            onClick={() => openUrl(`${FORK_REPO_URL}/issues/new/choose`).catch(console.error)}
          >
            GitHub
          </button>
          . Redaction is best-effort. A suffix like <span className="tabular-nums">(×12)</span> means the same
          log line repeated 12 times in a row.
        </p>
        {support.osLine ? (
          <p className="text-xs font-mono text-muted-foreground mb-2">{support.osLine}</p>
        ) : null}
        <div className="mb-3">
          <p className="text-sm font-medium mb-1">Log level</p>
          <p className="text-xs text-muted-foreground mb-2">
            Controls how much detail is written to the log file. Default is Info.
          </p>
          <div className="flex flex-wrap gap-2">
            {LOG_LEVEL_OPTIONS.map((opt) => (
              <Button
                key={opt.value}
                type="button"
                size="sm"
                variant={support.logLevel === opt.value ? "default" : "outline"}
                title={opt.hint}
                onClick={() => void support.changeLogLevel(opt.value)}
              >
                {opt.label}
              </Button>
            ))}
          </div>
          <p className="text-xs text-muted-foreground mt-2">
            {LOG_LEVEL_OPTIONS.find((opt) => opt.value === support.logLevel)?.hint ?? ""}
          </p>
        </div>
        <div className="bg-muted/50 rounded-lg p-3 flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="w-fit"
            onClick={() => void support.copyLogTail()}
          >
            Copy log tail
          </Button>
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="w-fit"
            onClick={() => void support.copyTriagePrompt()}
          >
            Copy agent prompt
          </Button>
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="w-fit"
            onClick={() => void support.copyLogPath()}
          >
            Copy log path
          </Button>
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="w-fit"
            onClick={() => void support.revealLog()}
          >
            Reveal log file
          </Button>
          {support.bundleMessage ? (
            <span className="text-xs text-muted-foreground">{support.bundleMessage}</span>
          ) : null}
          {support.logMessage ? (
            <span className="text-xs text-muted-foreground">{support.logMessage}</span>
          ) : null}
        </div>
      </section>
      <ResetAllSettingsSection onResetComplete={() => setUsageHistorySectionKey((k) => k + 1)} />
      <section>
        <h3 className="text-lg font-semibold mb-0">Account Identity</h3>
        <p className="text-sm text-muted-foreground mb-2">
          Show account email beside plan badges
        </p>
        <label className="flex items-center gap-2 text-sm select-none text-foreground">
          <Checkbox
            checked={showAccountIdentity}
            onCheckedChange={(checked) => onShowAccountIdentityChange(checked === true)}
          />
          Show account identity
        </label>
      </section>
      <section>
        <h3 className="text-lg font-semibold mb-0">Usage Alerts</h3>
        <p className="text-sm text-muted-foreground mb-2">
          Get notified when your primary quota is low or on pace to run out before reset
        </p>
        <label className="flex items-center gap-2 text-sm select-none text-foreground">
          <Checkbox
            checked={usageAlertEnabled}
            onCheckedChange={(checked) => onUsageAlertEnabledChange(checked === true)}
          />
          Enable usage alerts
        </label>

        {usageAlertEnabled && (
          <div className="mt-2 space-y-2">
            <label className="flex items-center gap-2 text-sm select-none text-foreground">
              <Checkbox
                checked={usagePaceAlertEnabled}
                onCheckedChange={(checked) => onUsagePaceAlertEnabledChange(checked === true)}
              />
              Warn when on pace to run out before reset
            </label>
            <label className="flex items-center gap-2 text-sm select-none text-foreground">
              <Checkbox
                checked={usageSpikeAlertEnabled}
                onCheckedChange={(checked) => onUsageSpikeAlertEnabledChange(checked === true)}
              />
              Notify when 7-day estimated spend jumps vs prior 7 days
            </label>
            {usageSpikeAlertEnabled ? (
              <SettingsRadioGroup className="flex gap-1" label="Spend spike threshold">
                {([25, 50, 100] as const).map((pct) => (
                  <Button
                    key={pct}
                    type="button"
                    role="radio"
                    aria-checked={usageSpikeAlertThresholdPct === pct}
                    tabIndex={usageSpikeAlertThresholdPct === pct ? 0 : -1}
                    variant={usageSpikeAlertThresholdPct === pct ? "default" : "outline"}
                    size="sm"
                    className="flex-1"
                    onClick={() => onUsageSpikeAlertThresholdPctChange(pct)}
                  >
                    {pct}%
                  </Button>
                ))}
              </SettingsRadioGroup>
            ) : null}
            <div className="bg-muted/50 rounded-lg p-1">
              <SettingsRadioGroup className="flex gap-1" label="Usage alert threshold">
                {USAGE_ALERT_THRESHOLD_OPTIONS.map((option) => {
                  const isActive = option.value === usageAlertThreshold
                  return (
                    <Button
                      key={String(option.value)}
                      type="button"
                      role="radio"
                      aria-checked={isActive}
                      tabIndex={isActive ? 0 : -1}
                      variant={isActive ? "default" : "outline"}
                      size="sm"
                      className="flex-1"
                      onClick={() => onUsageAlertThresholdChange(option.value)}
                    >
                      {option.label}
                    </Button>
                  )
                })}
              </SettingsRadioGroup>
            </div>

            {usageAlertThreshold === "custom" && (
              <div className="flex items-center justify-between gap-3">
                <label htmlFor={alertThresholdId} className="text-sm text-muted-foreground">Custom threshold (%)</label>
                <input
                  id={alertThresholdId}
                  type="number"
                  min={1}
                  max={99}
                  value={customUsageAlertThreshold ?? ""}
                  onChange={(e) => {
                    const raw = e.target.value
                    const next = raw === "" ? null : Number.parseInt(raw, 10)
                    if (next == null) {
                      onUsageAlertCustomThresholdChange(null)
                      return
                    }
                    if (!Number.isFinite(next)) {
                      onUsageAlertCustomThresholdChange(null)
                      return
                    }
                    onUsageAlertCustomThresholdChange(Math.max(1, Math.min(99, next)))
                  }}
                  className="flex h-9 w-20 rounded-md border border-input bg-transparent px-3 py-1 text-sm shadow-sm"
                />
              </div>
            )}

            <div className="flex items-center justify-between gap-3">
              <label htmlFor={alertSoundId} className="text-sm text-muted-foreground">Sound</label>
              <select
                id={alertSoundId}
                value={usageAlertSound}
                onChange={(e) => onUsageAlertSoundChange(e.target.value as UsageAlertSound)}
                className="flex h-9 w-full rounded-md border border-input bg-transparent px-3 py-1 text-sm shadow-sm"
              >
                {USAGE_ALERT_SOUND_OPTIONS.map((option) => (
                  <option key={option.value} value={option.value}>
                    {option.label}
                  </option>
                ))}
              </select>
            </div>
            <p className="text-xs text-muted-foreground">
              Notifications use the OS tray/center (Linux: top bar; Windows: Action Center).
              Pop-up banners and volume depend on system notification settings. QuotaBar also
              plays the selected alert sound when supported (paplay on Linux, SystemSounds on
              Windows, afplay on macOS).
            </p>

            <Button
              type="button"
              className="w-full"
              onClick={alertTest.send}
            >
              Send Test Notification
            </Button>
            <p role="status" className="text-xs text-muted-foreground empty:sr-only">
              {alertTest.message && !alertTest.message.error ? alertTest.message.text : null}
            </p>
            {alertTest.message?.error ? (
              <p role="alert" className="text-xs text-destructive">{alertTest.message.text}</p>
            ) : null}
          </div>
        )}
      </section>
      </>
      ) : null}
      {showModernSection("providers") ? (
      <section>
        <h3 className="text-lg font-semibold mb-0">Plugins</h3>
        <p className="text-sm text-muted-foreground mb-2">
          Your AI coding lineup
        </p>
        <div className="bg-muted/50 rounded-lg p-1 space-y-1">
          {shouldApplyProviderAccountDevMock() ? (
            <div className="rounded-md border border-amber-500/40 bg-amber-500/10 px-3 py-2 text-xs text-amber-950 dark:text-amber-100 m-1">
              <span className="font-medium">Dev server</span>: <code className="font-mono">VITE_PROVIDER_ACCOUNT_DEV_MOCK</code>{" "}
              is set in the environment (shell command or <code className="font-mono">.env</code>). Add account / Set
              credentials saves mock tokens only. Remove it and restart dev to store pasted credentials.
            </div>
          ) : null}
          <DndContext
            sensors={accounts.sensors}
            collisionDetection={closestCenter}
            onDragEnd={accounts.handleDragEnd}
          >
            <SortableContext
              items={plugins.map((p) => p.id)}
              strategy={verticalListSortingStrategy}
            >
              {plugins.map((plugin) => (
                <SortablePluginItem
                  key={plugin.id}
                  plugin={plugin}
                  onToggle={onToggle}
                  onTrayLineToggle={onTrayLineToggle}
                  onAddAccount={accounts.openAdd}
                  onUpdateCredentials={accounts.openCredentials}
                  onRenameAccount={accounts.openRename}
                  onRemoveAccount={accounts.askToRemove}
                  cursorRequestsLineAvailable={cursorRequestsLineAvailable}
                  accountFormSlot={
                    <AccountFormSlot accounts={accounts} pluginId={plugin.id} />
                  }
                />
              ))}
            </SortableContext>
          </DndContext>
        </div>
      </section>
      ) : null}
      <RemoveAccountDialog accounts={accounts} />
      <TrayReadoutDialog
        dialog={tray.dialog}
        plugins={plugins}
        onClose={tray.close}
        onApply={(pluginId, lineLabel, nextStyle) => {
          onSetTrayReadout(pluginId, lineLabel);
          if (nextStyle !== menubarIconStyle) onMenubarIconStyleChange(nextStyle);
          tray.close();
        }}
      />
    </div>
  );
}
