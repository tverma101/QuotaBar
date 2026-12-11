export const PANEL_STYLES = ["offset", "outlined", "ruled", "flat", "soft"] as const
export const SHADOW_COLORS = ["lime", "mono", "cobalt", "violet", "mint", "amber"] as const

export type PanelStyle = typeof PANEL_STYLES[number]
export type ShadowColor = typeof SHADOW_COLORS[number]
export type ModernAppearance = { panelStyle: PanelStyle; shadowColor: ShadowColor }

export const DEFAULT_MODERN_APPEARANCE: ModernAppearance = { panelStyle: "offset", shadowColor: "lime" }

export function normalizeModernAppearance(raw: unknown): ModernAppearance {
  if (!raw || typeof raw !== "object") return { ...DEFAULT_MODERN_APPEARANCE }
  const { panelStyle, shadowColor } = raw as Partial<ModernAppearance>
  return {
    panelStyle: PANEL_STYLES.find((style) => style === panelStyle) ?? DEFAULT_MODERN_APPEARANCE.panelStyle,
    shadowColor: SHADOW_COLORS.find((color) => color === shadowColor) ?? DEFAULT_MODERN_APPEARANCE.shadowColor,
  }
}
