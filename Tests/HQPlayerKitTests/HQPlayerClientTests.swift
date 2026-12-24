import XCTest
@testable import HQPlayerKit

/// Scripted transport. `start` reports `startStates`; `receive` hands out
/// `chunks` in order and reports EOF when they run out; `cancel` reports
/// `.cancelled` like NWConnection does.
final class FakeTransport: HQPlayerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var onState: (@Sendable (HQPlayerTransportState) -> Void)?
    private var _chunks: [Data]
    private var _sent: [Data] = []
    private var _receiveCalls = 0
    private let startStates: [HQPlayerTransportState]
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    /// When set, `send` throws this.
    var sendError: HQPlayerError? {
        get { lock.withLock { _sendError } }
        set { lock.withLock { _sendError = newValue } }
    }
    private var _sendError: HQPlayerError?

    init(startStates: [HQPlayerTransportState] = [.ready], chunks: [String] = []) {
        self.startStates = startStates
        self._chunks = chunks.map { Data($0.utf8) }
    }

    var sent: [String] { lock.withLock { _sent.map { String(decoding: $0, as: UTF8.self) } } }
    var receiveCalls: Int { lock.withLock { _receiveCalls } }

    func start(onState: @escaping @Sendable (HQPlayerTransportState) -> Void) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            self.onState = onState
            started = true
            defer { startWaiters = [] }
            return startWaiters
        }
        for s in startStates { onState(s) }
        for w in waiters { w.resume() }
    }

    /// Returns once `start` has been called.
    func waitUntilStarted() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if started { return true }
                startWaiters.append(c)
                return false
            }
            if resumeNow { c.resume() }
        }
    }

    func send(_ data: Data) async throws {
        try lock.withLock {
            if let e = _sendError { throw e }
            _sent.append(data)
        }
    }

    /// When set, the first `receive` parks until `releaseParked()`, then
    /// returns `parkedReply`, or throws `connectionClosed` when that is nil.
    var parkFirstReceive = false
    var parkedReply: String?
    private var parked: CheckedContinuation<Void, Never>?
    private var parkedWaiters: [CheckedContinuation<Void, Never>] = []

    /// Returns once a receive is parked.
    func waitUntilParked() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                if parked != nil { return true }
                parkedWaiters.append(c)
                return false
            }
            if now { c.resume() }
        }
    }

    func releaseParked() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { parked = nil }
            return parked
        }
        c?.resume()
    }

    func receive() async throws -> Data {
        let park = lock.withLock { () -> Bool in
            defer { parkFirstReceive = false }
            return parkFirstReceive
        }
        if park {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    parked = c
                    defer { parkedWaiters = [] }
                    return parkedWaiters
                }
                for w in waiters { w.resume() }
            }
            if let reply = lock.withLock({ parkedReply }) { return Data(reply.utf8) }
            throw HQPlayerError.connectionClosed
        }
        return try lock.withLock {
            _receiveCalls += 1
            guard !_chunks.isEmpty else { throw HQPlayerError.connectionClosed }
            return _chunks.removeFirst()
        }
    }

    var cancelCalls: Int { lock.withLock { _cancelCalls } }
    private var _cancelCalls = 0

    func cancel() {
        lock.withLock { _cancelCalls += 1 }
        let handler = lock.withLock { onState }
        DispatchQueue.global().async { handler?(.cancelled) }
    }
}

/// Throws `TimedOut` if `body` doesn't finish within `seconds`. Uses an
/// unstructured task so a body stuck in a never-resumed continuation can't
/// hold the test hostage (a task group would wait for it).
func withTimeout<T: Sendable>(
    _ seconds: Double = 2,
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let once = OnceBox<T>()
    return try await withCheckedThrowingContinuation { cont in
        once.set(cont)
        Task { do { once.finish(.success(try await body())) } catch { once.finish(.failure(error)) } }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            once.finish(.failure(TimedOut()))
        }
    }
}

final class OnceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    func set(_ c: CheckedContinuation<T, Error>) { lock.withLock { cont = c } }
    func finish(_ r: Result<T, Error>) {
        let c: CheckedContinuation<T, Error>? = lock.withLock { defer { cont = nil }; return cont }
        c?.resume(with: r)
    }
}

struct TimedOut: Error {}

final class HQPlayerClientTests: XCTestCase {
    private func client(_ t: FakeTransport) -> HQPlayerClient {
        HQPlayerClient(host: "fake", port: 4321, makeTransport: { _, _ in t })
    }

    private let xmlDecl = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"

    // MARK: Bug 1: status() must not subscribe

    func test_statusRequestsASnapshotNotASubscription() async throws {
        let t = FakeTransport(chunks: [xmlDecl + "<Status state=\"2\" tracks_total=\"3\"/>"])
        let c = client(t)
        try await c.connect()
        let s = try await c.status()
        XCTAssertEqual(s.state, 2)
        XCTAssertEqual(t.sent, [xmlDecl + "<Status subscribe=\"0\"/>"])
    }

    func test_transportPreflightUsesSnapshotStatus() async throws {
        let t = FakeTransport(chunks: [
            xmlDecl + "<Status tracks_total=\"3\" length=\"200\"/>",
            xmlDecl + "<Play result=\"OK\"/>",
            xmlDecl + "<Status tracks_total=\"3\" length=\"200\"/>",
            xmlDecl + "<Seek result=\"OK\"/>",
        ])
        let c = client(t)
        try await c.connect()
        try await c.play()
        try await c.seek(seconds: 10)
        XCTAssertEqual(t.sent, [
            xmlDecl + "<Status subscribe=\"0\"/>",
            xmlDecl + "<Play/>",
            xmlDecl + "<Status subscribe=\"0\"/>",
            xmlDecl + "<Seek position=\"10\"/>",
        ])
    }

    // MARK: Bug 2: connect() must resume on every terminal state

    func test_connectThrowsWhenCancelledBeforeReady() async throws {
        let t = FakeTransport(startStates: [.other, .cancelled])
        let c = client(t)
        do {
            try await withTimeout { try await c.connect() }
            XCTFail("connect should throw")
        } catch is TimedOut {
            XCTFail("connect() never returned (leaked continuation)")
        } catch {
            XCTAssertEqual(error as? HQPlayerError, .connectionClosed)
        }
    }

    func test_disconnectDuringPendingConnectMakesConnectThrow() async throws {
        let t = FakeTransport(startStates: [.other]) // never becomes ready
        let c = client(t)
        let pending = Task { try await c.connect() }
        await t.waitUntilStarted()
        await c.disconnect()
        do {
            try await withTimeout { try await pending.value }
            XCTFail("connect should throw")
        } catch is TimedOut {
            XCTFail("connect() never returned after disconnect (leaked continuation)")
        } catch {
            XCTAssertEqual(error as? HQPlayerError, .connectionClosed)
        }
    }

    func test_connectCanBeRetriedAfterACancelledAttempt() async throws {
        let first = FakeTransport(startStates: [.cancelled])
        let second = FakeTransport(chunks: [xmlDecl + "<GetInfo engine=\"5.36.3\"/>"])
        let box = TransportQueue([first, second])
        let c = HQPlayerClient(host: "fake", port: 4321, makeTransport: { _, _ in box.next() })
        do { try await withTimeout { try await c.connect() } } catch {}
        try await withTimeout { try await c.connect() }
        let info = try await c.getInfo()
        XCTAssertEqual(info.engine, "5.36.3")
    }

    func test_connectThrowsOnFailure() async throws {
        let t = FakeTransport(startStates: [.failed("refused")])
        let c = client(t)
        do {
            try await withTimeout { try await c.connect() }
            XCTFail("connect should throw")
        } catch {
            XCTAssertEqual(error as? HQPlayerError, .connectionFailed("refused"))
        }
    }

    func test_cancellingTheCallerEndsAPendingConnect() async throws {
        let t = FakeTransport(startStates: [.other]) // never becomes ready
        let c = client(t)
        let pending = Task { try await c.connect() }
        await t.waitUntilStarted()
        pending.cancel()
        do {
            try await withTimeout { try await pending.value }
            XCTFail("connect should throw")
        } catch is TimedOut {
            XCTFail("connect() ignored the caller's cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
        // The cancelled attempt left nothing behind: the client is not connected.
        do {
            _ = try await c.getInfo()
            XCTFail("should not be connected")
        } catch {}
    }

    // MARK: I/O errors latch

    func test_sendFailureLatchesTheClient() async throws {
        let t = FakeTransport(chunks: [xmlDecl + "<GetInfo engine=\"5\"/>"])
        let c = client(t)
        try await c.connect()
        t.sendError = .sendFailed("broken pipe")
        do { _ = try await c.getInfo(); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? HQPlayerError, .sendFailed("broken pipe"))
        }
        t.sendError = nil
        do { _ = try await c.getInfo(); XCTFail("latched client should throw") } catch {
            XCTAssertEqual(error as? HQPlayerError, .sendFailed("broken pipe"))
        }
        XCTAssertTrue(t.sent.isEmpty, "a latched client must not touch the socket")
    }

    func test_receiveFailureLatchesTheClient() async throws {
        let t = FakeTransport(chunks: []) // EOF on first read
        let c = client(t)
        try await c.connect()
        do { _ = try await c.getInfo(); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? HQPlayerError, .connectionClosed)
        }
        do { _ = try await c.status(); XCTFail("latched client should throw") } catch {
            XCTAssertEqual(error as? HQPlayerError, .connectionClosed)
        }
        XCTAssertEqual(t.sent.count, 1, "the second call must not send")
    }

    func test_connectReconnectsAfterEOFOnAReply() async throws {
        let first = FakeTransport(chunks: []) // EOF on the first read
        let second = FakeTransport(chunks: [xmlDecl + "<GetInfo engine=\"5.36.3\"/>"])
        let box = TransportQueue([first, second])
        let c = HQPlayerClient(host: "fake", port: 4321, makeTransport: { _, _ in box.next() })
        try await c.connect()
        do { _ = try await c.getInfo(); XCTFail("should throw") } catch {
            XCTAssertEqual(error as? HQPlayerError, .connectionClosed)
        }
        try await withTimeout { try await c.connect() }
        let info = try await c.getInfo()
        XCTAssertEqual(info.engine, "5.36.3")
        XCTAssertEqual(second.sent.count, 1)
    }

    func test_staleSendFailingAfterReconnectLeavesTheNewConnectionAlone() async throws {
        let first = FakeTransport(chunks: []) // second read: EOF
        first.parkFirstReceive = true
        let second = FakeTransport(chunks: [
            xmlDecl + "<GetInfo engine=\"5.36.3\"/>",
            xmlDecl + "<Status state=\"2\"/>",
        ])
        let box = TransportQueue([first, second])
        let c = HQPlayerClient(host: "fake", port: 4321, makeTransport: { _, _ in box.next() })
        try await c.connect()
        let stale = Task { try await c.getInfo() } // parks on the old connection
        await first.waitUntilParked()
        do { _ = try await c.status(); XCTFail("should throw") } catch {} // EOF on the old one
        try await withTimeout { try await c.connect() }
        let info = try await c.getInfo()
        XCTAssertEqual(info.engine, "5.36.3")
        first.releaseParked() // the stale send now fails
        do { _ = try await stale.value; XCTFail("stale send should throw") } catch {}
        let s = try await c.status()
        XCTAssertEqual(s.state, 2, "the new connection must still work")
        XCTAssertEqual(second.cancelCalls, 0, "the stale send must not cancel the new connection")
    }

    func test_staleReceiveReturningBytesAfterReconnectLeavesTheNewBufferAlone() async throws {
        let first = FakeTransport(chunks: []) // second read: EOF
        first.parkFirstReceive = true
        // Bytes that arrive on the old connection after the reconnect.
        first.parkedReply = xmlDecl + "<GetInfo engine=\"stale\"/>" + xmlDecl + "<Status state=\"9\"/>"
        let second = FakeTransport(chunks: [
            xmlDecl + "<GetInfo engine=\"5.36.3\"/>",
            xmlDecl + "<Status state=\"2\"/>",
        ])
        let box = TransportQueue([first, second])
        let c = HQPlayerClient(host: "fake", port: 4321, makeTransport: { _, _ in box.next() })
        try await c.connect()
        let stale = Task { try await c.getInfo() } // parks on the old connection
        await first.waitUntilParked()
        do { _ = try await c.status(); XCTFail("should throw") } catch {} // EOF on the old one
        try await withTimeout { try await c.connect() }
        let info = try await c.getInfo()
        XCTAssertEqual(info.engine, "5.36.3")
        first.releaseParked()
        do {
            let staleInfo = try await stale.value
            XCTFail("stale send should throw, got \(staleInfo)")
        } catch {
            XCTAssertEqual(error as? HQPlayerError, .connectionClosed)
        }
        let s = try await c.status()
        XCTAssertEqual(s.state, 2, "the new connection's reply must not come from the old one's bytes")
    }

    // MARK: Stray pushes are not replies

    func test_bufferedStatusPushIsSkippedForGetInfo() async throws {
        let t = FakeTransport(chunks: [
            xmlDecl + "<Status state=\"2\"/>" + xmlDecl + "<GetInfo engine=\"5.36.3\" name=\"chef\"/>",
        ])
        let c = client(t)
        try await c.connect()
        let info = try await c.getInfo()
        XCTAssertEqual(info.engine, "5.36.3")
        XCTAssertEqual(info.name, "chef")
    }

    func test_replyWithADifferentRootIsStillAccepted() async throws {
        // Reply names aren't verified for every command: only Status pushes
        // are skipped, anything else is taken as the reply.
        let t = FakeTransport(chunks: [xmlDecl + "<VolumeReply result=\"OK\"/>"])
        let c = client(t)
        try await c.connect()
        try await withTimeout { try await c.volumeUp() }
    }

    func test_statusReplyIsNotSkippedForStatus() async throws {
        let t = FakeTransport(chunks: [xmlDecl + "<Status state=\"1\"/>"])
        let c = client(t)
        try await c.connect()
        let s = try await c.status()
        XCTAssertEqual(s.state, 1)
    }

    func test_tooManyStatusPushesThrow() async throws {
        let push = xmlDecl + "<Status state=\"2\"/>"
        let t = FakeTransport(chunks: Array(repeating: push, count: 20))
        let c = client(t)
        try await c.connect()
        do {
            _ = try await withTimeout { try await c.getInfo() }
            XCTFail("should throw")
        } catch is TimedOut {
            XCTFail("hung")
        } catch {
            guard case .parseFailure? = error as? HQPlayerError else {
                return XCTFail("got \(error)")
            }
        }
    }

    // MARK: Bug 3: one document per reply

    func test_twoDocumentsInOneChunkAreTwoReplies() async throws {
        let t = FakeTransport(chunks: [
            xmlDecl + "<GetInfo engine=\"5.36.3\" name=\"chef\"/>\n"
                + xmlDecl + "<Status state=\"2\"/>",
        ])
        let c = client(t)
        try await c.connect()
        let info = try await c.getInfo()
        XCTAssertEqual(info.engine, "5.36.3")
        XCTAssertEqual(info.name, "chef")
        // The second document was already buffered: no further read needed.
        let s = try await c.status()
        XCTAssertEqual(s.state, 2)
        XCTAssertEqual(t.receiveCalls, 1)
    }

    func test_oneDocumentSplitAcrossChunks() async throws {
        let t = FakeTransport(chunks: [
            xmlDecl + "<GetFilters><Filter index=\"1\" name=\"a\"/><Fil",
            "ter index=\"2\" name=\"b\"/></GetFil",
            "ters>",
        ])
        let c = client(t)
        try await c.connect()
        let filters = try await c.getFilters()
        XCTAssertEqual(filters.map(\.name), ["a", "b"])
    }

    func test_documentEndingMidChunkLeavesRestForNextReply() async throws {
        let t = FakeTransport(chunks: [
            xmlDecl + "<SetFilter result=\"OK\"/>" + xmlDecl + "<SetRa",
            "te result=\"OK\"/>",
        ])
        let c = client(t)
        try await c.connect()
        try await c.setFilter(value: "1")
        try await c.setRate(value: 44100)
    }
}

final class TransportQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [FakeTransport]
    init(_ items: [FakeTransport]) { self.items = items }
    func next() -> FakeTransport { lock.withLock { items.removeFirst() } }
}

final class HQPlayerFramingTests: XCTestCase {
    func test_firstElementEndSplitsTwoDocuments() {
        let a = "<?xml version=\"1.0\"?><A x=\"1\"><B/></A>"
        let b = "\n<?xml version=\"1.0\"?><C/>"
        let data = Data((a + b).utf8)
        let end = HQPlayerCodec.firstElementEnd(data)
        XCTAssertEqual(end, data.startIndex + a.utf8.count)
    }

    func test_firstElementEndIsNilWhenIncomplete() {
        XCTAssertNil(HQPlayerCodec.firstElementEnd(Data("<?xml version=\"1.0\"?><A><B/>".utf8)))
        XCTAssertNil(HQPlayerCodec.firstElementEnd(Data("\n".utf8)))
    }

    func test_firstElementEndSelfClosingRoot() {
        let a = "<?xml version=\"1.0\"?><Status a=\"x>y\"/>"
        let data = Data((a + "<Next/>").utf8)
        XCTAssertEqual(HQPlayerCodec.firstElementEnd(data), data.startIndex + a.utf8.count)
    }
}
