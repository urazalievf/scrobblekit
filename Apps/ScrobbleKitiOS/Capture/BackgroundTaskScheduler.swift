import BackgroundTasks
import ScrobbleCore
import UIKit

/// Two background tasks, both running `AppModel`'s background sync: send
/// what's waiting, check Recently Played, send again. iOS decides when (and
/// whether) they run:
/// - `com.scrobblekit.refresh`: app refresh, asked for every 15 minutes at
///   the earliest. In practice it's often less frequent.
/// - `com.scrobblekit.flush`: processing task with network, asked for
///   overnight.
enum BackgroundTaskScheduler {
    static let refreshID = "com.scrobblekit.refresh"
    static let flushID = "com.scrobblekit.flush"

    static func register() {
        for id in [refreshID, flushID] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
                MainActor.assumeIsolated { run(task) }
            }
        }
    }

    @MainActor
    static func scheduleAll() {
        let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        submit(refresh)

        let flush = BGProcessingTaskRequest(identifier: flushID)
        flush.requiresNetworkConnectivity = true
        flush.requiresExternalPower = false
        flush.earliestBeginDate = nextNight()
        submit(flush)
    }

    /// Completes the task once, when the sync ends. A sync already under way
    /// (the app was just on screen) is joined rather than skipped. When
    /// iOS's time is up the sync is cancelled: it stops at its next step and
    /// network calls end at once, so the task completes promptly.
    @MainActor
    private static func run(_ task: BGTask) {
        scheduleAll()
        let sync = AppModel.shared.startSync()
        task.expirationHandler = { sync.cancel() }
        Task {
            _ = await sync.value
            task.setTaskCompleted(success: !sync.isCancelled)
        }
    }

    /// iOS 27 deprecates `submit(_:)` for `submitTaskRequest(_:)`, which
    /// reports every failure and mustn't run on the main thread. The newer
    /// call needs the iOS 27 SDK (Swift 6.4); older SDKs and iOS 17–26 use
    /// the original one.
    ///
    /// The app schedules as it leaves the screen, so it asks iOS for time
    /// until the request is in: suspended before that, the request may
    /// never be made.
    @MainActor
    private static func submit(_ request: BGTaskRequest) {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            let time = BackgroundTime()
            time.id = UIApplication.shared.beginBackgroundTask(withName: "Schedule \(request.identifier)") {
                time.end()
            }
            Task.detached(priority: .utility) {
                do {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } catch {
                    logFailure(request, error)
                }
                await time.end()
            }
            return
        }
        #endif
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logFailure(request, error)
        }
    }

    private nonisolated static func logFailure(_ request: BGTaskRequest, _ error: Error) {
        Log.capture.error("Couldn't schedule \(request.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
    }

    /// 2 a.m. tonight, or tomorrow if that has passed.
    private static func nextNight() -> Date {
        let calendar = Calendar.current
        let now = Date()
        let twoAM = calendar.date(bySettingHour: 2, minute: 0, second: 0, of: now) ?? now
        return twoAM > now ? twoAM : calendar.date(byAdding: .day, value: 1, to: twoAM) ?? now
    }
}
