import Foundation
import Speech

@MainActor
public final class SystemSpeechTranscriber: VoiceTranscribing {
    typealias RecognitionCompletion = @Sendable (Result<String, any Error>) -> Void
    typealias RecognitionStart = @MainActor (URL, @escaping RecognitionCompletion) throws -> @MainActor () -> Void

    private let permission: @MainActor () async -> Bool
    private let startRecognition: RecognitionStart
    private var cancelRecognition: (@MainActor () -> Void)?
    private var continuation: CheckedContinuation<String, any Error>?
    private(set) var activeRecognitionID: UUID?

    public init(locale: Locale = .current) {
        permission = {
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return true
            case .notDetermined:
                return await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { status in
                        continuation.resume(returning: status == .authorized)
                    }
                }
            default: return false
            }
        }
        startRecognition = { fileURL, complete in
            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
                throw VoiceComposerError.recognizerUnavailable
            }
            let request = SFSpeechURLRecognitionRequest(url: fileURL)
            request.shouldReportPartialResults = false
            if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let error { complete(.failure(error)) }
                else if let result, result.isFinal {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    complete(text.isEmpty ? .failure(VoiceComposerError.emptyTranscript) : .success(text))
                }
            }
            return { task.cancel() }
        }
    }

    init(permission: @escaping @MainActor () async -> Bool, startRecognition: @escaping RecognitionStart) {
        self.permission = permission
        self.startRecognition = startRecognition
    }

    public func requestPermission() async -> Bool { await permission() }

    public func transcribe(fileURL: URL) async throws -> String {
        try Task.checkCancellation()
        cancel()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                activeRecognitionID = id
                self.continuation = continuation
                do {
                    cancelRecognition = try startRecognition(fileURL) { [weak self] result in
                        Task { @MainActor [weak self] in self?.finish(id: id, result: result) }
                    }
                } catch {
                    finish(id: id, result: .failure(error))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelIfCurrent(id: id) }
        }
    }

    private func finish(id: UUID, result: Result<String, any Error>) {
        guard activeRecognitionID == id, let continuation else { return }
        activeRecognitionID = nil
        self.continuation = nil
        cancelRecognition = nil
        continuation.resume(with: result)
    }

    func cancelIfCurrent(id: UUID) {
        guard activeRecognitionID == id else { return }
        cancel()
    }

    public func cancel() {
        activeRecognitionID = nil
        let cancel = cancelRecognition
        cancelRecognition = nil
        let continuation = self.continuation
        self.continuation = nil
        cancel?()
        continuation?.resume(throwing: CancellationError())
    }
}
