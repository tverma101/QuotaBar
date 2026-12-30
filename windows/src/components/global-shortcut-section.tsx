import { useEffect, useRef, useState } from "react"
import { X } from "lucide-react"
import { cn } from "@/lib/utils"
import type { GlobalShortcut } from "@/lib/settings"
import { usePlatform } from "@/hooks/app/use-platform"

function primaryModifierLabel(platform: string | null): string {
  if (platform === "linux" || platform === "windows") return "Ctrl"
  return "Cmd"
}

// Convert internal shortcut format to display format
// e.g., "CommandOrControl+Shift+U" -> "Ctrl + Shift + U" (Windows and Linux) or "Cmd + Shift + U" (macOS)
function altLabel(platform: string | null): string {
  return platform === "linux" || platform === "windows" ? "Alt" : "Opt"
}

function formatShortcutForDisplay(shortcut: string, platform: string | null): string {
  const mod = primaryModifierLabel(platform)
  return shortcut
    .replace(/CommandOrControl/g, mod)
    .replace(/Command/g, mod)
    .replace(/Control/g, "Ctrl")
    .replace(/Option|Alt/g, altLabel(platform))
    .replace(/Super/g, platform === "windows" ? "Win" : "Super")
    .replace(/\+/g, " + ")
}

// Modifier codes (using event.code for reliable detection)
const MODIFIER_CODES = new Set([
  "MetaLeft", "MetaRight",
  "ControlLeft", "ControlRight",
  "AltLeft", "AltRight",
  "ShiftLeft", "ShiftRight",
])

// Normalize modifier code to base name
function normalizeModifierCode(code: string): string {
  if (code.startsWith("Meta")) return "Meta"
  if (code.startsWith("Control")) return "Control"
  if (code.startsWith("Alt")) return "Alt"
  if (code.startsWith("Shift")) return "Shift"
  return code
}

// Convert event.code to a display-friendly key name
function codeToDisplayKey(code: string): string {
  // Handle letter keys (KeyA -> A)
  if (code.startsWith("Key")) return code.slice(3)
  // Handle digit keys (Digit1 -> 1)
  if (code.startsWith("Digit")) return code.slice(5)
  // Handle numpad (Numpad1 -> Num1)
  if (code.startsWith("Numpad")) return "Num" + code.slice(6)
  // Handle special keys
  const specialKeys: Record<string, string> = {
    Space: "Space",
    Enter: "Enter",
    Backspace: "Backspace",
    Tab: "Tab",
    ArrowUp: "Up",
    ArrowDown: "Down",
    ArrowLeft: "Left",
    ArrowRight: "Right",
    Escape: "Esc",
    Delete: "Del",
    Insert: "Ins",
    Home: "Home",
    End: "End",
    PageUp: "PgUp",
    PageDown: "PgDn",
    BracketLeft: "[",
    BracketRight: "]",
    Backslash: "\\",
    Semicolon: ";",
    Quote: "'",
    Comma: ",",
    Period: ".",
    Slash: "/",
    Backquote: "`",
    Minus: "-",
    Equal: "=",
  }
  return specialKeys[code] || code
}

// Convert event.code to Tauri shortcut key format
function codeToTauriKey(code: string): string {
  if (code.startsWith("Key")) return code.slice(3)
  if (code.startsWith("Digit")) return code.slice(5)
  const specialKeys: Record<string, string> = {
    Space: "Space",
    Enter: "Enter",
    Backspace: "Backspace",
    Tab: "Tab",
    ArrowUp: "Up",
    ArrowDown: "Down",
    ArrowLeft: "Left",
    ArrowRight: "Right",
    Delete: "Delete",
    Insert: "Insert",
    Home: "Home",
    End: "End",
    PageUp: "PageUp",
    PageDown: "PageDown",
  }
  return specialKeys[code] || code
}

// Build shortcut array from currently pressed keys (modifiers + main key)
function buildShortcutFromCodes(
  codes: Set<string>,
  platform: string | null
): { display: string; tauri: string | null } {
  const modifiers: string[] = []
  const displayMods: string[] = []
  let mainCode: string | null = null
  const modLabel = primaryModifierLabel(platform)

  for (const code of codes) {
    if (MODIFIER_CODES.has(code)) {
      const normalized = normalizeModifierCode(code)
      if (normalized === "Meta" && (platform === "windows" || platform === "linux")) {
        // There, CommandOrControl means Ctrl; the Windows key is its own modifier.
        if (!modifiers.includes("Super")) {
          modifiers.push("Super")
          displayMods.push(platform === "windows" ? "Win" : "Super")
        }
      } else if (normalized === "Meta" || normalized === "Control") {
        if (!modifiers.includes("CommandOrControl")) {
          modifiers.push("CommandOrControl")
          displayMods.push(modLabel)
        }
      } else if (normalized === "Alt") {
        if (!modifiers.includes("Alt")) {
          modifiers.push("Alt")
          displayMods.push(altLabel(platform))
        }
      } else if (normalized === "Shift") {
        if (!modifiers.includes("Shift")) {
          modifiers.push("Shift")
          displayMods.push("Shift")
        }
      }
    } else {
      // Non-modifier key - use the last one pressed
      mainCode = code
    }
  }

  // Build display string
  const displayParts = [...displayMods]
  if (mainCode) {
    displayParts.push(codeToDisplayKey(mainCode))
  }
  const display = displayParts.join(" + ")

  // Build Tauri shortcut (only valid if we have at least one modifier AND a main key)
  let tauri: string | null = null
  if (modifiers.length > 0 && mainCode) {
    tauri = [...modifiers, codeToTauriKey(mainCode)].join("+")
  }

  return { display, tauri }
}

interface GlobalShortcutSectionProps {
  globalShortcut: GlobalShortcut
  onGlobalShortcutChange: (value: GlobalShortcut) => void | Promise<void>
}

/** The field that records, shows and clears the shortcut. `compact` fits a Modern settings row. */
export function ShortcutRecorder({
  globalShortcut,
  onGlobalShortcutChange,
  onError,
  compact = false,
}: GlobalShortcutSectionProps & { onError: (message: string | null) => void; compact?: boolean }) {
  const platform = usePlatform()
  const [isRecording, setIsRecording] = useState(false)
  const [saving, setSaving] = useState(false)
  const saveInProgress = useRef(false)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const restoreTriggerFocus = useRef(false)
  // Track pressed keys using event.code (physical key location)
  const pressedCodesRef = useRef<Set<string>>(new Set())
  const [pendingShortcut, setPendingShortcut] = useState<string | null>(null)
  const [pendingDisplay, setPendingDisplay] = useState<string>("")
  // Ref for the recording input to focus it properly
  const recordingRef = useRef<HTMLDivElement>(null)

  // Focus the recording element after it mounts
  useEffect(() => {
    if (isRecording && recordingRef.current) {
      // Small delay to ensure DOM is ready
      const timer = setTimeout(() => {
        recordingRef.current?.focus()
      }, 10)
      return () => clearTimeout(timer)
    }
  }, [isRecording])

  useEffect(() => {
    if (!isRecording && !saving && restoreTriggerFocus.current) {
      restoreTriggerFocus.current = false
      triggerRef.current?.focus()
    }
  }, [isRecording, saving])

  const commitShortcut = async (shortcut: GlobalShortcut) => {
    if (saveInProgress.current) return
    saveInProgress.current = true
    setSaving(true)
    onError(null)
    try {
      await onGlobalShortcutChange(shortcut)
    } catch (error) {
      onError(error instanceof Error ? error.message : String(error))
    } finally {
      saveInProgress.current = false
      setSaving(false)
    }
  }

  const startRecording = () => {
    onError(null)
    setIsRecording(true)
    pressedCodesRef.current = new Set()
    setPendingShortcut(null)
    setPendingDisplay("")
  }

  const stopRecording = () => {
    setIsRecording(false)
    pressedCodesRef.current = new Set()
    setPendingShortcut(null)
    setPendingDisplay("")
  }

  const handleKeyDown = (e: React.KeyboardEvent) => {
    e.preventDefault()
    e.stopPropagation()

    // Escape leaves the existing shortcut alone. Clear is a separate action.
    if (e.code === "Escape") {
      restoreTriggerFocus.current = true
      stopRecording()
      return
    }

    // Add this key code to the set
    pressedCodesRef.current.add(e.code)

    // Build shortcut from all currently pressed keys
    const { display, tauri } = buildShortcutFromCodes(pressedCodesRef.current, platform)
    setPendingDisplay(display)
    if (tauri) {
      setPendingShortcut(tauri)
    }
  }

  const handleKeyUp = (e: React.KeyboardEvent) => {
    e.preventDefault()
    e.stopPropagation()

    // Remove this key code from the ref
    pressedCodesRef.current.delete(e.code)

    // When all keys are released and we have a valid shortcut, save it
    if (pressedCodesRef.current.size === 0 && pendingShortcut) {
      restoreTriggerFocus.current = true
      void commitShortcut(pendingShortcut)
      stopRecording()
    }
  }

  const handleBlur = () => {
    // If user clicks away during recording, cancel without saving
    stopRecording()
  }

  // Display value logic
  const getDisplayValue = (): string => {
    if (isRecording) {
      if (pendingDisplay) return pendingDisplay
      return "Press keys..."
    }
    return globalShortcut ? formatShortcutForDisplay(globalShortcut, platform) : "Click to set"
  }

  const hasShortcut = globalShortcut !== null

  return isRecording ? (
      <div
        ref={recordingRef}
        tabIndex={0}
        role="textbox"
        aria-label="Press keys to record shortcut"
        onKeyDown={handleKeyDown}
        onKeyUp={handleKeyUp}
        onBlur={handleBlur}
        className={cn(
          compact ? "modern-field min-w-28 px-[9px] text-xs" : "w-full h-8 px-3 text-sm rounded-md border-2 border-primary bg-muted/50",
          "flex items-center outline-none",
          !pendingDisplay && "text-muted-foreground"
        )}
      >
        {getDisplayValue()}
      </div>
    ) : (
      <div className={compact ? "modern-field flex items-center text-xs" : "flex h-8 items-center rounded-md border bg-muted/50 text-sm"}>
        <button
          ref={triggerRef}
          type="button"
          disabled={saving}
          onClick={startRecording}
          className={cn(
            "h-full min-w-0 flex-1 text-left focus-visible:ring-2 focus-visible:ring-ring",
            compact ? "px-[9px] outline-none" : "rounded-md px-3 hover:bg-muted",
            !hasShortcut && "text-muted-foreground"
          )}
        >
          {getDisplayValue()}
        </button>
        {hasShortcut ? (
          <button
            type="button"
            disabled={saving}
            onClick={() => {
              restoreTriggerFocus.current = true
              void commitShortcut(null)
            }}
            className="mr-2 rounded p-0.5 text-muted-foreground hover:bg-background/50 hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
            aria-label="Clear shortcut"
          >
            <X className="h-3.5 w-3.5" />
          </button>
        ) : null}
      </div>
    )
}

export function GlobalShortcutSection({ globalShortcut, onGlobalShortcutChange }: GlobalShortcutSectionProps) {
  const [shortcutError, setShortcutError] = useState<string | null>(null)

  return (
    <section>
      <h3 className="text-lg font-semibold mb-0">Global Shortcut</h3>
      <p className="text-sm text-muted-foreground mb-2">
        Show or hide the panel from anywhere. On Windows and Linux, <strong>Ctrl</strong> is the
        main modifier; the Windows or Super key also works. On Wayland, some desktops block global
        shortcuts unless portal access is allowed.
      </p>
      <ShortcutRecorder globalShortcut={globalShortcut} onGlobalShortcutChange={onGlobalShortcutChange} onError={setShortcutError} />
      <p className="mt-2 text-xs text-muted-foreground">
        Press Escape to cancel recording, or use Clear shortcut to remove it. Example: Ctrl+Shift+O.
      </p>
      {shortcutError ? (
        <p role="alert" className="mt-1 text-xs text-destructive">{shortcutError}</p>
      ) : null}
    </section>
  )
}
