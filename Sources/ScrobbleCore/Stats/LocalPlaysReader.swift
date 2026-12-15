import Foundation
import SwiftData

/// Reads the plays this device stored without touching the main thread:
/// the fetch, the sort, the limit and the conversion all happen here.
///
/// Create it where it is used, off the main actor (inside the async closure
/// given to `ListeningHistory`): a model actor created on the main thread
/// runs its work there.
@ModelActor
public actor LocalPlaysReader {
    /// Up to `limit` plays in `from...to`, newest first.
    public func plays(from: Date, to: Date, limit: Int) throws -> [Scrobble] {
        var descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.listenedAt >= from && $0.listenedAt <= to },
            sortBy: [SortDescriptor(\.listenedAt, order: .reverse)]
        )
        if limit < Int.max { descriptor.fetchLimit = max(0, limit) }
        return try modelContext.fetch(descriptor).map(\.scrobble)
    }
}
