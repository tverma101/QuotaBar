import type { CSSProperties, ReactNode } from "react"
import { ChevronLeft, RotateCcw } from "lucide-react"
import { cn } from "@/lib/utils"

/**
 * Small building blocks for the Modern layout, matching the macOS panel:
 * a 44 px navigation bar, inset grouped cards, small switches and
 * monochrome provider glyphs.
 */

export function NavBar({
  title,
  onBack,
  onReset,
  resetControl,
  resetLabel = "Reset to Default",
}: {
  title: string
  onBack: () => void
  onReset?: () => void
  resetControl?: ReactNode
  resetLabel?: string
}) {
  return (
    <header className="relative flex h-11 shrink-0 items-center justify-center border-b border-[var(--panel-rule)] bg-chrome px-3">
      <RoundButton className="absolute left-3" label="Back" onClick={onBack}>
        <ChevronLeft className="size-[18px]" strokeWidth={2.25} />
      </RoundButton>
      <h2 data-panel-screen-title tabIndex={-1} className="max-w-[200px] truncate text-[13px] font-bold outline-none">{title}</h2>
      {onReset ? (
        <RoundButton className="absolute right-3" label={resetLabel} onClick={onReset}>
          <RotateCcw className="size-[15px]" strokeWidth={2.25} />
        </RoundButton>
      ) : null}
      {resetControl ? <div className="absolute right-3">{resetControl}</div> : null}
    </header>
  )
}

export function RoundButton({
  label,
  onClick,
  className,
  focusKey,
  children,
}: {
  label: string
  onClick: () => void
  className?: string
  /** Where focus returns after leaving the screen this opens. */
  focusKey?: string
  children: ReactNode
}) {
  return (
    <button
      type="button"
      aria-label={label}
      data-panel-focus-key={focusKey}
      onClick={onClick}
      className={cn(
        "modern-control flex size-7 items-center justify-center text-foreground/90",
        className,
      )}
    >
      {children}
    </button>
  )
}

export function MacSwitch({
  checked,
  onCheckedChange,
  label,
  disabled,
  compact,
  className,
}: {
  checked: boolean
  onCheckedChange: (checked: boolean) => void
  label: string
  disabled?: boolean
  compact?: boolean
  className?: string
}) {
  return (
    <button
      type="button"
      role="switch"
      aria-checked={checked}
      aria-label={label}
      disabled={disabled}
      onClick={(event) => {
        event.stopPropagation()
        onCheckedChange(!checked)
      }}
      className={cn(
        "relative shrink-0 rounded-full outline-none transition-colors duration-150 focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-40",
        compact ? "h-[16px] w-[28px]" : "h-[18px] w-[32px]",
        checked ? "bg-switch-on" : "bg-switch-off",
        className,
      )}
    >
      <span
        aria-hidden
        className={cn(
          "absolute top-1/2 -translate-y-1/2 rounded-full shadow-[0_1px_2px_rgba(0,0,0,0.25)] transition-[left,background-color] duration-150",
          compact ? "size-[12px]" : "size-[14px]",
          checked
            ? cn("bg-[var(--switch-knob-on)]", compact ? "left-[14px]" : "left-[16px]")
            : "left-[2px] bg-[var(--switch-knob)]",
        )}
      />
    </button>
  )
}

export function GroupCard({
  children,
  className,
  style,
}: {
  children: ReactNode
  className?: string
  style?: CSSProperties
}) {
  return (
    <div className={cn("modern-group-card rounded-[14px] bg-card", className)} style={style}>
      {children}
    </div>
  )
}

export function SectionHeader({ children, className }: { children: ReactNode; className?: string }) {
  return (
    <h3 className={cn("px-2 pb-1.5 font-mono text-[9.5px] font-semibold uppercase tracking-[0.9px] text-muted-foreground", className)}>
      {children}
    </h3>
  )
}

/** Provider icon drawn as a single-color glyph (macOS template image) via a CSS mask. */
export function ProviderGlyph({
  iconUrl,
  size = 16,
  className,
}: {
  iconUrl?: string
  size?: number
  className?: string
}) {
  if (!iconUrl) {
    return <span aria-hidden className={cn("shrink-0 rounded-[3px] bg-current opacity-60", className)} style={{ width: size, height: size }} />
  }
  const mask = `url("${iconUrl}") center / contain no-repeat`
  return (
    <span
      aria-hidden
      className={cn("shrink-0 bg-current", className)}
      style={{ width: size, height: size, mask, WebkitMask: mask }}
    />
  )
}

/** macOS "line.3.horizontal" drag handle. */
export function GripLines({ className }: { className?: string }) {
  return (
    <svg viewBox="0 0 16 16" aria-hidden className={cn("size-4 text-grip", className)}>
      <path d="M2.5 4.5h11M2.5 8h11M2.5 11.5h11" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
    </svg>
  )
}
