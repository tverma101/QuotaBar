import { AlertDialog } from "@base-ui/react/alert-dialog"
import { isTauri } from "@tauri-apps/api/core"
import { CodexEnrollment } from "@/components/settings/codex-enrollment"
import { ProviderAccountForm, accountFormAnchorPluginId } from "@/components/settings/provider-account-form"
import type { ProviderAccounts } from "@/components/settings/use-provider-accounts"
import { Button } from "@/components/ui/button"
import { shouldApplyProviderAccountDevMock } from "@/lib/provider-account-dev-mock"

/** The add, credentials or rename form, shown under the account it belongs to. */
export function AccountFormSlot({ accounts, pluginId }: { accounts: ProviderAccounts; pluginId: string }) {
  const { form } = accounts
  if (!form || accountFormAnchorPluginId(form) !== pluginId) return null
  return (
                      <div className="account-form-slot pt-2 mt-2 border-t border-border">
                        {isTauri() && form.mode === "add" && form.baseProviderId === "codex" ? (
                          <CodexEnrollment
                            label={form.label}
                            onRegistered={async (account) => {
                              await accounts.addRegisteredCodexAccount(account);
                              accounts.closeForm();
                            }}
                          />
                        ) : null}
                        <ProviderAccountForm
                          form={form}
                          onChange={accounts.changeForm}
                          onCancel={accounts.closeForm}
                          onSubmit={() => void accounts.submit()}
                          onClearCredentials={() => void accounts.clearCredentials()}
                          busy={accounts.saving}
                          error={accounts.error}
                          devMockCredentialHint={
                            shouldApplyProviderAccountDevMock() &&
                            (form.mode === "add" || form.mode === "credentials")
                          }
                        />
                      </div>
  )
}

export function RemoveAccountDialog({ accounts }: { accounts: ProviderAccounts }) {
  return (
      <AlertDialog.Root open={accounts.toRemove !== null} onOpenChange={(open) => { if (!open) accounts.cancelRemoval() }}>
        <AlertDialog.Portal>
          <AlertDialog.Backdrop className="fixed inset-0 z-[100] bg-black/50" />
          <AlertDialog.Popup className="fixed left-1/2 top-1/2 z-[100] w-[calc(100%-2rem)] max-w-xs -translate-x-1/2 -translate-y-1/2 space-y-3 rounded-lg border bg-card p-4 shadow-lg">
            <AlertDialog.Title className="text-sm font-semibold">Remove {accounts.toRemove?.name}?</AlertDialog.Title>
            <AlertDialog.Description className="text-xs text-muted-foreground">
              This removes the account and its saved credentials from QuotaBar.
            </AlertDialog.Description>
            {accounts.removeError ? <p role="alert" className="text-xs text-destructive">{accounts.removeError}</p> : null}
            <div className="flex justify-end gap-2">
              <AlertDialog.Close render={<Button type="button" variant="outline" size="sm" disabled={accounts.removing} />}>
                Cancel
              </AlertDialog.Close>
              <Button type="button" variant="destructive" size="sm" disabled={accounts.removing}
                onClick={() => void accounts.confirmRemoval()}>
                {accounts.removing ? "Removing…" : "Remove account"}
              </Button>
            </div>
          </AlertDialog.Popup>
        </AlertDialog.Portal>
      </AlertDialog.Root>
  )
}
