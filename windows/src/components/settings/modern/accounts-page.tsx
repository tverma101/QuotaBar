import { DndContext, closestCenter } from "@dnd-kit/core"
import { SortableContext, useSortable, verticalListSortingStrategy } from "@dnd-kit/sortable"
import { CSS } from "@dnd-kit/utilities"
import { isTauri } from "@tauri-apps/api/core"
import { Ellipsis } from "lucide-react"
import { GripLines, MacSwitch } from "@/components/modern/mac-ui"
import { AccountFormSlot, RemoveAccountDialog } from "@/components/settings/account-dialogs"
import { useCodexAutoReset } from "@/components/settings/codex-auto-reset-setting"
import {
  SettingsCaption, SettingsGroup, SettingsMenu, SettingsNotice, SettingsSwitchRow, type SettingsMenuItem,
} from "@/components/settings/modern/settings-ui"
import { useProviderAccounts, type ProviderAccounts } from "@/components/settings/use-provider-accounts"
import type { SettingsPluginState } from "@/hooks/app/use-settings-plugin-list"
import { supportsSavedCredentials } from "@/lib/provider-account-support"
import { cn } from "@/lib/utils"
import type { SettingsPageProps } from "@/pages/settings"

export function AccountsPage(props: SettingsPageProps) {
  const { plugins, onToggle } = props
  const accounts = useProviderAccounts(props)
  const providers = plugins.filter((plugin) => plugin.id === plugin.baseProviderId && plugin.id !== "mock")
  return (
    <>
      <SettingsGroup title="Accounts">
        <DndContext sensors={accounts.sensors} collisionDetection={closestCenter} onDragEnd={accounts.handleDragEnd}>
          <SortableContext items={plugins.map((plugin) => plugin.id)} strategy={verticalListSortingStrategy}>
            <ul className="mx-3 divide-y divide-hairline">
              {plugins.map((plugin) => (
                <AccountRow key={plugin.id} plugin={plugin} accounts={accounts} onToggle={onToggle}
                  providerName={providers.find((provider) => provider.id === plugin.baseProviderId)?.name ?? plugin.baseProviderId} />
              ))}
            </ul>
          </SortableContext>
        </DndContext>
        <div className="settings-row px-3">
          <SettingsMenu label="Add Account" className="modern-control modern-button w-full"
            items={providers.filter((provider) => supportsSavedCredentials(provider.id)).map((provider) => ({
              label: provider.name,
              onSelect: () => accounts.openAdd(provider.id, provider.id),
            }))}>
            Add Account…
          </SettingsMenu>
        </div>
        <SettingsNotice>{accounts.devMockSaveNotice}</SettingsNotice>
      </SettingsGroup>
      {isTauri() ? <CodexResetGroup /> : null}
      <RemoveAccountDialog accounts={accounts} />
    </>
  )
}

function AccountRow({ plugin, providerName, accounts, onToggle }: {
  plugin: SettingsPluginState
  providerName: string
  accounts: ProviderAccounts
  onToggle: (id: string) => void
}) {
  const { attributes, listeners, setNodeRef, transform, transition, isDragging } = useSortable({ id: plugin.id })
  const extraAccount = plugin.id !== plugin.baseProviderId
  const items: SettingsMenuItem[] = [
    ...(supportsSavedCredentials(plugin.baseProviderId)
      ? [{ label: "Set Credentials…", onSelect: () => accounts.openCredentials(plugin.id) }] : []),
    { label: "Rename…", onSelect: () => accounts.openRename(plugin.id) },
    ...(extraAccount ? [{ label: "Remove Account…", destructive: true, onSelect: () => accounts.askToRemove(plugin.id) }] : []),
  ]
  return (
    <li ref={setNodeRef} style={{ transform: CSS.Transform.toString(transform), transition }}
      className={cn("settings-row", isDragging && "relative z-10 bg-surface-hover shadow-lg")}>
      <div className="flex items-center gap-2.5">
        <button type="button" aria-label={`Reorder ${plugin.name}`} {...attributes} {...listeners}
          className="-m-1 shrink-0 cursor-grab touch-none p-1 active:cursor-grabbing">
          <GripLines />
        </button>
        <span className={cn("min-w-0 flex-1", !plugin.enabled && "opacity-45")}>
          <span className="block truncate text-[15px] font-semibold leading-tight">{plugin.name}</span>
          {extraAccount ? <span className="block truncate text-[10.5px] text-muted-foreground">{providerName}</span> : null}
        </span>
        {plugin.baseProviderId !== "mock" ? (
          <SettingsMenu label={`Options for ${plugin.name}`} items={items}
            className="shrink-0 rounded-md p-1 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring">
            <Ellipsis aria-hidden className="size-4" />
          </SettingsMenu>
        ) : null}
        <MacSwitch compact checked={plugin.enabled} label={`Show ${plugin.name}`} onCheckedChange={() => onToggle(plugin.id)} />
      </div>
      <AccountFormSlot accounts={accounts} pluginId={plugin.id} />
    </li>
  )
}

function CodexResetGroup() {
  const { enabled, saving, error, update } = useCodexAutoReset()
  return (
    <SettingsGroup title="Codex">
      <SettingsSwitchRow label="Auto-Use Expiring Resets" checked={enabled === true} disabled={enabled === null || saving}
        onChange={(value) => void update(value)} />
      <SettingsCaption>Uses an available reset in its last minute. QuotaBar must be running and the computer awake.</SettingsCaption>
      <SettingsNotice error>{error}</SettingsNotice>
    </SettingsGroup>
  )
}
