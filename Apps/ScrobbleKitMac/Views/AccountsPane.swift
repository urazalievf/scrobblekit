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
                    Text("Every play goes to each connected account.")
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
        // No line under the name: step 1 says what connecting needs.
        AccountHeader(
            kind: .listenbrainz,
            title: controller.listenbrainzUser ?? "ListenBrainz",
            status: controller.listenbrainzStatus
        )
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func connected(_ user: String) -> some View {
        // The header already shows the account and its status.
        Section {
            // The header says it's retrying; this says why, in plain words.
            if case .failing(let reason) = controller.queue.status.listenbrainz {
                Text(reason).font(.callout).foregroundStyle(.orange)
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
                           message: "Disconnect, then paste your new token. Plays wait here until then.")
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
                Text("New plays wait here until you connect again.")
            }
        }
    }

    @ViewBuilder
    private var setup: some View {
        Section {
            SetupStep(1, "Sign in to ListenBrainz", detail: "Free, with a MusicBrainz account.")
            SetupStep(2, "Copy your user token", detail: "On the Settings page, under User token, click Copy.") {
                Button {
                    openURL(ServiceLinks.listenbrainzSettings)
                } label: {
                    Label("Open ListenBrainz Settings", systemImage: "arrow.up.forward.app")
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
            SetupStep(3, "Paste it below")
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
                SpinnerSlot(busy: isConnecting)
                Button(action: connect) {
                    SteadyLabel(busy: isConnecting) { Text("Connect") } working: { Text("Checking…") }
                }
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
            AccountHeader(kind: .lastfm, title: lastfm.username ?? "Last.fm", status: controller.lastfmStatus)
            if case .keyRejected(let code) = controller.queue.status.lastfm {
                rejected(code)
            }
        }
        .padding(.bottom, 6)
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
                    SteadyLabel(busy: busy == .checking) { Text("Check Again") } working: { Text("Checking…") }
                }
                .disabled(busy != nil)
                Button("Use Another Key…") { showingKeyForm = true }
                    .disabled(busy == .saving)
                SpinnerSlot(busy: busy == .checking)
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
                    Link(AccountCopy.lastfmAPIAccountsLink, destination: ServiceLinks.lastfmAPIAccounts)
                    Link(AccountCopy.lastfmCreateKeyLink, destination: ServiceLinks.lastfmCreateAPIAccount)
                }
                .font(.callout)
                .padding(.top, 2)
            }
            SetupStep(2, "Paste the API key and shared secret")
            SetupStep(3, "Log in with Last.fm")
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
                // Without a key, step 1 above already links to the same page.
                if lastfm.keys != nil {
                    Link(AccountCopy.lastfmFindKeyLink, destination: ServiceLinks.lastfmAPIAccounts)
                        .font(.callout)
                }
                Spacer()
                SpinnerSlot(busy: busy == .saving)
                if showingKeyForm {
                    Button("Cancel") {
                        showingKeyForm = false
                        message = nil
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy == .saving)
                }
                Button(action: saveKey) {
                    SteadyLabel(busy: busy == .saving) { Text("Check and Save Key") } working: { Text("Checking…") }
                }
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
                    Text(AccountCopy.lastfmUseListenBrainz).font(.callout.weight(.semibold))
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
                Text("Choose Yes, Allow Access on Last.fm.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                SpinnerSlot(busy: busy == .loggingIn)
                Button(action: logIn) {
                    SteadyLabel(busy: busy == .loggingIn) {
                        Text("Log In with Last.fm…")
                    } working: {
                        Text("Waiting for Last.fm…")
                    }
                }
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
        // The header already shows the account and its status.
        Section {
            // The header says it's retrying; this says why, in plain words.
            if case .failing(let reason) = controller.queue.status.lastfm {
                Text(reason).font(.callout).foregroundStyle(.orange)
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
