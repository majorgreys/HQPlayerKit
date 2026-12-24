import Foundation

/// XML-over-TCP client for HQPlayer Embedded / Desktop on port 4321.
///
/// One actor owns one `NWConnection`. Single in-flight request at a time;
/// concurrent callers serialize naturally on the actor. On any transport
/// failure the client transitions to a terminal disconnected state and all
/// subsequent calls throw. Reconnecting is left to the caller: call
/// `connect()` again.
public actor HQPlayerClient: HQPlayerCommandSink {
    public static let defaultPort: Int = 4321

    public let host: String
    public let port: Int

    private var connection: (any HQPlayerTransport)?
    private var receiveBuffer = Data()
    /// Connection-failure latch. Once set (a `.failed`/`.cancelled` state on
    /// the connection or any I/O error) every subsequent call throws this
    /// without touching the socket. `connect()` is the only thing that clears it.
    private var fatalError: HQPlayerError?
    /// Bumped by every connect() and disconnect(). State callbacks carry
    /// the generation they were made for and are ignored once it moves on.
    private var generation: UInt64 = 0
    private let makeTransport: @Sendable (String, Int) -> any HQPlayerTransport

    public init(host: String, port: Int = HQPlayerClient.defaultPort) {
        self.init(host: host, port: port, makeTransport: { NWTransport(host: $0, port: $1) })
    }

    /// Test seam: inject the transport.
    init(host: String, port: Int, makeTransport: @escaping @Sendable (String, Int) -> any HQPlayerTransport) {
        self.host = host
        self.port = port
        self.makeTransport = makeTransport
    }

    public func connect() async throws {
        if connection != nil { return }
        try Task.checkCancellation()
        let conn = makeTransport(host, port)
        connection = conn
        receiveBuffer.removeAll(keepingCapacity: true)
        fatalError = nil
        generation &+= 1
        let gen = generation

        do {
            // Cancelling the caller cancels the connection, which reports
            // `.cancelled` and so resumes the continuation below.
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    // Resumed exactly once, on the first of ready / failed /
                    // cancelled. `.cancelled` matters: a connect that never gets
                    // an answer ends that way when `disconnect()` cancels it, and
                    // without resuming here the caller's task stays suspended forever.
                    let once = ResumeOnce(cont)
                    conn.start { [weak self] state in
                        switch state {
                        case .ready:
                            once.resume()
                        case .failed(let message):
                            once.resume(throwing: HQPlayerError.connectionFailed(message))
                            Task { await self?.handleFailure(.connectionFailed(message), generation: gen) }
                        case .cancelled:
                            once.resume(throwing: HQPlayerError.connectionClosed)
                            Task { await self?.handleFailure(.connectionClosed, generation: gen) }
                        case .other:
                            break
                        }
                    }
                    // Cancelled between the check above and start(): the handler
                    // may have run before there was anything to cancel.
                    if Task.isCancelled { conn.cancel() }
                }
            } onCancel: {
                conn.cancel()
            }
        } catch {
            // Don't leave a dead connection behind: the next connect() starts afresh.
            if gen == generation, let current = connection {
                current.cancel()
                connection = nil
                fatalError = (error as? HQPlayerError) ?? .connectionClosed
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    public func disconnect() async {
        connection?.cancel()
        connection = nil
        receiveBuffer.removeAll(keepingCapacity: true)
        fatalError = .connectionClosed
        generation &+= 1
    }

    public func send(_ command: HQPlayerCommand) async throws -> HQPlayerResponse {
        if let fatalError { throw fatalError }
        guard let conn = connection else { throw HQPlayerError.notConnected }
        let gen = generation
        let payload = HQPlayerCodec.encode(command)
        let response: HQPlayerResponse
        do {
            try await conn.send(payload)
            response = try await readReply(to: command.name, conn: conn, generation: gen)
        } catch let error as HQPlayerError where error.isTransportFailure {
            // The socket is dead: latch the error and drop the connection so
            // the next connect() makes a new one. Only if it is still the
            // current one: across the awaits above another call may have
            // reconnected, and a stale failure mustn't touch the new connection.
            if gen == generation {
                fatalError = error
                conn.cancel()
                connection = nil
                generation &+= 1
            }
            throw error
        }
        if let result = response.result, result != "OK" {
            if result == "Error" {
                throw HQPlayerError.commandError(command: command.name, message: response.body)
            }
            throw HQPlayerError.unexpectedResult(command: command.name, result: result)
        }
        return response
    }

    // MARK: - High-level commands

    public func getInfo() async throws -> HQPlayerInfo {
        let r = try await send(HQPlayerCommand(name: "GetInfo"))
        return HQPlayerInfo(
            engine: r.attributes["engine"] ?? "",
            name: r.attributes["name"] ?? "",
            platform: r.attributes["platform"] ?? "",
            product: r.attributes["product"] ?? "",
            version: r.attributes["version"] ?? ""
        )
    }

    /// One Status snapshot. Sends `subscribe="0"`: on HQPlayer 5.x a bare
    /// `<Status/>` subscribes, and the pushes that follow (about one a second)
    /// would be read as the replies to later commands on this connection.
    public func status() async throws -> HQPlayerStatus {
        let r = try await send(HQPlayerCommand(name: "Status", attributes: [("subscribe", "0")]))
        return HQPlayerStatus.from(attributes: r.attributes)
    }

    public func getFilters() async throws -> [HQPlayerFilter] {
        let r = try await send(HQPlayerCommand(name: "GetFilters"))
        return r.children.map { child in
            HQPlayerFilter(
                index: child.attributes["index"] ?? "",
                name: child.attributes["name"] ?? child.body,
                value: child.attributes["value"] ?? child.attributes["index"] ?? ""
            )
        }
    }

    public func getShapers() async throws -> [HQPlayerShaper] {
        let r = try await send(HQPlayerCommand(name: "GetShapers"))
        return r.children.map { child in
            HQPlayerShaper(
                index: child.attributes["index"] ?? "",
                name: child.attributes["name"] ?? child.body,
                value: child.attributes["value"] ?? child.attributes["index"] ?? ""
            )
        }
    }

    public func getRates() async throws -> [Int] {
        let r = try await send(HQPlayerCommand(name: "GetRates"))
        return r.children.compactMap { child in
            Int(child.attributes["value"] ?? child.attributes["rate"] ?? child.body)
        }
    }

    public func getModes() async throws -> [String] {
        let r = try await send(HQPlayerCommand(name: "GetModes"))
        return r.children.map { child in
            child.attributes["value"] ?? child.attributes["name"] ?? child.body
        }
    }

    public func setFilter(value: String) async throws {
        _ = try await send(HQPlayerCommand(name: "SetFilter", attributes: [("value", value)]))
    }

    public func setShaping(value: String) async throws {
        _ = try await send(HQPlayerCommand(name: "SetShaping", attributes: [("value", value)]))
    }

    public func setRate(value: Int) async throws {
        _ = try await send(HQPlayerCommand(name: "SetRate", attributes: [("value", String(value))]))
    }

    public func setMode(value: String) async throws {
        _ = try await send(HQPlayerCommand(name: "SetMode", attributes: [("value", value)]))
    }

    public func volume(db: Double) async throws {
        let formatted = formatVolumeDB(db)
        _ = try await send(HQPlayerCommand(name: "Volume", attributes: [("value", formatted)]))
    }

    public func volumeUp() async throws {
        _ = try await send(HQPlayerCommand(name: "VolumeUp"))
    }

    public func volumeDown() async throws {
        _ = try await send(HQPlayerCommand(name: "VolumeDown"))
    }

    public func play() async throws {
        try await preflightQueueNonEmpty()
        _ = try await send(HQPlayerCommand(name: "Play"))
    }

    public func pause() async throws {
        _ = try await send(HQPlayerCommand(name: "Pause"))
    }

    public func stop() async throws {
        _ = try await send(HQPlayerCommand(name: "Stop"))
    }

    public func next() async throws {
        try await preflightQueueNonEmpty()
        _ = try await send(HQPlayerCommand(name: "Next"))
    }

    public func previous() async throws {
        try await preflightQueueNonEmpty()
        _ = try await send(HQPlayerCommand(name: "Previous"))
    }

    public func seek(seconds: Int) async throws {
        let s = try await status()
        guard (s.length ?? 0) > 0 else { throw HQPlayerError.noCurrentTrack }
        _ = try await send(HQPlayerCommand(name: "Seek", attributes: [("position", String(seconds))]))
    }

    /// Preflight transport mutations against a Status snapshot — without this the
    /// engine returns a confusing `clHQPlayerEngine::Play(): ... GetHead(): 404`
    /// when the queue is empty. Costs one extra Status request per Play /
    /// Next / Previous (HQPlayer responds in ~2-5ms).
    private func preflightQueueNonEmpty() async throws {
        let s = try await status()
        guard s.tracksTotal > 0 else { throw HQPlayerError.queueEmpty }
    }

    public func applyProfile(_ profile: HQPlayerProfile) async throws {
        try await HQPlayerKit.applyProfile(profile, to: self)
    }

    // MARK: - Internals

    /// A failure reported for connection `generation`. Ignored when that is
    /// no longer the current one (after `disconnect()` or a reconnect), so a
    /// late callback can't tear down a newer connection.
    private func handleFailure(_ error: HQPlayerError, generation gen: UInt64) {
        guard gen == generation, connection != nil else { return }
        fatalError = error
        connection = nil
    }

    /// Most stray Status pushes skipped while waiting for a command's reply.
    static let maxSkippedDocuments = 8

    /// The reply to command `name`. A `<Status>` document read for any other
    /// command is a push from an earlier subscription, not the reply, and is
    /// skipped (up to `maxSkippedDocuments`). Any other root is taken as the
    /// reply: reply names haven't been verified for every command.
    private func readReply(to name: String, conn: any HQPlayerTransport, generation gen: UInt64) async throws -> HQPlayerResponse {
        var skipped = 0
        while true {
            let response = try HQPlayerCodec.parse(try await readUntilElementClose(conn: conn, generation: gen))
            guard response.name == "Status", name != "Status" else { return response }
            skipped += 1
            if skipped >= Self.maxSkippedDocuments {
                throw HQPlayerError.parseFailure("no <\(name)> reply; got \(skipped) Status pushes")
            }
        }
    }

    /// Drain the socket until `receiveBuffer` holds a complete document,
    /// then return exactly that document and keep any bytes after it (the
    /// start of the next document, when two arrive in one read) buffered
    /// for the next call.
    private func readUntilElementClose(conn: any HQPlayerTransport, generation gen: UInt64) async throws -> Data {
        while true {
            if let end = HQPlayerCodec.firstElementEnd(receiveBuffer) {
                let document = Data(receiveBuffer[receiveBuffer.startIndex..<end])
                receiveBuffer = Data(receiveBuffer[end...])
                return HQPlayerCodec.trimmingLeadingWhitespace(document)
            }
            let chunk = try await conn.receive()
            // Another call reconnected while this read waited: the bytes are
            // from the old connection and `receiveBuffer` is the new one's.
            if gen != generation { throw HQPlayerError.connectionClosed }
            if chunk.isEmpty { throw HQPlayerError.connectionClosed }
            receiveBuffer.append(chunk)
        }
    }

    /// Format dB without trailing-zero noise. HQPlayer accepts integer or
    /// decimal strings; we emit `-30` for whole numbers and `-30.5` for
    /// fractional.
    private func formatVolumeDB(_ db: Double) -> String {
        if db.rounded() == db {
            return String(Int(db))
        }
        return String(format: "%g", db)
    }
}

/// Resumes a continuation at most once, from whichever thread gets there first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume() { take()?.resume() }
    func resume(throwing error: Error) { take()?.resume(throwing: error) }

    private func take() -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let c = continuation
        continuation = nil
        return c
    }
}
