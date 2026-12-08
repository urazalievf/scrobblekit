import AuthenticationServices
import ScrobbleCore
import SwiftUI

/// The account screen for one service.
struct AccountScreen: View {
    let kind: ServiceKind

    var body: some View {
        switch kind {
        case .listenbrainz: ListenBrainzAccountScreen()
        case .lastfm: LastFMAccountScreen()
        }
    }
}

extension View {
    /// Lets `NavigationLink(value: ServiceKind)` open an account screen.
    func accountDestinations() -> some View {
        navigationDestination(for: ServiceKind.self) { AccountScreen(kind: $0) }
    }
}

// MARK: - ListenBrainz

struct ListenBrainzAccountScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var token = ""
    @State private var isConnecting = false
    @State private var error: String?
    @State private var confirmingDisconnect = false
    @FocusState private var tokenFocused: Bool

    var body: some View {
        Form {
            Section {
                AccountHeader(
                    kind: .listenbrainz,
                    title: model.listenbrainzUser ?? "ListenBrainz",
                    subtitle: model.listenbrainzUser == nil ? AccountCopy.listenbrainzAbout : "Every play goes to your ListenBrainz history.",
                    status: model.listenbrainzStatus
                )
            }
            .listRowBackground(Color.clear)

            if let user = model.listenbrainzUser {
                connected(user)
            } else {
                setup
            }
        }
        .navigationTitle("ListenBrainz")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.smooth, value: model.listenbrainzUser)
        .animation(.smooth, value: error)
    }

    @ViewBuilder
    private func connected(_ user: String) -> some View {
        Section {
            LabeledContent("Account", value: user)
            LabeledContent("Status") { AccountStatusBadge(model.listenbrainzStatus) }
            if case .failing(let message) = model.queue.status.listenbrainz {
                Text(message).font(.footnote).foregroundStyle(.orange)
            }
            if let profile = ServiceKind.listenbrainz.profileURL(user: user) {
                Link(destination: profile) { Label("Open Your Profile", systemImage: "safari") }
            }
            if let error {
                InlineMessage(error)
            }
        }
        if model.queue.status.listenbrainz == .needsLogin {
            Section {
                NoticeCard(symbol: "key.slash", tint: .red, title: "ListenBrainz stopped accepting the token",
                           message: "It may have been reset on listenbrainz.org. Disconnect, then paste the new token. Plays wait here until then.")
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
        Section {
            Button("Disconnect", role: .destructive) { confirmingDisconnect = true }
                .confirmationDialog("Disconnect ListenBrainz?", isPresented: $confirmingDisconnect, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) {
                        do {
                            try model.disconnectListenBrainz()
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
        Section("How to connect") {
            SetupStep(1, "Sign in to ListenBrainz", detail: "It's free. You sign in with a MusicBrainz account, or make one there.")
            SetupStep(2, "Copy your user token", detail: "On the Settings page, under User token, tap Copy.") {
                Button {
                    openURL(ServiceLinks.listenbrainzSettings)
                } label: {
                    Label("Open ListenBrainz Settings", systemImage: "arrow.up.forward.app")
                        .font(.callout.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .padding(.top, 4)
            }
            SetupStep(3, "Paste it below", detail: "ScrobbleKit checks it with ListenBrainz before keeping it.")
        }

        Section {
            HStack(spacing: 10) {
                SecureField("Paste your user token", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($tokenFocused)
                    .submitLabel(.go)
                    .onSubmit(connect)
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in
                        token = strings.first ?? ""
                        connect()
                    }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.capsule)
            }
            Button(action: connect) {
                HStack {
                    Spacer()
                    if isConnecting {
                        ProgressView()
                        Text("Checking…")
                    } else {
                        Text("Connect").fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isConnecting)
            if let error {
                InlineMessage(error)
            }
        } header: {
            Text("Your token")
        } footer: {
            Text(AccountCopy.listenbrainzTokenPrivacy)
        }
    }

    private func connect() {
        guard !isConnecting, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        tokenFocused = false
        isConnecting = true
        error = nil
        Task {
            do {
                try await model.connectListenBrainz(token: token)
                token = ""
            } catch {
                self.error = ConnectionMessage.text(for: error, service: "ListenBrainz")
            }
            isConnecting = false
        }
    }
}

// MARK: - Last.fm

struct LastFMAccountScreen: View {
    @Environment(AppModel.self) private var model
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

    private var lastfm: LastFMAccount { model.lastfm }

    var body: some View {
        Form {
            Section {
                AccountHeader(kind: .lastfm, title: lastfm.username ?? "Last.fm", subtitle: subtitle, status: model.lastfmStatus)
            }
            .listRowBackground(Color.clear)

            if case .keyRejected(let code) = model.queue.status.lastfm {
                rejected(code)
            }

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
        .navigationTitle("Last.fm")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.smooth, value: lastfm.keys)
        .animation(.smooth, value: lastfm.username)
        .animation(.smooth, value: showingKeyForm)
        .animation(.smooth, value: message)
    }

    private var subtitle: String {
        if lastfm.username != nil { return "Every play goes to your Last.fm profile." }
        if lastfm.keys == nil { return AccountCopy.lastfmKeyNeeded }
        return "Log in to send your plays to Last.fm."
    }

    // MARK: Sections

    @ViewBuilder
    private func rejected(_ code: Int) -> some View {
        Section {
            NoticeCard(
                symbol: "exclamationmark.octagon.fill", tint: .red,
                title: RejectedKeyCopy.title(code),
                message: RejectedKeyCopy.message(code, listenbrainzConnected: model.listenbrainzUser != nil)
            ) {
                HStack(spacing: 16) {
                    Button(action: recheck) {
                        if busy == .checking { ProgressView() } else { Text("Check Again").fontWeight(.semibold) }
                    }
                    Button("Use Another Key") { showKeyForm(true) }
                }
                .buttonStyle(.borderless)
                .padding(.top, 2)
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    @ViewBuilder
    private var keyNeeded: some View {
        Section("How to connect") {
            SetupStep(1, "Get a Last.fm API key", detail: AccountCopy.lastfmKeyWhere) {
                HStack(spacing: 16) {
                    Link("Your API Accounts", destination: ServiceLinks.lastfmAPIAccounts)
                    Link("Create One", destination: ServiceLinks.lastfmCreateAPIAccount)
                }
                .font(.callout.weight(.semibold))
                .padding(.top, 2)
            }
            SetupStep(2, "Paste the API key and shared secret", detail: "ScrobbleKit checks them with Last.fm before keeping them.")
            SetupStep(3, "Log in with Last.fm", detail: "Allow ScrobbleKit on Last.fm and you come straight back.")
        }
    }

    @ViewBuilder
    private var keyForm: some View {
        Section {
            TextField("API key", text: $apiKey)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Shared secret", text: $secret)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit(saveKey)
            Button(action: saveKey) {
                HStack {
                    Spacer()
                    if busy == .saving {
                        ProgressView()
                        Text("Checking with Last.fm…")
                    } else {
                        Text("Check and Save Key").fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(apiKey.isBlank || secret.isBlank || busy != nil)
            if let message, placement == .keyForm {
                InlineMessage(message, kind: messageKind)
            }
        } header: {
            Text("Your API key")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(AccountCopy.lastfmKeyPrivacy)
                Link("Find a key you already made", destination: ServiceLinks.lastfmAPIAccounts)
            }
        }
    }

    @ViewBuilder
    private var noKey: some View {
        Section {
            NavigationLink(value: ServiceKind.listenbrainz) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Use ListenBrainz instead").fontWeight(.semibold)
                        Text(AccountCopy.lastfmNoKey).font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    ServiceIcon(.listenbrainz, size: 28)
                }
            }
        }
    }

    @ViewBuilder
    private var login: some View {
        Section {
            Button(action: logIn) {
                HStack {
                    Spacer()
                    if busy == .loggingIn {
                        ProgressView()
                        Text("Waiting for Last.fm…")
                    } else {
                        Label("Log In with Last.fm", systemImage: "person.crop.circle.badge.checkmark")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(busy != nil || model.queue.status.lastfm.isKeyRejected)
            if let message, placement == .login {
                InlineMessage(message, kind: messageKind)
            }
        } footer: {
            Text("Last.fm opens in a secure sheet. Choose Yes, allow access, and you come straight back.")
        }
    }

    @ViewBuilder
    private func account(_ user: String) -> some View {
        Section {
            LabeledContent("Account", value: user)
            LabeledContent("Status") { AccountStatusBadge(model.lastfmStatus) }
            if case .failing(let text) = model.queue.status.lastfm {
                Text(text).font(.footnote).foregroundStyle(.orange)
            }
            if let profile = ServiceKind.lastfm.profileURL(user: user) {
                Link(destination: profile) { Label("Open Your Profile", systemImage: "safari") }
            }
            if model.queue.status.lastfm == .needsLogin {
                Button("Log In Again", action: logIn)
            }
            if let message, placement == .account {
                InlineMessage(message, kind: messageKind)
            }
        }
        Section {
            Button("Log Out", role: .destructive) { confirmingLogOut = true }
                .confirmationDialog("Log out of Last.fm?", isPresented: $confirmingLogOut, titleVisibility: .visible) {
                    Button("Log Out", role: .destructive) {
                        do {
                            try model.logOutLastFM()
                            message = nil
                        } catch {
                            messageKind = .error
                            message = "Couldn't log out of Last.fm. " + ConnectionMessage.text(for: error, service: "Last.fm")
                        }
                    }
                } message: {
                    Text("Plays stop going to Last.fm until you log in again. Your API key stays saved.")
                }
        }
    }

    @ViewBuilder
    private var keySection: some View {
        Section {
            if let keys = lastfm.keys {
                LabeledContent("API key") {
                    Text(keys.source == .own ? "Yours, ending \(String(keys.apiKey.suffix(4)))" : "Built into this app")
                        .foregroundStyle(.secondary)
                }
                if keys.source == .own {
                    Button(showingKeyForm ? "Cancel" : "Replace Key…") { showKeyForm(!showingKeyForm) }
                        .disabled(busy == .saving)
                    Button("Remove Key", role: .destructive) { confirmingRemoveKey = true }
                        .disabled(busy != nil)
                        .confirmationDialog("Remove your Last.fm key?", isPresented: $confirmingRemoveKey, titleVisibility: .visible) {
                            Button("Remove Key", role: .destructive) {
                                do {
                                    try model.removeLastFMKey()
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
                } else {
                    Button(showingKeyForm ? "Cancel" : "Use My Own Key…") { showKeyForm(!showingKeyForm) }
                        .disabled(busy == .saving)
                }
            }
        }
        if showingKeyForm {
            keyForm
        }
    }

    // MARK: Actions

    /// Opens or closes the key form. A message belongs to the place it was
    /// shown in; left set, a key error would reappear under another section.
    private func showKeyForm(_ shown: Bool) {
        showingKeyForm = shown
        message = nil
    }

    private func saveKey() {
        guard busy == nil, !apiKey.isBlank, !secret.isBlank else { return }
        busy = .saving
        message = nil
        Task {
            do {
                try await model.saveLastFMKey(apiKey: apiKey, sharedSecret: secret)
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
        Task {
            do {
                let callback = try await webAuthenticationSession.authenticate(
                    using: url, callbackURLScheme: LastFMAuth.callbackScheme
                )
                try await model.completeLastFMLogin(callbackURL: callback)
            } catch ASWebAuthenticationSessionError.canceledLogin {
                // The user closed the sheet.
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
                let (kind, text) = Self.recheckResult(try await model.recheckLastFMKey())
                messageKind = kind
                message = text
            } catch {
                messageKind = .error
                message = ConnectionMessage.text(for: error, service: "Last.fm")
            }
            busy = nil
        }
    }

    /// What Check Again found once plays were sent with the key: getting a
    /// token proves little, since Last.fm hands one to any key.
    private static func recheckResult(_ state: ServiceState) -> (InlineMessage.Kind, String) {
        switch state {
        case .keyRejected(let code):
            (.error, "Last.fm answered, but refused the key again when plays were sent (error \(code)).")
        case .failing(let reason):
            (.error, "Last.fm answered, but sending failed: \(reason). ScrobbleKit will retry.")
        case .needsLogin:
            (.error, "Last.fm takes the key again. Log in again to send your plays.")
        case .notConnected:
            (.success, "Last.fm takes the key again. Log in to send your plays.")
        case .ok:
            (.success, "Last.fm accepts the key again. The plays that waited were sent.")
        case .unknown:
            (.success, "Last.fm answered. Nothing was waiting to send, so your next play will show whether it takes the key.")
        }
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
