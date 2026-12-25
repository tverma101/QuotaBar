import { useEffect, useState } from "react"
import { Dialog } from "@base-ui/react/dialog"
import { Button } from "@/components/ui/button"
import { cn } from "@/lib/utils"
import {
  defaultTrayReadoutLine,
  enabledTrayReadoutPlugins,
  type TrayReadoutPlugin,
} from "@/lib/tray-readout-pick"
import type { MenubarIconStyle } from "@/lib/settings"

export type TrayReadoutDialogState = {
  nextStyle: MenubarIconStyle
  pluginId: string
  lineLabel: string
}

type TrayReadoutDialogProps = {
  dialog: TrayReadoutDialogState | null
  plugins: TrayReadoutPlugin[]
  onClose: () => void
  onApply: (pluginId: string, lineLabel: string, nextStyle: MenubarIconStyle) => void
}

export function TrayReadoutDialog({ dialog, plugins, onClose, onApply }: TrayReadoutDialogProps) {
  const enabled = enabledTrayReadoutPlugins(plugins)
  const [pluginId, setPluginId] = useState(dialog?.pluginId ?? "")
  const [lineLabel, setLineLabel] = useState(dialog?.lineLabel ?? "")

  useEffect(() => {
    if (!dialog) return
    setPluginId(dialog.pluginId)
    setLineLabel(dialog.lineLabel)
  }, [dialog])

  if (!dialog) return null

  const selected = enabled.find((p) => p.id === pluginId) ?? enabled[0]
  const lines = selected?.trayReadoutLabels ?? []

  return (
    <Dialog.Root open onOpenChange={(open) => { if (!open) onClose() }}>
      <Dialog.Portal>
        <Dialog.Backdrop className="fixed inset-0 z-[100] bg-black/50" />
        <Dialog.Popup
          className="fixed left-1/2 top-1/2 z-[100] max-h-[90vh] w-[calc(100%-2rem)] max-w-md -translate-x-1/2 -translate-y-1/2 overflow-y-auto rounded-lg border border-border bg-card p-4 pt-5 shadow-lg"
        >
          <Dialog.Title className="text-base font-semibold leading-normal text-foreground">Tray readout</Dialog.Title>
          <Dialog.Description className="mb-3 mt-1 text-sm text-muted-foreground">
            Choose the provider and metric for your tray icon.
          </Dialog.Description>
        {enabled.length > 1 ? (
          <div className="mb-3">
            <p className="text-xs font-medium text-muted-foreground mb-1">Provider</p>
            <div
              className="flex flex-col gap-1 max-h-36 overflow-y-auto"
              role="radiogroup"
              aria-label="Tray provider"
            >
              {enabled.map((plugin) => (
                <label
                  key={plugin.id}
                  className={cn(
                    "flex items-center gap-2 rounded-md border px-2 py-1.5 text-left text-sm",
                    plugin.id === selected?.id ? "border-primary bg-primary/10" : "border-border hover:bg-muted/50",
                  )}
                >
                  <input
                    type="radio"
                    name="tray-readout-provider"
                    className="accent-primary"
                    checked={plugin.id === selected?.id}
                    onChange={() => {
                      setPluginId(plugin.id)
                      setLineLabel(defaultTrayReadoutLine(plugin))
                    }}
                  />
                  {plugin.name}
                </label>
              ))}
            </div>
          </div>
        ) : null}
        <div className="flex flex-col gap-2" role="radiogroup" aria-label="Tray metric">
          {lines.map((line) => (
            <label key={line} className="flex items-center gap-2 text-sm cursor-pointer select-none">
              <input
                type="radio"
                name="tray-readout-metric"
                className="accent-primary"
                checked={lineLabel === line}
                onChange={() => setLineLabel(line)}
              />
              <span>{line}</span>
            </label>
          ))}
        </div>
        <div className="flex justify-end gap-2 mt-4">
          <Dialog.Close render={<Button type="button" variant="outline" size="sm" />}>
            Cancel
          </Dialog.Close>
          <Button
            type="button"
            size="sm"
            disabled={!selected || !lines.includes(lineLabel)}
            onClick={() => {
              if (!selected || !lines.includes(lineLabel)) return
              onApply(selected.id, lineLabel, dialog.nextStyle)
            }}
          >
            Apply
          </Button>
        </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  )
}
