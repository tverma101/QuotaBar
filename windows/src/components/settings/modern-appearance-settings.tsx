import { useState } from "react"
import { GroupCard, MacSwitch, SectionHeader } from "@/components/modern/mac-ui"
import { PANEL_STYLES, SHADOW_COLORS, type ModernAppearance } from "@/lib/modern-appearance"
import { saveModernAppearance } from "@/lib/settings"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

const fieldClass = "min-w-0 rounded-[5px] border border-hairline bg-chrome px-2 py-1 capitalize focus-visible:ring-2 focus-visible:ring-ring"

export function ModernAppearanceSettings() {
  const appearance = useAppPreferencesStore((state) => state.modernAppearance)
  const setAppearance = useAppPreferencesStore((state) => state.setModernAppearance)
  const theme = useAppPreferencesStore((state) => state.themeMode)
  const [message, setMessage] = useState("")

  function change(next: ModernAppearance) {
    setAppearance(next)
    setMessage("")
    void saveModernAppearance(next).catch((error) => {
      console.error("Failed to save panel appearance:", error)
      setMessage("Could not save the panel appearance.")
    })
  }

  return (
    <section>
      <SectionHeader>Panel Appearance</SectionHeader>
      <GroupCard className="divide-y divide-hairline px-3">
        <label className="flex items-center justify-between gap-3 py-2 text-sm">
          Panel Style
          <select className={fieldClass} value={appearance.panelStyle} onChange={(event) => {
            const panelStyle = PANEL_STYLES.find((style) => style === event.target.value)
            if (panelStyle) change({ ...appearance, panelStyle })
          }}>
            {PANEL_STYLES.map((style) => <option key={style} value={style}>{style[0].toUpperCase() + style.slice(1)}</option>)}
          </select>
        </label>
        {appearance.panelStyle === "offset" ? (
          <label className="flex items-center justify-between gap-3 py-2 text-sm">
            Shadow Color
            <select className={fieldClass} value={appearance.shadowColor} onChange={(event) => {
              const shadowColor = SHADOW_COLORS.find((color) => color === event.target.value)
              if (shadowColor) change({ ...appearance, shadowColor })
            }}>
              {SHADOW_COLORS.map((color) => <option key={color} value={color}>{color[0].toUpperCase() + color.slice(1)}</option>)}
            </select>
          </label>
        ) : null}
      </GroupCard>
      {theme === "glass" ? <p className="px-2 pt-2 text-xs text-muted-foreground">Glass takes precedence while it’s selected.</p> : null}
      <p role="status" className="px-2 pt-2 text-xs text-destructive empty:p-0">{message}</p>
    </section>
  )
}

export function CodexTrayVisibilitySetting() {
  const hidden = useModernLayoutStore((state) => state.suppressCodexTray === true)
  const setHidden = useModernLayoutStore((state) => state.setSuppressCodexTray)
  return (
    <section>
      <div className="flex items-center justify-between gap-3 pb-1">
        <span className="text-sm font-medium">Hide Codex from System Tray</span>
        <MacSwitch checked={hidden} label="Hide Codex from System Tray" onCheckedChange={setHidden} />
      </div>
      <p className="text-xs text-muted-foreground">Hides all Codex accounts from the tray and keeps their dashboard cards and pins.</p>
    </section>
  )
}
