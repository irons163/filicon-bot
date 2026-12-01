import Foundation

/// A single-element rendezvous: the producer cannot advance until the
/// consumer requests the current event. No channel data is persisted here.
private actor ChannelDemandRendezvous {
    private var receiver: CheckedContinuation<ChannelEnvelope?, any Error>?
    private var pending: (ChannelEnvelope, CheckedContinuation<Void, any Error>)?
    private var delivered: CheckedContinuation<Void, any Error>?
    private var terminal: Result<Void, any Error>?

    func send(_ envelope: ChannelEnvelope) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if let terminal {
                    switch terminal {
                    case .success: continuation.resume(throwing: CancellationError())
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                } else if let receiver {
                    self.receiver = nil
                    delivered = continuation
                    receiver.resume(returning: envelope)
                } else if pending == nil {
                    pending = (envelope, continuation)
                } else {
                    continuation.resume(throwing: RESTChannelConnectorError.invalidResponse)
                }
            }
        } onCancel: {
            Task { await self.finish(throwing: CancellationError()) }
        }
    }

    func next() async throws -> ChannelEnvelope? {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ChannelEnvelope?, any Error>) in
                if receiver != nil {
                    continuation.resume(throwing: RESTChannelConnectorError.invalidResponse)
                    return
                }
                if let delivered {
                    self.delivered = nil
                    delivered.resume()
                }
                if let pending {
                    self.pending = nil
                    delivered = pending.1
                    continuation.resume(returning: pending.0)
                } else if let terminal {
                    switch terminal {
                    case .success: continuation.resume(returning: nil)
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                } else {
                    receiver = continuation
                }
            }
        } onCancel: {
            Task { await self.finish(throwing: CancellationError()) }
        }
    }

    func finish(throwing error: (any Error)? = nil) {
        guard terminal == nil else { return }
        terminal = error.map { .failure($0) } ?? .success(())
        if let pending {
            self.pending = nil
            pending.1.resume(throwing: error ?? CancellationError())
        }
        if let delivered {
            self.delivered = nil
            delivered.resume(throwing: error ?? CancellationError())
        }
        if let receiver {
            self.receiver = nil
            if let error { receiver.resume(throwing: error) } else { receiver.resume(returning: nil) }
        }
    }
}

/// The producer task captures only the rendezvous, not this owner. Dropping
/// the stream releases the owner and cancels a suspended producer.
final class ChannelDemandStream: @unchecked Sendable {
    typealias Producer = @Sendable (@escaping @Sendable (ChannelEnvelope) async throws -> Void) async throws -> Void
    private let lock = NSLock()
    private let rendezvous = ChannelDemandRendezvous()
    private let producer: Producer
    private var worker: Task<Void, Never>?

    init(producer: @escaping Producer) { self.producer = producer }
    deinit { worker?.cancel() }

    func stream() -> AsyncThrowingStream<ChannelEnvelope, any Error> {
        AsyncThrowingStream(unfolding: { [self] in try await next() })
    }

    private func start() {
        lock.withLock {
            guard worker == nil else { return }
            let rendezvous = rendezvous, producer = producer
            worker = Task {
                do {
                    try await producer { try await rendezvous.send($0) }
                    await rendezvous.finish()
                } catch { await rendezvous.finish(throwing: error) }
            }
        }
    }

    private func cancel() { lock.withLock { worker?.cancel() } }

    private func next() async throws -> ChannelEnvelope? {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            start()
            if Task.isCancelled { cancel(); throw CancellationError() }
            let value = try await rendezvous.next()
            try Task.checkCancellation()
            return value
        } onCancel: { self.cancel() }
    }
}
