import Foundation

/// A recognizer can revise earlier words, insert punctuation, or start a new
/// transcript after silence. Character counts alone do not identify audio.
public struct DictationTranscript {
    public static let finalWait: TimeInterval = 2
    public private(set) var preview = ""
    private var committed = ""
    private var latest = ""
    private var committedEnd: TimeInterval?
    private var latestEnd: TimeInterval?

    public struct Segment {
        public let range: NSRange
        public let start: TimeInterval
        public let duration: TimeInterval

        public init(range: NSRange, start: TimeInterval, duration: TimeInterval) {
            self.range = range
            self.start = start
            self.duration = duration
        }
    }

    public init() {}

    public mutating func update(_ text: String, segments: [Segment] = []) {
        latest = text
        latestEnd = segments.last.map { $0.start + $0.duration }
        preview = Self.remainder(text, committed: committed, through: committedEnd, segments: segments)
    }

    public mutating func commit() -> String {
        let result = preview
        if !result.isEmpty {
            committed = latest
            committedEnd = latestEnd
            preview = ""
        }
        return result
    }

    private static func remainder(_ text: String, committed: String, through end: TimeInterval?,
                                  segments: [Segment]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !committed.isEmpty else { return trimmed }
        // A fresh recognizer window may repeat exactly the same words.
        if let end, end > 0, let first = segments.first, first.start >= end { return trimmed }
        if text.hasPrefix(committed) {
            return trimBoundary(text.dropFirst(committed.count))
        }
        if let end, end > 0, let firstNew = segments.first(where: { $0.start >= end }),
           let range = Range(firstNew.range, in: text) {
            return String(text[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Partial results often lack reliable times. Match lexical content across
        // punctuation changes before considering corrections to the last clause.
        let old = committed.filter { !$0.isPunctuation && !$0.isWhitespace }
        let letters = text.indices.filter { !text[$0].isPunctuation && !text[$0].isWhitespace }
        let new = String(letters.map { text[$0] })
        if !old.isEmpty && old.hasPrefix(new) { return "" }
        if !old.isEmpty && new.hasPrefix(old) {
            return trimBoundary(text[text.index(after: letters[old.count - 1])...])
        }
        // Allow one corrected character when both surrounding anchors match.
        if old.count >= 4, new.count >= old.count {
            let prefix = new.prefix(old.count)
            let differences = zip(old, prefix).filter { $0 != $1 }.count
            if differences == 1 && old.first == prefix.first && old.last == prefix.last {
                return trimBoundary(text[text.index(after: letters[old.count - 1])...])
            }
        }
        // No credible overlap: keep the whole new utterance, even if shorter.
        return trimmed
    }

    private static func trimBoundary(_ text: Substring) -> String {
        String(text.drop(while: { $0.isWhitespace || "，。！？；,.!?;".contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
