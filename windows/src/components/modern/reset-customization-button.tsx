import { AlertDialog } from "@base-ui/react/alert-dialog"
import { RotateCcw } from "lucide-react"

export function ResetCustomizationButton({ onReset, providerName }: { onReset: () => void; providerName?: string }) {
  const label = providerName ? `Reset ${providerName} Customization` : "Reset All Customization"
  return (
    <AlertDialog.Root>
      <AlertDialog.Trigger className="grid size-7 place-items-center rounded-full bg-control text-foreground/90 hover:bg-control-hover focus-visible:ring-2 focus-visible:ring-ring"
        aria-label={label}>
        <RotateCcw className="size-4" aria-hidden="true" />
      </AlertDialog.Trigger>
      <AlertDialog.Portal>
        <AlertDialog.Backdrop className="fixed inset-0 z-50 bg-black/40" />
        <AlertDialog.Popup className="fixed left-1/2 top-1/2 z-50 w-[calc(100%-2rem)] max-w-xs -translate-x-1/2 -translate-y-1/2 space-y-3 rounded-xl border bg-popover p-4 text-popover-foreground shadow-lg">
          <AlertDialog.Title className="text-sm font-semibold">{label}?</AlertDialog.Title>
          <AlertDialog.Description className="text-xs text-muted-foreground">
            {providerName ? "Restores the default metrics, order, and tray pins for this account. You can undo this change."
              : "Restores the default providers, metrics, order, and tray pins. Saved accounts and credentials are kept."}
          </AlertDialog.Description>
          <div className="flex justify-end gap-2 text-xs">
            <AlertDialog.Close className="rounded-md border px-3 py-1.5">Cancel</AlertDialog.Close>
            <AlertDialog.Close className="rounded-md bg-destructive px-3 py-1.5 text-white" onClick={onReset}>{providerName ? "Reset account" : "Reset All"}</AlertDialog.Close>
          </div>
        </AlertDialog.Popup>
      </AlertDialog.Portal>
    </AlertDialog.Root>
  )
}
