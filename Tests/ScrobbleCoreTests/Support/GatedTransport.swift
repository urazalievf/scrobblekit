import Foundation
@testable import ScrobbleCore

/// Holds the first request until the test releases it, so a test can act
/// while a request is in flight (change the key, start another flush).
/// Every request, the first included, is answered by `inner`, in the order
/// they reach it: the held request reaches it only once released.
final class GatedTransport: HTTPTransport, @unchecked Sendable {
    let inner: StubTransport
    /// Yields once the first request is being held.
    let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let released: AsyncStream<Void>
    private let releaseContinuation: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var isFirst = true

    init(_ inner: StubTransport) {
        self.inner = inner
        (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        (released, releaseContinuation) = AsyncStream<Void>.makeStream()
    }

    func release() {
        releaseContinuation.yield()
    }

    /// Waits until the first request is held.
    func waitUntilHeld() async {
        var iterator = entered.makeAsyncIterator()
        _ = await iterator.next()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let hold = lock.withLock {
            defer { isFirst = false }
            return isFirst
        }
        if hold {
            enteredContinuation.yield()
            var iterator = released.makeAsyncIterator()
            _ = await iterator.next()
        }
        return try await inner.send(request)
    }
}

/// A value a `@Sendable` credentials closure can read while a test changes it.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
