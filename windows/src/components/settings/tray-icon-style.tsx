import { useState } from "react"
import { useTranslation } from "react-i18next"
import { ProviderIcon } from "@/components/provider-icon"
import { SettingsRadioGroup } from "@/components/settings/settings-radio-group"
import type { TrayReadoutDialogState } from "@/components/tray-readout-dialog"
import { Button } from "@/components/ui/button"
import type { SettingsPluginState } from "@/hooks/app/use-settings-plugin-list"
import type { TraySettingsPreview } from "@/hooks/app/use-tray-icon"
import { useTranslatedSettingsOptions } from "@/hooks/use-translated-settings-options"
import { parseMetricId } from "@/lib/metric-id"
import type { MenubarIconStyle } from "@/lib/settings"
import { getBarFillLayout } from "@/lib/tray-bars-icon"
import { getTrayIconSizePx } from "@/lib/tray-icon-size"
import type { TrayPrimaryBar } from "@/lib/tray-primary-progress"
import { defaultTrayReadoutLine, defaultTrayReadoutPluginId, shouldOpenTrayReadoutDialog } from "@/lib/tray-readout-pick"
import { cn } from "@/lib/utils"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

function trayBarPrimaryFraction(bar: TrayPrimaryBar | undefined): number {
  return bar?.items[0]?.fraction ?? 0;
}

const TRAY_PREVIEW_SIZE_PX = getTrayIconSizePx(1);
/** Style picker uses a mid fill so pie / logo-fill / full logo don't all look identical at 90%+ remaining. */
const TRAY_STYLE_DEMO_FRACTION = 0.62;

const PREVIEW_BAR_TRACK_PX = 20;

function getPreviewBarLayout(fraction: number): { fillPercent: number; remainderPercent: number } {
  const { fillW, remainderDrawW } = getBarFillLayout(PREVIEW_BAR_TRACK_PX, fraction);
  return {
    fillPercent: (fillW / PREVIEW_BAR_TRACK_PX) * 100,
    remainderPercent: (remainderDrawW / PREVIEW_BAR_TRACK_PX) * 100,
  };
}

function ProviderIconMask({
  iconUrl,
  isActive,
  sizePx,
  className,
}: {
  iconUrl?: string;
  isActive: boolean;
  sizePx: number;
  className?: string;
}) {
  return (
    <ProviderIcon
      iconUrl={iconUrl}
      isActive={isActive}
      sizePx={sizePx}
      className={className}
    />
  );
}

function ProviderLogoFillPreview({
  iconUrl,
  fraction,
  isActive,
  sizePx,
}: {
  iconUrl?: string;
  fraction: number;
  isActive: boolean;
  sizePx: number;
}) {
  const clamped = Math.max(0, Math.min(1, Number.isFinite(fraction) ? fraction : 0));
  return (
    <span
      aria-hidden
      className="relative inline-block shrink-0"
      style={{ width: `${sizePx}px`, height: `${sizePx}px` }}
    >
      <ProviderIconMask
        iconUrl={iconUrl}
        isActive={isActive}
        sizePx={sizePx}
        className="opacity-20"
      />
      <span
        aria-hidden
        className="absolute inset-0 overflow-hidden"
        style={{
          top: "auto",
          height: `${clamped * 100}%`,
        }}
      >
        <ProviderIconMask
          iconUrl={iconUrl}
          isActive={isActive}
          sizePx={sizePx}
          className="absolute bottom-0 left-0"
        />
      </span>
    </span>
  );
}

function makePiePolygonClipPath(fraction: number): string {
  const clamped = Math.max(0, Math.min(1, Number.isFinite(fraction) ? fraction : 0));
  if (clamped <= 0) return "polygon(50% 50%, 50% 50%, 50% 50%)";
  if (clamped >= 1) return "inset(0)";

  const points = ["50% 50%", "50% -22%"];
  const steps = Math.max(2, Math.ceil(clamped * 16));
  for (let i = 1; i <= steps; i += 1) {
    const angle = -90 + (360 * clamped * i) / steps;
    const radians = (angle * Math.PI) / 180;
    const x = 50 + Math.cos(radians) * 72;
    const y = 50 + Math.sin(radians) * 72;
    points.push(`${x.toFixed(2)}% ${y.toFixed(2)}%`);
  }
  return `polygon(${points.join(", ")})`;
}

function ProviderLogoPiePreview({
  iconUrl,
  fraction,
  isActive,
  sizePx,
}: {
  iconUrl?: string;
  fraction: number;
  isActive: boolean;
  sizePx: number;
}) {
  const clipPath = makePiePolygonClipPath(fraction);
  return (
    <span
      aria-hidden
      className="relative inline-block shrink-0"
      style={{ width: `${sizePx}px`, height: `${sizePx}px` }}
    >
      <ProviderIconMask
        iconUrl={iconUrl}
        isActive={isActive}
        sizePx={sizePx}
        className="opacity-20"
      />
      <span
        aria-hidden
        className="absolute inset-0 overflow-hidden"
        style={{ clipPath }}
      >
        <ProviderIconMask iconUrl={iconUrl} isActive={isActive} sizePx={sizePx} />
      </span>
    </span>
  );
}

function MenubarIconStylePreview({
  style,
  isActive,
  traySettingsPreview,
}: {
  style: MenubarIconStyle;
  isActive: boolean;
  traySettingsPreview: TraySettingsPreview;
}) {
  const textClass = isActive ? "text-primary-foreground" : "text-foreground";

  if (style === "provider") {
    return (
      <div className="inline-flex items-center gap-0.5">
        <ProviderIconMask
          iconUrl={traySettingsPreview.providerIconUrl}
          isActive={isActive}
          sizePx={TRAY_PREVIEW_SIZE_PX}
        />
        <span className={cn("text-[12px] font-semibold tabular-nums leading-none", textClass)}>
          {traySettingsPreview.providerPercentText}
        </span>
      </div>
    );
  }

  if (style === "bars") {
    const trackClass = isActive ? "bg-primary-foreground/15" : "bg-foreground/15";
    const remainderClass = isActive ? "bg-primary-foreground/20" : "bg-foreground/15";
    const fillClass = isActive ? "bg-primary-foreground" : "bg-foreground";
    const fractions = traySettingsPreview.bars.length > 0
      ? traySettingsPreview.bars.map((b) => trayBarPrimaryFraction(b))
      : [0.83, 0.7, 0.56];

    return (
      <div className="flex items-center">
        <div className="flex flex-col gap-0.5 w-5">
          {fractions.map((fraction, i) => {
            const { fillPercent, remainderPercent } = getPreviewBarLayout(fraction);
            return (
              <div key={i} className={cn("relative h-1 rounded-sm", trackClass)}>
                {remainderPercent > 0 && (
                  <span
                    aria-hidden
                    className={remainderClass}
                    style={{
                      position: "absolute",
                      right: 0,
                      top: 0,
                      bottom: 0,
                      width: `${remainderPercent}%`,
                      borderRadius: "1px 2px 2px 1px",
                    }}
                  />
                )}
                <div
                  className={cn("h-1", fillClass)}
                  style={{ width: `${fillPercent}%`, borderRadius: "2px 1px 1px 2px" }}
                />
              </div>
            );
          })}
        </div>
      </div>
    );
  }

  if (style === "logoBar") {
    return (
      <ProviderLogoFillPreview
        iconUrl={traySettingsPreview.providerIconUrl}
        fraction={TRAY_STYLE_DEMO_FRACTION}
        isActive={isActive}
        sizePx={TRAY_PREVIEW_SIZE_PX}
      />
    );
  }

  if (style === "logoGrid") {
    const bars = traySettingsPreview.bars.length > 0 ? traySettingsPreview.bars.slice(0, 4) : traySettingsPreview.providerBars.slice(0, 4);
    const items = bars.length > 0 ? bars : [{ id: "placeholder", items: [{ label: "Usage", fraction: 0.72 }] }];
    return (
      <div className="grid grid-cols-2 gap-0.5">
        {items.map((bar) => (
          <ProviderLogoFillPreview
            key={bar.id}
            iconUrl={traySettingsPreview.providerIconUrls[bar.id] ?? traySettingsPreview.providerIconUrl}
            fraction={TRAY_STYLE_DEMO_FRACTION}
            isActive={isActive}
            sizePx={Math.max(9, Math.round(TRAY_PREVIEW_SIZE_PX * 0.48))}
          />
        ))}
      </div>
    );
  }

  if (style === "donut") {
    return (
      <ProviderLogoPiePreview
        iconUrl={traySettingsPreview.providerIconUrl}
        fraction={TRAY_STYLE_DEMO_FRACTION}
        isActive={isActive}
        sizePx={TRAY_PREVIEW_SIZE_PX}
      />
    );
  }

  return null;
}

export function TrayIconStylePicker({
  value,
  onPick,
  traySettingsPreview,
}: {
  value: MenubarIconStyle
  onPick: (style: MenubarIconStyle) => void
  traySettingsPreview: TraySettingsPreview
}) {
  const { t } = useTranslation()
  const { menubarIconOptions } = useTranslatedSettingsOptions()
  return (
          <SettingsRadioGroup className="tray-style-picker flex gap-1" label={t("settings.trayIcon.aria")} activation="manual">
            {menubarIconOptions.map((option) => {
              const isActive = option.value === value;
              return (
                <Button
                  key={option.value}
                  type="button"
                  role="radio"
                  aria-label={option.label}
                  aria-checked={isActive}
                  tabIndex={isActive ? 0 : -1}
                  variant={isActive ? "default" : "outline"}
          size="sm"
          className="flex-1 h-auto min-h-14 flex flex-col items-center justify-center gap-1 px-1 py-2"
                  onClick={() => onPick(option.value)}
                >
                  <MenubarIconStylePreview
                    style={option.value}
                    isActive={isActive}
                    traySettingsPreview={traySettingsPreview}
                  />
          <span
            className={cn(
              "text-[10px] font-medium leading-none",
              isActive ? "text-primary-foreground/85" : "text-muted-foreground"
            )}
          >
            {option.label}
          </span>
                </Button>
              );
            })}
          </SettingsRadioGroup>
  )
}

/** Which provider and metric the tray follows, and the dialog that changes them. */
export function useTrayReadout({
  plugins,
  menubarIconStyle,
  onMenubarIconStyleChange,
  traySettingsPreview,
  usePins,
}: {
  plugins: SettingsPluginState[]
  menubarIconStyle: MenubarIconStyle
  onMenubarIconStyleChange: (style: MenubarIconStyle) => void
  traySettingsPreview: TraySettingsPreview
  /** Modern pins decide the metric; Classic uses each provider's selected tray line. */
  usePins: boolean
}) {
  const [dialog, setDialog] = useState<TrayReadoutDialogState | null>(null)
  const focusProviderId = useModernLayoutStore((state) => state.trayFocusProviderId)
  const pinnedMetricIds = useModernLayoutStore((state) => state.pinnedMetricIds)

  const readoutFor = (style: MenubarIconStyle): TrayReadoutDialogState | null => {
    if (!shouldOpenTrayReadoutDialog(style, plugins)) return null
    const pluginId = defaultTrayReadoutPluginId(plugins, focusProviderId ?? traySettingsPreview.providerBars[0]?.id)
    const plugin = plugins.find((item) => item.id === pluginId)
    if (!pluginId || !plugin) return null
    const pinned = pinnedMetricIds.map(parseMetricId)
      .find((item) => item?.pluginId === pluginId && plugin.trayReadoutLabels.includes(item.lineLabel))
    return {
      nextStyle: style,
      pluginId,
      lineLabel: usePins && pinned ? pinned.lineLabel : defaultTrayReadoutLine(plugin),
    }
  }

  return {
    dialog,
    current: readoutFor(menubarIconStyle),
    configure: () => setDialog(readoutFor(menubarIconStyle)),
    close: () => setDialog(null),
    pickStyle: (style: MenubarIconStyle) => {
      if (style === menubarIconStyle) return
      const readout = readoutFor(style)
      if (readout) setDialog(readout)
      else onMenubarIconStyleChange(style)
    },
  }
}
