import Foundation
import SwiftData

/// Reads the plays this device stored without touching the main thread:
/// the fetch, the sort, the limit and the conversion all happen here.
///
/// A model actor created on the main thread runs its work there, so don't
/// construct one directly; use `reading(_:)`, which creates it off the main actor.
@ModelActor
public actor LocalPlaysReader {
    /// The plays source for `ListeningHistory`. The reader is created inside
    /// the nonisolated async closure, so its work never runs on the main thread.
    public nonisolated static func reading(_ container: ModelContainer) -> ListeningHistory.LocalPlays {
        { from, to, limit in
            try await LocalPlaysReader(modelContainer: container).plays(from: from, to: to, limit: limit)
        }
    }

    /// Up to `limit` plays in `from...to`, newest first; none for a limit of 0 or less.
    public func plays(from: Date, to: Date, limit: Int) throws -> [Scrobble] {
        guard limit > 0 else { return [] }
        var descriptor = FetchDescriptor<ScrobbleRecord>(
            predicate: #Predicate { $0.listenedAt >= from && $0.listenedAt <= to },
            sortBy: [SortDescriptor(\.listenedAt, order: .reverse)]
        )
        // A fetchLimit of 0 means no limit, so only set it for a real one.
        if limit < Int.max { descriptor.fetchLimit = limit }
        return try modelContext.fetch(descriptor).map(\.scrobble)
    }
}
