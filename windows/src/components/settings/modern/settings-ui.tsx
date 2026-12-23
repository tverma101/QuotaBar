import type { ReactNode } from "react"
import { Menu } from "@base-ui/react/menu"
import { ChevronRight, ChevronsUpDown, type LucideIcon } from "lucide-react"
import { GroupCard, MacSwitch, SectionHeader } from "@/components/modern/mac-ui"
import { cn } from "@/lib/utils"

/*
 * Building blocks for the Modern Settings pages, matching SettingsComponents.swift on the Mac:
 * a small caption over a card of rows, with each control on its row's trailing edge.
 */

export function SettingsGroup({ title, children }: { title?: string; children: ReactNode }) {
  return (
    <section>
      {title ? <SectionHeader>{title}</SectionHeader> : null}
      <GroupCard className="py-0.5">{children}</GroupCard>
    </section>
  )
}

export function SettingsRow({ label, children }: { label: ReactNode; children: ReactNode }) {
  return (
    <div className="settings-row flex items-center justify-between gap-2.5 px-3 text-[13px]">
      <span className="min-w-0">{label}</span>
      {children}
    </div>
  )
}

export function SettingsSwitchRow({
  label,
  checked,
  disabled,
  onChange,
}: {
  label: string
  checked: boolean
  disabled?: boolean
  onChange: (checked: boolean) => void
}) {
  return (
    <SettingsRow label={label}>
      <MacSwitch compact checked={checked} disabled={disabled} label={label} onCheckedChange={onChange} />
    </SettingsRow>
  )
}

export function SettingsSelectRow<Value extends string | number>({
  label,
  value,
  options,
  onChange,
}: {
  label: string
  value: Value
  options: readonly { value: Value; label: string }[]
  onChange: (value: Value) => void
}) {
  return (
    <SettingsRow label={label}>
      <span className="modern-control relative inline-flex max-w-[60%] shrink-0">
        <select
          aria-label={label}
          className="modern-select"
          value={String(value)}
          onChange={(event) => {
            const next = options.find((option) => String(option.value) === event.target.value)
            if (next) onChange(next.value)
          }}
        >
          {options.map((option) => (
            <option key={String(option.value)} value={String(option.value)}>{option.label}</option>
          ))}
        </select>
        <ChevronsUpDown aria-hidden className="pointer-events-none absolute right-1.5 top-1/2 size-2.5 -translate-y-1/2 text-muted-foreground" />
      </span>
    </SettingsRow>
  )
}

export function SettingsCaption({ children }: { children: ReactNode }) {
  return <p className="-mt-0.5 px-3 pb-2 text-[10.5px] leading-snug text-muted-foreground">{children}</p>
}

/** An action's outcome. Errors interrupt screen readers; confirmations wait their turn. */
export function SettingsNotice({ children, error = false }: { children?: ReactNode; error?: boolean }) {
  if (!children) return null
  return (
    <p role={error ? "alert" : "status"}
      className={cn("break-words px-3 pb-2 text-[10.5px] leading-snug", error ? "text-destructive" : "text-muted-foreground")}>
      {children}
    </p>
  )
}

export function SettingsButton({
  children,
  destructive = false,
  disabled,
  focusKey,
  onClick,
}: {
  children: ReactNode
  destructive?: boolean
  disabled?: boolean
  focusKey?: string
  onClick: () => void
}) {
  return (
    <div className="settings-row px-3">
      <button type="button" disabled={disabled} onClick={onClick} data-panel-focus-key={focusKey}
        className={cn("modern-control modern-button w-full", destructive && "text-destructive")}>
        {children}
      </button>
    </div>
  )
}

export type SettingsMenuItem = { label: string; onSelect: () => void; destructive?: boolean }

/** A popup of actions. `children` is the trigger's face. */
export function SettingsMenu({
  label,
  items,
  className,
  children,
}: {
  label: string
  items: SettingsMenuItem[]
  className?: string
  children: ReactNode
}) {
  return (
    <Menu.Root>
      <Menu.Trigger aria-label={label} className={className}>{children}</Menu.Trigger>
      <Menu.Portal>
        <Menu.Positioner className="z-[90]" sideOffset={4} align="end">
          <Menu.Popup className="max-h-[min(20rem,var(--available-height))] min-w-36 overflow-y-auto rounded-lg border border-border bg-popover p-1 text-[13px] text-popover-foreground shadow-lg outline-none!">
            {items.map((item) => (
              <Menu.Item key={item.label} onClick={item.onSelect}
                className={cn(
                  "cursor-default rounded-md px-2 py-1 outline-none! data-[highlighted]:bg-accent data-[highlighted]:text-accent-foreground",
                  item.destructive && "text-destructive data-[highlighted]:text-destructive",
                )}>
                {item.label}
              </Menu.Item>
            ))}
          </Menu.Popup>
        </Menu.Positioner>
      </Menu.Portal>
    </Menu.Root>
  )
}

/** Opens one group of settings. */
export function SettingsPageRow({
  icon: Icon,
  title,
  subtitle,
  focusKey,
  onOpen,
}: {
  icon: LucideIcon
  title: string
  subtitle: string
  focusKey: string
  onOpen: () => void
}) {
  return (
    <button type="button" onClick={onOpen} data-panel-focus-key={focusKey} aria-label={title}
      className="settings-row flex w-full items-center gap-2.5 text-left outline-none focus-visible:ring-2 focus-visible:ring-ring">
      <Icon aria-hidden className="size-[18px] shrink-0" strokeWidth={1.75} />
      <span className="min-w-0 flex-1">
        <span className="block truncate text-[15px] font-semibold leading-tight">{title}</span>
        <span className="block truncate text-[10.5px] text-muted-foreground">{subtitle}</span>
      </span>
      <ChevronRight aria-hidden className="size-3.5 shrink-0 text-muted-foreground/70" strokeWidth={2.5} />
    </button>
  )
}
