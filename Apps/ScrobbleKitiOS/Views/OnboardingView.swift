import ScrobbleCore
import SwiftUI

/// First launch: what ScrobbleKit does, what iOS lets it catch (honestly),
/// the Apple Music permission, and where plays go.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var page = 0
    @State private var account: ServiceKind?
    let onFinish: () -> Void

    private let pageCount = 4

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                welcome.tag(0)
                limits.tag(1)
                permission.tag(2)
                connect.tag(3)
            }
            // The system dots sit over the page's bottom, as in 0.5.0; at
            // accessibility sizes they would cover text, so they go below it.
            .tabViewStyle(.page(indexDisplayMode: dynamicTypeSize.isAccessibilitySize ? .never : .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            .animation(.smooth, value: page)
            #if DEBUG
            .task {
                let start = UserDefaults.standard.integer(forKey: "ScrobbleKitOnboardingPage")
                if (1..<pageCount).contains(start) { page = start }
            }
            #endif

            if dynamicTypeSize.isAccessibilitySize {
                PageDots(page: page, count: pageCount)
                    .padding(.vertical, 12)
            }

            Button {
                if page < pageCount - 1 {
                    withAnimation(.smooth) { page += 1 }
                } else {
                    onFinish()
                }
            } label: {
                Text(page < pageCount - 1 ? "Continue" : (anyConnected ? "Get Started" : "Skip for Now"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .sheet(item: $account) { kind in
            NavigationStack {
                AccountScreen(kind: kind)
                    .accountDestinations()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { account = nil }
                        }
                    }
            }
        }
    }

    private var anyConnected: Bool {
        model.listenbrainzUser != nil || model.lastfmUser != nil
    }

    private var welcome: some View {
        OnboardingPage(symbol: "waveform", title: "ScrobbleKit") {
            Text("Sends what you play in Apple Music to ListenBrainz, and to Last.fm if you use it.")
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
    }

    private var limits: some View {
        OnboardingPage(symbol: "clock.arrow.circlepath", title: "What iPhone allows") {
            VStack(alignment: .leading, spacing: 14) {
                Point(symbol: "bolt.fill", title: "While the app is open",
                      text: "Plays are caught in real time.")
                Point(symbol: "moon.zzz.fill", title: "In the background",
                      text: "iOS lets it check Recently Played now and then.")
                Point(symbol: "arrow.triangle.2.circlepath", title: "With Shortcuts",
                      text: "Run “Sync Scrobbles” when your headphones or CarPlay disconnect.")
                Point(symbol: "laptopcomputer", title: "With a Mac",
                      text: "ScrobbleKit for Mac can catch your iPhone's plays too.")
                Text("Expect 85–95% of plays from the iPhone alone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        }
    }

    private var permission: some View {
        OnboardingPage(symbol: "music.note", title: "Apple Music access") {
            VStack(spacing: 16) {
                Text("ScrobbleKit needs to see what you play. Only your scrobbles leave this iPhone.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                if model.musicAuthorized {
                    Label("Access allowed", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.headline)
                        .transition(.scale.combined(with: .opacity))
                } else {
                    // Once turned down, iOS doesn't ask again: say how to allow it instead.
                    if model.musicAccess != .notDetermined, let note = model.musicAccess.note {
                        Text(note)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    MusicAccessButton(allowTitle: "Allow Access")
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                }
            }
            .animation(.smooth, value: model.musicAccess)
        }
    }

    private var connect: some View {
        OnboardingPage(symbol: "paperplane.fill", title: "Where should plays go?") {
            VStack(spacing: 12) {
                Text("Connect one or both. Plays wait on this iPhone until then.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
                accountButton(.listenbrainz, user: model.listenbrainzUser, status: model.listenbrainzStatus)
                accountButton(.lastfm, user: model.lastfmUser, status: model.lastfmStatus)
            }
        }
    }

    private func accountButton(_ kind: ServiceKind, user: String?, status: AccountStatus) -> some View {
        Button {
            account = kind
        } label: {
            HStack {
                AccountSummaryRow(kind: kind, user: user, status: status, iconSize: 40, showsTagline: true)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct OnboardingPage<Content: View>: View {
    let symbol: String
    let title: String
    let content: Content
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(symbol: String, title: String, @ViewBuilder content: () -> Content) {
        self.symbol = symbol
        self.title = title
        self.content = content()
    }

    /// The usual layout when it fits; at large text sizes or on a small
    /// iPhone the same page scrolls instead of being cut off.
    var body: some View {
        ViewThatFits(in: .vertical) {
            page
            ScrollView {
                page
                    .padding(.top, 24)
                    // Clear of the system page dots, which sit over the
                    // bottom; at accessibility sizes the dots are below the page.
                    .padding(.bottom, dynamicTypeSize.isAccessibilitySize ? 24 : 48)
            }
        }
    }

    private var page: some View {
        VStack(spacing: 22) {
            Spacer()
            Image(systemName: symbol)
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 96, height: 96)
                .background(
                    LinearGradient(
                        colors: [Color(red: 1.0, green: 0.22, blue: 0.40), Color(red: 0.36, green: 0.32, blue: 0.92)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                )
                .shadow(color: .pink.opacity(0.3), radius: 16, y: 8)
            Text(title)
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            content
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 28)
    }
}

/// Where you are in the pages, under them.
private struct PageDots: View {
    let page: Int
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(index == page ? Color.accentColor : Color.secondary.opacity(0.35))
                    .frame(width: 8, height: 8)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(page + 1) of \(count)")
    }
}

private struct Point: View {
    let symbol: String
    let title: String
    let text: String
    /// Grows with the text size, so a large symbol doesn't run into the text.
    @ScaledMetric(relativeTo: .title3) private var symbolWidth = 28

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: symbolWidth)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
