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

    init(startStates: [HQPlayerTransportState] = [.ready], chunks: [String] = []) {
        self.startStates = startStates
        self._chunks = chunks.map { Data($0.utf8) }
    }

    var sent: [String] { lock.withLock { _sent.map { String(decoding: $0, as: UTF8.self) } } }
    var receiveCalls: Int { lock.withLock { _receiveCalls } }

    func start(onState: @escaping @Sendable (HQPlayerTransportState) -> Void) {
        lock.withLock { self.onState = onState }
        for s in startStates { onState(s) }
    }

    func send(_ data: Data) async throws {
        lock.withLock { _sent.append(data) }
    }

    func receive() async throws -> Data {
        try lock.withLock {
            _receiveCalls += 1
            guard !_chunks.isEmpty else { throw HQPlayerError.connectionClosed }
            return _chunks.removeFirst()
        }
    }

    func cancel() {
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
        try await Task.sleep(nanoseconds: 50_000_000)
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
