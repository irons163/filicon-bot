import CoreGraphics
import Foundation
import Vision

/// A test-only deadline for Vision, whose synchronous call is not cancellable.
/// On timeout, fail this and subsequent requests rather than scheduling more
/// work behind a possibly stuck Vision call. This does not terminate Vision.
final class BoundedVisionOCR: @unchecked Sendable {
    enum Failure: Error, Equatable { case timedOut, unavailable }
    private let lock = NSLock()
    private var unavailable = false

    func recognize(_ image: CGImage, timeout: Duration = .seconds(10)) async throws -> String {
        try await run(timeout: timeout) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        }
    }

    func run(timeout: Duration, operation: @escaping @Sendable () throws -> String) async throws -> String {
        guard lock.withLock({ !unavailable }) else { throw Failure.unavailable }
        let completion = Completion()
        let timer = Task.detached { [self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            completion.resolve(.failure(Failure.timedOut)) {
                self.lock.withLock { self.unavailable = true }
            }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard completion.install(continuation) else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    completion.resolve(Result { try operation() })
                }
            }
        } onCancel: {
            completion.resolve(.failure(CancellationError())) {
                self.lock.withLock { self.unavailable = true }
            }
        }
    }

    private final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<String, any Error>?
        private var continuation: CheckedContinuation<String, any Error>?

        func install(_ continuation: CheckedContinuation<String, any Error>) -> Bool {
            let prior = lock.withLock { () -> Result<String, any Error>? in
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let prior { continuation.resume(with: prior); return false }
            return true
        }

        func resolve(_ value: Result<String, any Error>, onWin: () -> Void = {}) {
            let pending = lock.withLock { () -> CheckedContinuation<String, any Error>? in
                guard result == nil else { return nil }
                result = value
                onWin()
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(with: value)
        }
    }
}
