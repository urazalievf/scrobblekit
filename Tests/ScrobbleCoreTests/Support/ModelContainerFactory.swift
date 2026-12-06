import SwiftData
@testable import ScrobbleCore

enum ModelContainerFactory {
    /// The app's schema in memory, so each test starts empty.
    static func inMemory() throws -> ModelContainer {
        try ModelContainer(
            for: ScrobbleRecord.self, MBIDCache.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }
}
