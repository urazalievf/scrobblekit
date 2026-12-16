import Foundation

/// "Love this track" for Siri and Shortcuts: Last.fm's `track.love`, and
/// ListenBrainz's recording feedback, which needs the MusicBrainz recording.
public enum Love {
    /// The longest answer: Siri says it, and Shortcuts shows it.
    static let maxLength = 90

    /// Sends to every connected service that can take it and returns one
    /// sentence saying what happened, at most `maxLength` characters: when
    /// the names make it longer, it names the track alone, then "it".
    public static func send(
        _ target: Scrobble, recordingMBID: String?,
        lastfm: LastFMClient?, lastfmSession: String?,
        listenbrainz: ListenBrainzClient, listenbrainzToken: String?
    ) async -> String {
        var loved: [String] = []
        var problems: [String] = []
        if let lastfm, let lastfmSession {
            do {
                try await lastfm.love(artist: target.artist, track: target.track, sessionKey: lastfmSession)
                loved.append("Last.fm")
            } catch LastFMError.proRequired {
                problems.append("Last.fm loves need a Pro key")
            } catch {
                problems.append("Last.fm didn't accept it")
            }
        }
        if let listenbrainzToken {
            if let recordingMBID {
                do {
                    try await listenbrainz.love(recordingMBID: recordingMBID, token: listenbrainzToken)
                    loved.append("ListenBrainz")
                } catch {
                    problems.append("ListenBrainz didn't accept it")
                }
            } else {
                problems.append("ListenBrainz needs a MusicBrainz match")
            }
        }
        guard !loved.isEmpty || !problems.isEmpty else { return "Connect ListenBrainz or Last.fm first." }
        var why = ""
        if !problems.isEmpty {
            let text = ListeningSummary.list(problems)
            why = " " + text.prefix(1).uppercased() + text.dropFirst() + "."
        }
        let sentences = ["\(target.track) by \(target.artist)", target.track, "it"].map { song in
            (loved.isEmpty ? "Couldn't love \(song)." : "Loved \(song) on \(ListeningSummary.list(loved)).") + why
        }
        return sentences.first { $0.count <= maxLength } ?? sentences[sentences.count - 1]
    }
}
