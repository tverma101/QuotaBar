import SwiftUI

/// Settings surface for additional Codex accounts. Codex owns the sign-in itself; this view only
/// starts that official flow and displays the resulting local registration state.
struct CodexAccountsSettingsSection: View {
    let accounts: CodexAccountRegistrationStore
    let registration: CodexAccountRegistrationService
    let autoReset: CodexAutoResetCoordinator

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @Environment(LayoutStore.self) private var layout
    @AppStorage(CodexAccountPool.settingKey) private var combinesAccounts = true
    @AppStorage(CodexAutoResetCoordinator.enabledKey) private var autoRedeemResets = false
    @State private var actionError: String?
    @State private var actionNotice: String?

    var body: some View {
        SettingsSection("Codex Accounts") {
            SettingsCaption("QuotaBar uses Codex's own browser sign-in, and each extra account gets its own Codex home and card. To load limits it reads that home's saved sign-in (and its scoped Keychain item when needed); it never stores a copy or logs credentials.")
                .padding(.top, 12)

            ForEach(accounts.registeredHomes, id: \.self) { home in
                registeredHomeRow(home)
            }

            if registration.state.isSigningIn {
                signingInRow
            } else {
                Button {
                    beginLogin()
                } label: {
                    Label("Add Codex Account…", systemImage: "person.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .panelButtonStyle()
                .controlSize(.regular)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }

            Button {
                registerExistingHome()
            } label: {
                Text("Use Existing Codex Home…")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .disabled(registration.state.isSigningIn)

            SettingsCaption("Removing an account here never deletes its Codex sign-in or history.")

            if let actionNotice {
                SettingsCaption(actionNotice)
            }
            if let actionError {
                SettingsNotice(actionError)
            }
            if registration.canRetryCredentialCheck {
                Button("Retry Credential Check") {
                    Task { await registration.retryCredentialCheck() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            SettingsDivider()
            optionsRows
        }
        .onChange(of: registration.state) { _, state in
            switch state {
            case .signedIn(let label):
                actionError = nil
                actionNotice = label.map { "Signed in as \($0). QuotaBar is loading this account's usage card." }
                    ?? "Codex sign-in complete. QuotaBar is loading this account's usage card."
            case .failed(let message):
                actionNotice = nil
                actionError = message
            case .idle, .signingIn, .checkingCredentials:
                break
            }
        }
    }

    /// Dashboard and reset options that apply to every connected Codex account.
    @ViewBuilder
    private var optionsRows: some View {
        SettingsToggleRow("Combine Accounts on Dashboard", isOn: $combinesAccounts)
        SettingsCaption("With two or more Codex accounts, show one Codex card with every account's Session and Weekly limits. Turn off to give each account its own card.")
        SettingsToggleRow("Hide Codex from Menu Bar", isOn: Binding(get: { layout.suppressCodexMenuBar }, set: { layout.setSuppressCodexMenuBar($0) }))
        SettingsCaption("Hides all Codex accounts, including new ones, without changing the dashboard or any pins.")
        SettingsToggleRow("Auto-Use Expiring Resets", isOn: $autoRedeemResets)
            .onChange(of: autoRedeemResets) { _, _ in autoReset.restart() }
        SettingsCaption("Use an available Codex reset 5 minutes before it expires, on each connected account. QuotaBar must be running and the Mac awake.")
        if autoRedeemResets {
            SettingsCaption("Monitoring \(autoReset.monitoredAccountCount) verified Codex account(s).")
        }
        if autoRedeemResets && autoReset.attentionAccountCount > 0 {
            SettingsNotice("Auto-use needs attention on \(autoReset.attentionAccountCount) Codex account(s). Open the account's reset-credit detail for its current status.")
        }
    }

    private var signingInRow: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(registration.state == .checkingCredentials ? "Checking Codex Credentials" : "Waiting for Codex sign-in")
                    .font(.callout.weight(.medium))
                Text(registration.state == .checkingCredentials
                     ? "QuotaBar is verifying the saved sign-in without storing a copy or logging credential material."
                     : "Finish the browser approval. Codex is handling the secure callback.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if registration.state != .checkingCredentials {
                Button("Cancel") {
                    registration.cancelLogin()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Codex sign-in in progress")
    }

    private func registeredHomeRow(_ home: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Additional Codex account")
                Text((home as NSString).abbreviatingWithTildeInPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                accounts.remove(home: home)
                actionError = nil
                actionNotice = "Registration removed. Codex files were left untouched."
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Remove Codex home registration")
            .hoverTooltip("Stop tracking this home")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }

    private func beginLogin() {
        do {
            try registration.beginLogin()
            actionError = nil
            actionNotice = "Codex opened your browser for sign-in. Finish there; QuotaBar will load the account automatically when Codex completes."
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            AppLog.error(.config, "Codex account sign-in failed to start: \(error.localizedDescription)")
        }
    }

    private func registerExistingHome() {
        guard let home = CodexAccountRegistrationService.chooseExistingHome() else { return }
        Task { @MainActor in
            do {
                let label = try await registration.registerExistingHome(at: home)
                actionError = nil
                actionNotice = label.map { "Registered Codex account \($0). QuotaBar is loading its usage card." }
                    ?? "Codex home registered. QuotaBar is loading its account card."
            } catch {
                actionNotice = nil
                actionError = error.localizedDescription
            }
        }
    }
}
