import Foundation
import Network

/// Connection states the client cares about, mapped from `NWConnection.State`.
enum HQPlayerTransportState: Sendable, Equatable {
    case ready
    case failed(String)
    case cancelled
    /// Any other state (setup, preparing, waiting). Not terminal.
    case other
}

/// The byte transport under `HQPlayerClient`. Internal seam: production uses
/// `NWTransport` (an `NWConnection`); tests inject a scripted fake.
protocol HQPlayerTransport: AnyObject, Sendable {
    /// Start connecting. `onState` is called for every state change.
    func start(onState: @escaping @Sendable (HQPlayerTransportState) -> Void)
    func send(_ data: Data) async throws
    /// Next chunk of bytes. Throws `HQPlayerError.connectionClosed` at EOF.
    /// May return empty `Data` when the transport woke with nothing.
    func receive() async throws -> Data
    func cancel()
}

final class NWTransport: HQPlayerTransport, @unchecked Sendable {
    private let connection: NWConnection

    init(host: String, port: Int) {
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(integerLiteral: UInt16(port)),
            using: .tcp
        )
    }

    func start(onState: @escaping @Sendable (HQPlayerTransportState) -> Void) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: onState(.ready)
            case .failed(let err): onState(.failed(err.localizedDescription))
            case .cancelled: onState(.cancelled)
            default: onState(.other)
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: HQPlayerError.sendFailed(err.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, err in
                if let err {
                    cont.resume(throwing: HQPlayerError.receiveFailed(err.localizedDescription))
                    return
                }
                if let content, !content.isEmpty {
                    cont.resume(returning: content)
                    return
                }
                if isComplete {
                    cont.resume(throwing: HQPlayerError.connectionClosed)
                    return
                }
                cont.resume(returning: Data())
            }
        }
    }

    func cancel() {
        connection.cancel()
    }
}
