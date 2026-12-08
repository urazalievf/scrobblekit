import AppIntents
import MusicKit
import ScrobbleCore

// App Store Connect rejects the music service's company name in App Intents
// (CI greps this folder for it), so replies say "Music access".

/// "Sync Scrobbles" for Shortcuts and Siri: polls Recently Played and sends
/// what's waiting. Meant for an hourly Personal Automation in Shortcuts,
/// which catches plays that background refresh missed.
struct SyncNowIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Scrobbles"
    static let description = IntentDescription(
        "Checks Recently Played and sends waiting scrobbles to ListenBrainz and Last.fm."
    )
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = AppModel.shared
        let report = await model.sync()
        let reply = Self.reply(
            report: report, listenbrainz: model.listenbrainzUser != nil, lastfm: model.lastfmUser != nil,
            musicAccess: model.musicAccess, pending: model.pendingCount, unsent: model.unsentCount()
        )
        return .result(dialog: "\(reply)")
    }

    /// Names only the connected services, counts the plays still on the
    /// phone when none is, and says when Music access stops new plays from
    /// being found.
    static func reply(
        report: FlushReport, listenbrainz: Bool, lastfm: Bool,
        musicAccess: MusicAuthorization.Status, pending: Int, unsent: Int
    ) -> String {
        var sentences: [String] = []
        switch musicAccess {
        case .authorized: break
        case .restricted: sentences.append("Music access is restricted on this iPhone, so new plays can't be found.")
        default: sentences.append("ScrobbleKit can't find new plays without Music access. Open ScrobbleKit to allow it.")
        }

        if !listenbrainz && !lastfm {
            let waiting = switch unsent {
            case 0: "Nothing was sent: no account is connected."
            case 1: "1 play is waiting on this iPhone because no account is connected."
            default: "\(unsent) plays are waiting on this iPhone because no account is connected."
            }
            sentences.append(waiting + " Connect ListenBrainz or Last.fm in ScrobbleKit.")
            return sentences.joined(separator: " ")
        }

        var sent: [String] = []
        if listenbrainz { sent.append("\(report.listenbrainzSent) to ListenBrainz") }
        if lastfm { sent.append("\(report.lastfmSent) to Last.fm") }
        if report.listenbrainzSent + report.lastfmSent > 0 {
            sentences.append("Sent \(sent.joined(separator: " and ")).")
            if pending > 0 { sentences.append("\(pending) still waiting.") }
        } else if pending > 0 {
            sentences.append(pending == 1 ? "Nothing sent. 1 play is still waiting." : "Nothing sent. \(pending) plays are still waiting.")
        } else {
            sentences.append("All caught up.")
        }
        return sentences.joined(separator: " ")
    }
}

/// The app whose state the intents read.
typealias IntentHost = AppModel

/// Siri phrases have to include the app name.
struct ScrobbleKitShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncNowIntent(),
            phrases: ["Sync scrobbles in \(.applicationName)", "\(.applicationName) sync scrobbles"],
            shortTitle: "Sync Scrobbles",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: ListeningOnDayIntent(),
            phrases: ["What did I listen to in \(.applicationName)", "\(.applicationName) what did I play today"],
            shortTitle: "What I Played",
            systemImageName: "calendar"
        )
        AppShortcut(
            intent: TopArtistsIntent(),
            phrases: ["My top artists in \(.applicationName)", "Top artists \(\.$period) in \(.applicationName)"],
            shortTitle: "Top Artists",
            systemImageName: "music.mic"
        )
        AppShortcut(
            intent: TopTracksIntent(),
            phrases: ["My top tracks in \(.applicationName)", "Top tracks \(\.$period) in \(.applicationName)"],
            shortTitle: "Top Tracks",
            systemImageName: "music.note.list"
        )
        AppShortcut(
            intent: LoveTrackIntent(),
            phrases: ["Love this song in \(.applicationName)", "\(.applicationName) love this song"],
            shortTitle: "Love This Song",
            systemImageName: "heart"
        )
    }
}
