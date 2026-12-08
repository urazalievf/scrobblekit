import AuthenticationServices
import ScrobbleCore
import SwiftUI

/// Preferences > Accounts: the services on the left, the selected one's
/// setup or status on the right.
struct AccountsPane: View {
    @Environment(MenuBarController.self) private var controller
    @AppStorage(PreferencesTab.accountStorageKey) private var account: ServiceKind = .listenbrainz

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding(get: { account }, set: { if let new = $0 { account = new } })) {
                Section {
                    ForEach(ServiceKind.allCases) { kind in
                        AccountSummaryRow(kind: kind, user: user(kind), status: status(kind), iconSize: 30)
                            .padding(.vertical, 3)
                            .tag(kind)
                    }
                } footer: {
                    Text("Every play goes to each connected account. ListenBrainz alone is a complete setup.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 230)

            Divider()

            Group {
                switch account {
                case .listenbrainz: ListenBrainzAccountPane()
                case .lastfm: LastFMAccountPane(showListenBrainz: { account = .listenbrainz })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func user(_ kind: ServiceKind) -> String? {
        kind == .lastfm ? controller.lastfmUser : controller.listenbrainzUser
    }

    private func status(_ kind: ServiceKind) -> AccountStatus {
        kind == .lastfm ? controller.lastfmStatus : controller.listenbrainzStatus
    }
}

// MARK: - ListenBrainz

private struct ListenBrainzAccountPane: View {
    @Environment(MenuBarController.self) private var controller
    @Environment(\.openURL) private var openURL
    @State private var token = ""
    @State private var isConnecting = false
    @State private var error: String?
    @State private var confirmingDisconnect = false

    var body: some View {
        Form {
            if let user = controller.listenbrainzUser {
                connected(user)
            } else {
                setup
            }
        }
        .formStyle(.grouped)
        .animation(.smooth, value: controller.listenbrainzUser)
        .animation(.smooth, value: error)
    }

    private var header: some View {
        AccountHeader(
            kind: .listenbrainz,
            title: controller.listenbrainzUser ?? "ListenBrainz",
            subtitle: controller.listenbrainzUser == nil ? AccountCopy.listenbrainzAbout : "Every play goes to your ListenBrainz history.",
            status: controller.listenbrainzStatus
        )
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func connected(_ user: String) -> some View {
        Section {
            LabeledContent("Account", value: user)
            LabeledContent("Status") { AccountStatusBadge(controller.listenbrainzStatus) }
            if case .failing(let message) = controller.queue.status.listenbrainz {
                Text(message).font(.callout).foregroundStyle(.orange)
            }
            if let profile = ServiceKind.listenbrainz.profileURL(user: user) {
                LabeledContent("Profile") {
                    Link("Open on listenbrainz.org", destination: profile)
                }
            }
        } header: {
            header
        }
        if controller.queue.status.listenbrainz == .needsLogin {
            Section {
                NoticeCard(symbol: "key.slash", tint: .red, title: "ListenBrainz stopped accepting the token",
                           message: "It may have been reset on listenbrainz.org. Disconnect, then paste the new token. Plays wait here until then.")
            }
        }
        Section {
            if let error {
                InlineMessage(error)
            }
            HStack {
                Spacer()
                Button("Disconnect…", role: .destructive) { confirmingDisconnect = true }
            }
            .confirmationDialog("Disconnect ListenBrainz?", isPresented: $confirmingDisconnect) {
                Button("Disconnect", role: .destructive) {
                    do {
                        try controller.disconnectListenBrainz()
                        error = nil
                    } catch {
                        self.error = "Couldn't disconnect. " + ConnectionMessage.text(for: error, service: "ListenBrainz")
                    }
                }
            } message: {
                Text("Plays already sent stay on ListenBrainz. New plays wait in ScrobbleKit until you connect again.")
            }
        }
    }

    @ViewBuilder
    private var setup: some View {
        Section {
            SetupStep(1, "Sign in to ListenBrainz", detail: "It's free. You sign in with a MusicBrainz account, or make one there.")
            SetupStep(2, "Copy your user token", detail: "On the Settings page, under User token, click Copy.") {
                Button {
                    openURL(ServiceLinks.listenbrainzSettings)
                } label: {
                    Label("Open ListenBrainz Settings", systemImage: "arrow.up.forward.app")
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
            SetupStep(3, "Paste it below", detail: "ScrobbleKit checks it with ListenBrainz before keeping it.")
        } header: {
            header
        }

        Section {
            HStack(spacing: 8) {
                LabeledContent("User token") {
                    SecureField("User token", text: $token, prompt: Text("Paste your user token"))
                        .labelsHidden()
                        .font(.body.monospaced())
                        .onSubmit(connect)
                }
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in
                        token = strings.first ?? ""
                        connect()
                    }
                }
                .labelStyle(.iconOnly)
                .help("Paste the token and connect")
            }
            if let error {
                InlineMessage(error)
            }
            HStack {
                Text(AccountCopy.listenbrainzTokenPrivacy)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if isConnecting { ProgressView().controlSize(.small) }
                Button(isConnecting ? "Checking…" : "Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(token.isBlank || isConnecting)
            }
        }
    }

    private func connect() {
        guard !isConnecting, !token.isBlank else { return }
        isConnecting = true
        error = nil
        Task {
            do {
                try await controller.connectListenBrainz(token: token)
                token = ""
            } catch {
                self.error = ConnectionMessage.text(for: error, service: "ListenBrainz")
            }
            isConnecting = false
        }
    }
}

// MARK: - Last.fm

private struct LastFMAccountPane: View {
    let showListenBrainz: () -> Void

    @Environment(MenuBarController.self) private var controller
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var apiKey = ""
    @State private var secret = ""
    @State private var busy: Busy?
    @State private var message: String?
    @State private var messageKind: InlineMessage.Kind = .error
    @State private var showingKeyForm = false
    @State private var confirmingLogOut = false
    @State private var confirmingRemoveKey = false

    private enum Busy { case saving, loggingIn, checking }
    /// Where the last result is shown: next to what the user can do now.
    private enum Placement { case keyForm, login, account }

    private var placement: Placement {
        if lastfm.keys == nil || showingKeyForm { return .keyForm }
        return lastfm.username == nil ? .login : .account
    }

    private var lastfm: LastFMAccount { controller.lastfm }

    var body: some View {
        Form {
            if lastfm.keys == nil {
                keyNeeded
                keyForm
                noKey
            } else if let user = lastfm.username {
                account(user)
                keySection
            } else {
                login
                keySection
            }
        }
        .formStyle(.grouped)
        .animation(.smooth, value: lastfm.keys)
        .animation(.smooth, value: lastfm.username)
        .animation(.smooth, value: showingKeyForm)
        .animation(.smooth, value: message)
    }

    private var header: some View {
        VStack(spacing: 14) {
            AccountHeader(kind: .lastfm, title: lastfm.username ?? "Last.fm", subtitle: subtitle, status: controller.lastfmStatus)
            if case .keyRejected(let code) = controller.queue.status.lastfm {
                rejected(code)
            }
        }
        .padding(.bottom, 6)
    }

    private var subtitle: String {
        if lastfm.username != nil { return "Every play goes to your Last.fm profile." }
        if lastfm.keys == nil { return AccountCopy.lastfmKeyNeeded }
        return "Log in to send your plays to Last.fm."
    }

    // MARK: Sections

    private func rejected(_ code: Int) -> some View {
        NoticeCard(
            symbol: "exclamationmark.octagon.fill", tint: .red,
            title: RejectedKeyCopy.title(code),
            message: RejectedKeyCopy.message(code, listenbrainzConnected: controller.listenbrainzUser != nil)
        ) {
            HStack(spacing: 8) {
                Button(action: recheck) {
                    Text(busy == .checking ? "Checking…" : "Check Again")
                }
                .disabled(busy != nil)
                Button("Use Another Key…") { showingKeyForm = true }
                    .disabled(busy == .saving)
                if busy == .checking { ProgressView().controlSize(.small) }
            }
            .controlSize(.small)
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var keyNeeded: some View {
        Section {
            SetupStep(1, "Get a Last.fm API key", detail: AccountCopy.lastfmKeyWhere) {
                HStack(spacing: 14) {
                    Link("Your API Accounts", destination: ServiceLinks.lastfmAPIAccounts)
                    Link("Create API Account", destination: ServiceLinks.lastfmCreateAPIAccount)
                }
                .font(.callout)
                .padding(.top, 2)
            }
            SetupStep(2, "Paste the API key and shared secret", detail: "ScrobbleKit checks them with Last.fm before keeping them.")
            SetupStep(3, "Log in with Last.fm", detail: "Allow ScrobbleKit on Last.fm and you come straight back.")
        } header: {
            header
        }
    }

    @ViewBuilder
    private var keyForm: some View {
        Section {
            LabeledContent("API key") {
                TextField("API key", text: $apiKey, prompt: Text("32 characters"))
                    .labelsHidden()
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
            }
            LabeledContent("Shared secret") {
                SecureField("Shared secret", text: $secret, prompt: Text("32 characters"))
                    .labelsHidden()
                    .font(.body.monospaced())
                    .onSubmit(saveKey)
            }
            if let message, placement == .keyForm {
                InlineMessage(message, kind: messageKind)
            }
            HStack {
                Link("Find a key you already made", destination: ServiceLinks.lastfmAPIAccounts)
                    .font(.callout)
                Spacer()
                if busy == .saving { ProgressView().controlSize(.small) }
                if showingKeyForm {
                    Button("Cancel") {
                        showingKeyForm = false
                        message = nil
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy == .saving)
                }
                Button(busy == .saving ? "Checking with Last.fm…" : "Check and Save Key", action: saveKey)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(apiKey.isBlank || secret.isBlank || busy != nil)
            }
        } header: {
            Text("Your API key")
        } footer: {
            Text(AccountCopy.lastfmKeyPrivacy)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var noKey: some View {
        Section {
            HStack(spacing: 12) {
                ServiceIcon(.listenbrainz, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("No key? Use ListenBrainz instead").font(.callout.weight(.semibold))
                    Text(AccountCopy.lastfmNoKey).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Set Up ListenBrainz", action: showListenBrainz)
            }
        }
    }

    private var login: some View {
        Section {
            HStack {
                Text("Last.fm opens in a secure window. Choose Yes, allow access, and you come straight back.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if busy == .loggingIn { ProgressView().controlSize(.small) }
                Button(busy == .loggingIn ? "Waiting for Last.fm…" : "Log In with Last.fm…", action: logIn)
                    .buttonStyle(.borderedProminent)
                    // With the key form open below, Return saves the key.
                    .keyboardShortcut(showingKeyForm ? nil : .defaultAction)
                    .disabled(busy != nil || controller.queue.status.lastfm.isKeyRejected)
            }
            if let message, placement == .login {
                InlineMessage(message, kind: messageKind)
            }
        } header: {
            header
        }
    }

    @ViewBuilder
    private func account(_ user: String) -> some View {
        Section {
            LabeledContent("Account", value: user)
            LabeledContent("Status") { AccountStatusBadge(controller.lastfmStatus) }
            if case .failing(let text) = controller.queue.status.lastfm {
                Text(text).font(.callout).foregroundStyle(.orange)
            }
            if let profile = ServiceKind.lastfm.profileURL(user: user) {
                LabeledContent("Profile") {
                    Link("Open on last.fm", destination: profile)
                }
            }
            if let message, placement == .account {
                InlineMessage(message, kind: messageKind)
            }
            HStack {
                Spacer()
                if controller.queue.status.lastfm == .needsLogin {
                    Button("Log In Again…", action: logIn)
                        .buttonStyle(.borderedProminent)
                        .disabled(busy != nil)
                }
                Button("Log Out…", role: .destructive) { confirmingLogOut = true }
            }
            .confirmationDialog("Log out of Last.fm?", isPresented: $confirmingLogOut) {
                Button("Log Out", role: .destructive) {
                    do {
                        try controller.logOutLastFM()
                        message = nil
                    } catch {
                        messageKind = .error
                        message = "Couldn't log out of Last.fm. " + ConnectionMessage.text(for: error, service: "Last.fm")
                    }
                }
            } message: {
                Text("Plays stop going to Last.fm until you log in again. Your API key stays saved.")
            }
        } header: {
            header
        }
    }

    @ViewBuilder
    private var keySection: some View {
        if let keys = lastfm.keys {
            Section {
                LabeledContent("API key") {
                    Text(keys.source == .own ? "Yours, ending \(String(keys.apiKey.suffix(4)))" : "Built into this app")
                        .foregroundStyle(.secondary)
                }
                if !showingKeyForm {
                    HStack {
                        Spacer()
                        if keys.source == .own {
                            Button("Remove Key…", role: .destructive) { confirmingRemoveKey = true }
                                .disabled(busy != nil)
                            Button("Replace Key…") { showingKeyForm = true }
                        } else {
                            Button("Use My Own Key…") { showingKeyForm = true }
                        }
                    }
                    .confirmationDialog("Remove your Last.fm key?", isPresented: $confirmingRemoveKey) {
                        Button("Remove Key", role: .destructive) {
                            do {
                                try controller.removeLastFMKey()
                                message = nil
                            } catch {
                                messageKind = .error
                                message = "Couldn't remove the key. " + ConnectionMessage.text(for: error, service: "Last.fm")
                            }
                        }
                    } message: {
                        Text(lastfm.hasBuiltInKey
                             ? "ScrobbleKit goes back to its built-in key, and you'll need to log in again."
                             : "This also logs you out of Last.fm.")
                    }
                }
            }
            if showingKeyForm {
                keyForm
            }
        }
    }

    // MARK: Actions

    private func saveKey() {
        guard busy == nil, !apiKey.isBlank, !secret.isBlank else { return }
        busy = .saving
        message = nil
        Task {
            do {
                try await controller.saveLastFMKey(apiKey: apiKey, sharedSecret: secret)
                apiKey = ""
                secret = ""
                showingKeyForm = false
                messageKind = .success
                message = lastfm.username == nil ? "Last.fm accepted the key. Now log in." : "Last.fm accepted the key."
            } catch {
                messageKind = .error
                message = ConnectionMessage.text(for: error, service: "Last.fm")
            }
            busy = nil
        }
    }

    private func logIn() {
        guard busy == nil, let url = lastfm.authorizationURL else { return }
        busy = .loggingIn
        message = nil
        NSApp.activate()
        Task {
            do {
                let callback = try await webAuthenticationSession.authenticate(
                    using: url, callbackURLScheme: LastFMAuth.callbackScheme
                )
                try await controller.completeLastFMLogin(callbackURL: callback)
            } catch ASWebAuthenticationSessionError.canceledLogin {
                // The user closed the window.
            } catch {
                messageKind = .error
                message = ConnectionMessage.text(for: error, service: "Last.fm")
            }
            busy = nil
        }
    }

    private func recheck() {
        guard busy == nil else { return }
        busy = .checking
        message = nil
        Task {
            do {
                try await controller.recheckLastFMKey()
                messageKind = .success
                message = "Last.fm accepts the key again. Sending what waited."
            } catch {
                messageKind = .error
                message = ConnectionMessage.text(for: error, service: "Last.fm")
            }
            busy = nil
        }
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
