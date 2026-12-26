import SwiftUI

/// Customize controls for the Codex account family. Codex owns the sign-in itself; this view only
/// starts that official flow and displays the resulting local registration state.
struct CodexAccountsSection: View {
    let accounts: CodexAccountRegistrationStore
    let registration: CodexAccountRegistrationService
    let autoReset: CodexAutoResetCoordinator

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage(AccountNamePrivacySetting.key) private var maskAccountNames = AccountNamePrivacySetting.defaultValue
    @AppStorage(CodexAccountPool.settingKey) private var combinesAccounts = true
    @AppStorage(CodexAutoResetCoordinator.enabledKey) private var autoRedeemResets = false
    @State private var managesAccounts = false
    @State private var actionError: String?
    @State private var actionNotice: CodexAccountManagementText.Notice?

    var body: some View {
        SettingsSection("Codex Accounts") {
            DisclosureGroup(isExpanded: $managesAccounts) {
                ForEach(Array(accounts.registeredHomes.enumerated()), id: \.element) { index, home in
                    registeredHomeRow(home, ordinal: index + 1)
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

                SettingsCaption("Sign in through Codex. Removing a registration keeps its Codex sign-in and history.")

                if let actionNotice {
                    SettingsCaption(actionNotice.message(masked: maskAccountNames))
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
            } label: {
                Text("Manage Accounts")
                    .padding(.leading, 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, density.controlRowPadding)
        }
        .onAppear {
            if registration.state.isSigningIn || registration.canRetryCredentialCheck {
                managesAccounts = true
            }
        }
        .onChange(of: registration.state) { _, state in
            switch state {
            case .signedIn(let label):
                actionError = nil
                actionNotice = .signedIn(label)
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
        SettingsCaption("Show Session and Weekly limits for all connected accounts in one Codex card.")
        SettingsToggleRow("Auto-Use Expiring Resets", isOn: $autoRedeemResets)
            .onChange(of: autoRedeemResets) { _, _ in autoReset.restart() }
        SettingsCaption("Use an available Codex reset 5 minutes before it expires, on each connected account. QuotaBar must be running and the Mac awake.")
        if autoRedeemResets {
            SettingsCaption("Monitoring \(autoReset.monitoredAccountCount) verified Codex \(autoReset.monitoredAccountCount == 1 ? "account" : "accounts").")
        }
        if autoRedeemResets && autoReset.attentionAccountCount > 0 {
            SettingsNotice("Auto-use needs attention on \(autoReset.attentionAccountCount) Codex \(autoReset.attentionAccountCount == 1 ? "account" : "accounts"). Open the reset-credit detail for each account needing attention.")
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

    private func registeredHomeRow(_ home: String, ordinal: Int) -> some View {
        let text = CodexAccountManagementText.homeRow(home: home, ordinal: ordinal, masked: maskAccountNames)
        return HStack(spacing: 10) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Additional Codex account")
                Text(text.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                accounts.remove(home: home)
                actionError = nil
                actionNotice = .removed
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel(text.removeLabel)
            .hoverTooltip("Stop tracking this home")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }

    private func beginLogin() {
        do {
            try registration.beginLogin()
            actionError = nil
            actionNotice = .signInStarted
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
                actionNotice = .registered(label)
            } catch {
                actionNotice = nil
                actionError = error.localizedDescription
            }
        }
    }
}

/// Presentation only: keep the real home ID for registration/removal, never for a masked row's
/// visible or accessibility text. Numbered rows remain distinguishable without exposing paths.
enum CodexAccountManagementText {
    struct HomeRow: Equatable {
        let detail: String
        let removeLabel: String
    }

    static func homeRow(home: String, ordinal: Int, masked: Bool) -> HomeRow {
        if masked {
            return HomeRow(
                detail: "Account \(ordinal) — home path hidden",
                removeLabel: "Remove Codex home registration for account \(ordinal)"
            )
        }
        let path = (home as NSString).abbreviatingWithTildeInPath
        return HomeRow(detail: path, removeLabel: "Remove Codex home registration for \(path)")
    }

    /// Keep semantic success state, not a preformatted potentially identifying string. Rendering
    /// against the current preference also protects notices already displayed when masking changes.
    enum Notice {
        case signedIn(String?)
        case registered(String?)
        case removed
        case signInStarted

        func message(masked: Bool) -> String {
            switch self {
            case .signedIn(let label):
                if !masked, let label {
                    return "Signed in as \(label). QuotaBar is loading this account's usage card."
                }
                return "Codex sign-in complete. QuotaBar is loading this account's usage card."
            case .registered(let label):
                if !masked, let label {
                    return "Registered Codex account \(label). QuotaBar is loading its usage card."
                }
                return "Codex home registered. QuotaBar is loading its account card."
            case .removed:
                return "Registration removed. Codex files were left untouched."
            case .signInStarted:
                return "Codex opened your browser for sign-in. Finish there; QuotaBar will load the account automatically when Codex completes."
            }
        }
    }
}
