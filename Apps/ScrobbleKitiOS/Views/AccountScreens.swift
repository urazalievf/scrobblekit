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
                // No line under the name: step 1 says what connecting needs.
                AccountHeader(
                    kind: .listenbrainz,
                    title: model.listenbrainzUser ?? "ListenBrainz",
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
        // The header already shows the account and its status.
        Section {
            // The header says it's retrying; this says why, in plain words.
            if case .failing(let reason) = model.queue.status.listenbrainz {
                Text(reason).font(.footnote).foregroundStyle(.orange)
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
                           message: "Disconnect, then paste your new token. Plays wait here until then.")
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
                    Text("New plays wait here until you connect again.")
                }
        }
    }

    @ViewBuilder
    private var setup: some View {
        Section("How to connect") {
            SetupStep(1, "Sign in to ListenBrainz", detail: "Free, with a MusicBrainz account.")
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
            SetupStep(3, "Paste it below")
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
                SteadyLabel(busy: isConnecting) {
                    Text("Connect").fontWeight(.semibold)
                } working: {
                    HStack { ProgressView(); Text("Checking…") }
                }
                .frame(maxWidth: .infinity)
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
                AccountHeader(kind: .lastfm, title: lastfm.username ?? "Last.fm", status: model.lastfmStatus)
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
                        SteadyLabel(busy: busy == .checking) { Text("Check Again").fontWeight(.semibold) } working: { ProgressView() }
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
                // Side by side when they fit, one above the other when they
                // don't (large text, a small iPhone), so no word breaks.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { keyLinks }
                    VStack(alignment: .leading, spacing: 8) { keyLinks }
                }
                .font(.callout.weight(.semibold))
                .padding(.top, 2)
            }
            SetupStep(2, "Paste the API key and shared secret")
            SetupStep(3, "Log in with Last.fm")
        }
    }

    @ViewBuilder
    private var keyLinks: some View {
        Link(AccountCopy.lastfmAPIAccountsLink, destination: ServiceLinks.lastfmAPIAccounts)
        Link(AccountCopy.lastfmCreateKeyLink, destination: ServiceLinks.lastfmCreateAPIAccount)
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
                SteadyLabel(busy: busy == .saving) {
                    Text("Check and Save Key").fontWeight(.semibold)
                } working: {
                    HStack { ProgressView(); Text("Checking with Last.fm…") }
                }
                .frame(maxWidth: .infinity)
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
                // Without a key, step 1 above already links to the same page.
                if lastfm.keys != nil {
                    Link(AccountCopy.lastfmFindKeyLink, destination: ServiceLinks.lastfmAPIAccounts)
                }
            }
        }
    }

    @ViewBuilder
    private var noKey: some View {
        Section {
            NavigationLink(value: ServiceKind.listenbrainz) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AccountCopy.lastfmUseListenBrainz).fontWeight(.semibold)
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
                SteadyLabel(busy: busy == .loggingIn) {
                    Label("Log In with Last.fm", systemImage: "person.crop.circle.badge.checkmark")
                        .fontWeight(.semibold)
                } working: {
                    HStack { ProgressView(); Text("Waiting for Last.fm…") }
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(busy != nil || model.queue.status.lastfm.isKeyRejected)
            if let message, placement == .login {
                InlineMessage(message, kind: messageKind)
            }
        } footer: {
            Text("Choose Yes, Allow Access on Last.fm.")
        }
    }

    @ViewBuilder
    private func account(_ user: String) -> some View {
        // The header already shows the account and its status.
        Section {
            // The header says it's retrying; this says why, in plain words.
            if case .failing(let reason) = model.queue.status.lastfm {
                Text(reason).font(.footnote).foregroundStyle(.orange)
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
                    Button { showKeyForm(!showingKeyForm) } label: {
                        SteadyTitle(showingKeyForm ? "Cancel" : "Replace Key…", among: ["Cancel", "Replace Key…"])
                    }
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
                    Button { showKeyForm(!showingKeyForm) } label: {
                        SteadyTitle(showingKeyForm ? "Cancel" : "Use My Own Key…", among: ["Cancel", "Use My Own Key…"])
                    }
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
        case .keyRejected:
            (.error, "Last.fm still refuses the key.")
        case .failing:
            (.error, "Last.fm takes the key, but sending failed. ScrobbleKit will retry.")
        case .needsLogin:
            (.error, "Last.fm takes the key again. Log in again to send your plays.")
        case .notConnected:
            (.success, "Last.fm takes the key again. Log in to send your plays.")
        case .ok:
            (.success, "Last.fm accepts the key again. The plays that waited were sent.")
        case .unknown:
            (.success, "Last.fm answered. Your next play will show if it takes the key.")
        }
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
