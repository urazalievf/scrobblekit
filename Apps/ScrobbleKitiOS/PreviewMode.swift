#if DEBUG
import Foundation
import ScrobbleCore

/// Debug builds only. `-ScrobbleKitPreview YES` runs the app on an in-memory
/// database and Keychain, with settings of its own that are emptied at each
/// launch. It never reads the real Keychain or the plays saved on the
/// iPhone, doesn't follow the music player or read Recently Played, and
/// sends nothing. Apple Music access shows as allowed. For screenshots:
///
///     -ScrobbleKitPreviewListenBrainz <user>   ListenBrainz connected (made up, see `PreviewKeychain`)
///     -ScrobbleKitPreviewLastFM <user>         Last.fm with the user's own key, logged in
///     -ScrobbleKitPreviewLastFMKey YES         Last.fm with the user's own key, not logged in
///     -ScrobbleKitSamplePlays YES              four weeks of made-up plays and a made-up track
///                                              playing; turns the preview on by itself
///     -onboardingComplete YES                  skip onboarding
///     -ScrobbleKitOpen scrobbles|charts|settings|listenbrainz|lastfm   the screen to open
enum PreviewMode {
    static let isOn = UserDefaults.standard.bool(forKey: "ScrobbleKitPreview") || SamplePlays.isRequested

    /// Settings the app, its queue and Recently Played keep (such as the
    /// last sync or a refused key), apart from the real app's and emptied at
    /// each launch. Call it once: each call empties it again.
    static func defaults() -> UserDefaults {
        let name = "ScrobbleKitPreview"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
#endif
