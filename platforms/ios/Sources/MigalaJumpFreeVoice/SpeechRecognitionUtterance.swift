import Foundation

/// The owner serializes access to the transcript. Callback completion can wake its finish queue.
final class SpeechRecognitionUtterance {
    enum Update: Equatable {
        case preview(String)
        case failure
    }

    let completed = DispatchSemaphore(value: 0)
    private var transcript: String?
    private var error: Error?
    private var ended = false
    private var consumed = false

    func receive(_ text: String?, isFinal: Bool = false, error: Error? = nil) -> Update? {
        guard !ended, !consumed else { return nil }
        if let text { transcript = text }
        if isFinal || error != nil {
            self.error = isFinal ? nil : error
            ended = true
            completed.signal()
        }
        if self.error != nil { return .failure }
        return text.map(Update.preview)
    }

    func takeTranscript() throws -> String? {
        guard !consumed else { return nil }
        consumed = true
        if let error { throw error }
        return transcript
    }

    func cancel() {
        consumed = true
        transcript = nil
        if !ended { completed.signal() }
    }
}
