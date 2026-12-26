import PhotoMasterLocalization
import SwiftUI

struct AccountView: View {
    @ObservedObject var account: AccountModel
    @Environment(\.dismiss) private var dismiss
    @State private var checkingSession = true
    @State private var password = ""
    @State private var loginTask: Task<Void, Never>?
    @State private var closeAfterLogin = false
    @State private var appearance: ColorScheme?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(AppL10n.message("account.title"), systemImage: "person.crop.circle")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(AppL10n.message("workspace.optional"))
                    .font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(WorkspaceColor.sidebar, in: Capsule())
                Spacer()
                AppearanceButton(override: $appearance)
                if account.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(AppL10n.message("account.busy"))
                }
            }
            switch account.phase {
            case .signedOut:
                if account.isConfigured {
                    Text(AppL10n.message("account.hint"))
                    Text(AppL10n.message("account.email")).font(.callout.bold())
                    AccountInput(kind: .email, label: AppL10n.message("account.email"), text: $account.email, submit: signIn)
                        .workspaceCard(padding: 11)
                        .privacySensitive()
                        .disabled(checkingSession || account.isBusy)
                    Text(AppL10n.message("account.password")).font(.callout.bold())
                    AccountInput(kind: .password, label: AppL10n.message("account.password"), text: $password, submit: signIn)
                        .workspaceCard(padding: 11)
                        .privacySensitive()
                        .disabled(checkingSession || account.isBusy)
                }
            case .signedIn:
                Label(AppL10n.message(closeAfterLogin ? "account.signedInClosing" : "account.signedIn"),
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
                    .task(id: closeAfterLogin) {
                        guard closeAfterLogin else { return }
                        do { try await Task.sleep(for: .seconds(3)) }
                        catch { return }
                        guard closeAfterLogin, account.phase == .signedIn, !account.isBusy else { return }
                        closeSettings()
                    }
                email
            }
            if let message = account.message ?? (account.isConfigured ? nil : .notConfigured) {
                Label(message.localizedText, systemImage: message.symbol)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account.status")
            }
            controls
            Divider()
            Label(AppL10n.message("account.privacy"), systemImage: "lock.shield")
                .font(.callout)
                .foregroundStyle(WorkspaceColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let policy = URL(string: "https://github.com/koolhip/PhotoMaster-GT/blob/main/PRIVACY.md") {
                Link(AppL10n.message("account.privacyPolicy"), destination: policy)
                    .font(.callout)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("account.privacyPolicy")
            }
        }
        .textFieldStyle(.plain)
        .foregroundStyle(WorkspaceColor.ink)
        .tint(WorkspaceColor.accent)
        .buttonStyle(PhotoReviewButtonStyle())
        .controlSize(.large)
        .frame(width: 440, alignment: .leading)
        .padding(24)
        .background(WorkspaceColor.canvas)
        .preferredColorScheme(appearance)
        // Refresh can rotate a saved credential. Let it finish even if Settings closes.
        .onAppear {
            // A pending restore can clear a credential filled before its first suspension.
            checkingSession = true
            Task {
                await account.restore()
                checkingSession = false
            }
        }
        .onDisappear {
            checkingSession = true
            password = ""
            closeAfterLogin = false
            cancelLogin()
        }
    }

    private var email: some View {
        Label(account.email, systemImage: "envelope")
            .privacySensitive()
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var controls: some View {
        switch account.phase {
        case .signedOut:
            if account.isConfigured {
                HStack {
                    Spacer()
                    if account.canCancel { cancel }
                    Button(AppL10n.message("account.signIn"), action: signIn)
                        .disabled(checkingSession || !account.canSignIn || password.isEmpty)
                        .buttonStyle(PhotoReviewButtonStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("account.signIn")
                }
            }
        case .signedIn:
            HStack {
                Spacer()
                Button(AppL10n.message("account.signOut")) {
                    closeAfterLogin = false
                    Task { await account.signOut() }
                }
                .disabled(account.isBusy)
                .accessibilityIdentifier("account.signOut")
                Button(AppL10n.message("account.confirm")) { closeSettings() }
                    .buttonStyle(PhotoReviewButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("account.confirm")
            }
        }
    }

    private func signIn() {
        guard !checkingSession, account.canSignIn, !password.isEmpty else { return }
        let input = password
        password = ""
        loginTask = Task {
            guard account.canSignIn else { return }
            await account.signIn(password: input)
            // Only an explicit login in this window should start the timer.
            guard !Task.isCancelled, account.phase == .signedIn else { return }
            closeAfterLogin = true
        }
    }

    private func closeSettings() {
        closeAfterLogin = false
        dismiss()
    }

    private func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        account.cancel()
    }

    private var cancel: some View {
        Button(AppL10n.text("pbe876433993a", source: "취소")) { cancelLogin() }
            .disabled(!account.canCancel)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("account.cancel")
    }
}

private extension AccountMessage {
    var symbol: String {
        switch self {
        case .notConfigured: "info.circle"
        default: "exclamationmark.triangle"
        }
    }

    var localizedText: String {
        switch self {
        case .notConfigured: AppL10n.message("account.notConfigured")
        case .invalidEmail: AppL10n.message("account.invalidEmail")
        case .invalidCredentials: AppL10n.message("account.invalidCredentials")
        case .rateLimited: AppL10n.message("account.rateLimited")
        case .unavailable: AppL10n.message("account.unavailable")
        case .sessionExpired: AppL10n.message("account.sessionExpired")
        case .storageFailure: AppL10n.message("account.storageFailure")
        }
    }
}
