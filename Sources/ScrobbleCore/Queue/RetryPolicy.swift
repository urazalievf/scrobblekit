import Foundation

/// When to retry a record after a failed send.
///
/// A failure that may be the play's fault waits 30 s, 2 min, 10 min, 1 h,
/// 6 h, then every 24 h, and the 10th marks the play permanently failed. A
/// transient failure (no connection, a timeout, the service down or limiting
/// requests) waits 30 s, 2 min, 10 min, then every hour, and never uses up
/// the play's tries: a week offline doesn't give anything up.
///
/// HTTP 500 and Last.fm's error 8 are transient too, but one play can cause
/// them (`mayBeCausedByAPlay`). Once a batch's plays have waited the longest
/// transient wait, the queue splits the batch to find the play, which counts
/// a try in a flush where the service took another play. Sent alone after
/// that, it also counts while the service took a play in the last 15
/// minutes, unless a new play has failed the same way since.
public enum RetryPolicy {
    public static let schedule: [TimeInterval] = [30, 2 * 60, 10 * 60, 60 * 60, 6 * 60 * 60, 24 * 60 * 60]
    public static let transientSchedule: [TimeInterval] = [30, 2 * 60, 10 * 60, 60 * 60]
    public static let maxAttempts = 10

    /// Wait after the given failed attempt (1-based). Attempts past the end
    /// of the schedule use its last value, 24 h.
    public static func delay(afterAttempt attempt: Int) -> TimeInterval {
        schedule[min(max(attempt, 1), schedule.count) - 1]
    }

    /// Wait after the given transient failure in a row (1-based). Past the
    /// end of the schedule it stays at an hour.
    public static func delay(afterTransientFailure failure: Int) -> TimeInterval {
        transientSchedule[min(max(failure, 1), transientSchedule.count) - 1]
    }

    /// True once the record has waited the longest transient wait: a
    /// server error on its batch is then looked into (`mayBeCausedByAPlay`).
    public static func reachedTransientCap(_ record: ScrobbleRecord) -> Bool {
        record.transientFailures >= transientSchedule.count
    }

    /// True while the record waits only because sending failed for reasons
    /// that weren't its fault. Once the service takes a request again, the
    /// wait is over.
    public static func waitsOnlyOnTransientErrors(_ record: ScrobbleRecord) -> Bool {
        record.attempts == 0 && record.transientFailures > 0
    }

    /// Stores the error and sets the next attempt time. A failure counts as
    /// an attempt unless it's `transient`. `minimumDelay` (a server's
    /// Retry-After, Last.fm's daily limit) lengthens the wait but never
    /// shortens it, and is kept in `retryAfter`. A failure that gives the
    /// record up leaves `givenUpError` as its error when there is one: the
    /// queue won't send it again, so the line asks the user to.
    public static func recordFailure(
        on record: ScrobbleRecord, error: String, givenUpError: String? = nil, transient: Bool = false, now: Date = Date(),
        minimumDelay: TimeInterval? = nil
    ) {
        record.lastError = error
        record.retryAfter = minimumDelay.flatMap { $0 > 0 ? now.addingTimeInterval($0) : nil }
        if transient {
            record.transientFailures += 1
            let wait = max(delay(afterTransientFailure: record.transientFailures), minimumDelay ?? 0)
            record.nextAttemptAt = now.addingTimeInterval(wait)
            return
        }
        record.attempts += 1
        if record.attempts >= maxAttempts {
            record.permanentlyFailed = true
            record.lastError = givenUpError ?? error
            record.nextAttemptAt = nil
        } else {
            let wait = max(delay(afterAttempt: record.attempts), minimumDelay ?? 0)
            record.nextAttemptAt = now.addingTimeInterval(wait)
        }
    }

    /// True for errors that say nothing about the play: no connection, a
    /// timeout, the service down (Last.fm 8, 11 and 16, HTTP 5xx, a success
    /// the clients can't read, such as a maintenance page) or limiting
    /// requests (Last.fm 29, HTTP 429). Sending the same play later can work.
    public static func isTransient(_ error: Error) -> Bool {
        switch error {
        case let error as URLError:
            return transientNetworkErrors.contains(error.code)
        case let error as LastFMError:
            if case .httpStatus(let status) = error { return status == 429 || (500..<600).contains(status) }
            return error == .serviceOffline || error == .temporaryError || error == .rateLimitExceeded || error.code == 8
                || error == .unexpectedResponse
        case let error as ListenBrainzError:
            switch error {
            case .rateLimited, .unexpectedResponse: return true
            case .httpStatus(let status): return (500..<600).contains(status)
            default: return false
            }
        default:
            return false
        }
    }

    /// HTTP 500 without a Last.fm error code, or Last.fm's error 8
    /// ("operation failed, try again"): the server failed on the request.
    /// Usually the service is down, but one play the server chokes on gets
    /// it for its whole batch. 502, 503 and 504 come from a gateway or a
    /// maintenance page in front of the server and say nothing about the
    /// plays.
    public static func mayBeCausedByAPlay(_ error: Error) -> Bool {
        switch error {
        case let error as LastFMError:
            if case .httpStatus(let status) = error { return status == 500 }
            return error.code == 8
        case let error as ListenBrainzError:
            return error == .httpStatus(500)
        default:
            return false
        }
    }

    /// The device has no usable connection right now.
    private static let transientNetworkErrors: Set<URLError.Code> = [
        .notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
        .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
        // A Wi-Fi login page answering in the service's place.
        .secureConnectionFailed,
    ]

    /// True when the record still has a service to send to, hasn't given up,
    /// and its wait (if any) is over. A listen ListenBrainz refused, or a
    /// play Last.fm ignored, is no longer owed to that service.
    ///
    /// With `retryingWaits` (Sync Now), a wait that comes only from
    /// transient errors is over too, unless the server asked for it
    /// (`retryAfter`). A wait after a counted try is kept. Either way, a
    /// flush also sends the plays waiting only on transient errors, server
    /// waits included, once the same service takes a play in it
    /// (`ScrobbleQueue.flush`).
    public static func isDue(_ record: ScrobbleRecord, now: Date = Date(), retryingWaits: Bool = false) -> Bool {
        guard !record.permanentlyFailed, record.owesLastFM || record.owesListenBrainz else { return false }
        guard let next = record.nextAttemptAt, next > now else { return true }
        return retryingWaits && waitsOnlyOnTransientErrors(record) && (record.retryAfter.map { $0 <= now } ?? true)
    }
}
