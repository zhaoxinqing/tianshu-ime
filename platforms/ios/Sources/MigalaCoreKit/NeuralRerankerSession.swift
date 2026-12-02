import Foundation

/// Stage-2 local Q4_0 / INT8 neural text reranker session with 10 ms synchronous anti-flicker window,
/// heterophone entropy scaling, user-word loyalty shield, left-bar pinyin reordering, and instant
/// iOS Jetsam memory release (`trimMemory()`).
public final class NeuralRerankerSession: @unchecked Sendable {
    public struct LiveStats: Equatable, Sendable {
        public let totalRuns: Int
        public let totalPromotions: Int
        public let lastLatencyMs: Float
        public let lastTopCandidate: String
        public let lastPromoted: Bool
    }

    public struct DiagnosticResult: Equatable, Sendable {
        public let latencyMs: Float
        public let hospitalWinner: String
        public let hospitalMargin: Float
        public let meetingWinner: String
        public let meetingMargin: Float
        public let passed: Bool
    }

    public struct RerankOutcome: Equatable, Sendable {
        public let candidates: [Candidate]
        public let pinyinChoices: [PinyinChoice]
        public let promoted: Bool
    }

    public struct PredictionOutcome: Equatable, Sendable {
        public let predictions: [String]
        public let promoted: Bool
    }

    private static let maxCandidates = 8

    private let activeModelProvider: @Sendable () -> TextRerankerModelStore.Model?
    private let idleSeconds: TimeInterval
    private let lambda: Float
    private let worker = DispatchQueue(label: "org.zacard.migalaime.neural-reranker", qos: .userInteractive)
    private let stateLock = NSLock()

    private var latestRequestId: Int64 = 0
    private var closed = false
    private var nativeHandle: UInt64 = 0
    private var loadedModelId: String?
    private var idleWorkItem: DispatchWorkItem?
    private var runCount = 0
    private var promoCount = 0
    public private(set) var liveStats: LiveStats?

    public init(
        activeModelProvider: @escaping @Sendable () -> TextRerankerModelStore.Model?,
        idleSeconds: TimeInterval = 180,
        lambda: Float = 1.6
    ) {
        self.activeModelProvider = activeModelProvider
        self.idleSeconds = idleSeconds
        self.lambda = lambda
    }

    deinit {
        close()
    }

    public func isModelReady() -> Bool {
        activeModelProvider() != nil
    }

    public func cancelPending() {
        stateLock.withLock {
            latestRequestId &+= 1
        }
    }

    /// Immediately frees `NeuralLm` KV-cache and `mmap` pages when `KeyboardExtension` receives
    /// `didReceiveMemoryWarning()` or `viewDidDisappear`.
    public func trimMemory() {
        worker.async { [weak self] in
            self?.unloadOnWorker()
        }
    }

    public func reloadModel() {
        cancelPending()
        trimMemory()
    }

    public func close() {
        let alreadyClosed: Bool = stateLock.withLock {
            if closed { return true }
            closed = true
            latestRequestId &+= 1
            return false
        }
        guard !alreadyClosed else { return }
        worker.sync {
            unloadOnWorker()
        }
    }

    public func rerankWithSyncWindow(
        committedContext: String,
        composition: Composition,
        syncBudgetMs: Int = 10,
        onAsyncLate: @escaping @Sendable (Int64, RerankOutcome) -> Void
    ) -> RerankOutcome? {
        let candidates = composition.candidates
        guard let slice = Self.competingSlice(candidates),
              let model = activeModelProvider() else {
            return nil
        }

        let requestId: Int64? = stateLock.withLock {
            if closed { return nil }
            latestRequestId &+= 1
            return latestRequestId
        }
        guard let requestId else { return nil }

        final class SyncBox: @unchecked Sendable {
            let lock = NSLock()
            var outcome: RerankOutcome?
            var timedOut = false
        }
        let box = SyncBox()
        let sema = DispatchSemaphore(value: 0)
        let lambdaCopy = self.lambda

        worker.async { [weak self] in
            guard let self else {
                sema.signal()
                return
            }
            guard self.isCurrentRequest(requestId) else {
                sema.signal()
                return
            }
            self.idleWorkItem?.cancel()
            self.idleWorkItem = nil

            defer { self.scheduleIdleUnloadOnWorker(expectedRequestId: requestId) }

            guard let handle = self.ensureLoadedOnWorker(model: model),
                  self.isCurrentRequest(requestId) else {
                sema.signal()
                return
            }

            let sub = Array(candidates[slice.start..<slice.end])
            let t0 = DispatchTime.now().uptimeNanoseconds
            let scores = Self.runScores(handle: handle, context: committedContext, slice: sub)
            let elapsedMs = Float(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0

            guard let scores, self.isCurrentRequest(requestId) else {
                if scores == nil { self.unloadOnWorker() }
                sema.signal()
                return
            }

            let reranked = Self.applyScores(candidates: candidates, start: slice.start, end: slice.end, neuralScores: scores, lambda: lambdaCopy)
            let promoted = reranked.first?.text != candidates.first?.text
            let reorderedPinyin = Self.reorderPinyinChoices(composition: composition, reranked: reranked)
            self.recordStats(latencyMs: elapsedMs, topCandidate: reranked.first?.text ?? "", promoted: promoted)

            if reranked != candidates || reorderedPinyin != composition.pinyinChoices || promoted {
                let outcome = RerankOutcome(candidates: reranked, pinyinChoices: reorderedPinyin, promoted: promoted)
                let shouldFireAsync: Bool = box.lock.withLock {
                    if box.timedOut {
                        return true
                    } else {
                        box.outcome = outcome
                        return false
                    }
                }
                sema.signal()
                if shouldFireAsync && self.isCurrentRequest(requestId) {
                    onAsyncLate(requestId, outcome)
                }
            } else {
                sema.signal()
            }
        }

        if syncBudgetMs > 0 {
            let waitRes = sema.wait(timeout: .now() + .milliseconds(syncBudgetMs))
            if waitRes == .success {
                return box.lock.withLock { box.outcome }
            }
        }
        return box.lock.withLock {
            box.timedOut = true
            let raced = box.outcome
            box.outcome = nil
            return raced
        }
    }

    public func predictWithSyncWindow(
        committedContext: String,
        seeds: [String],
        limit: Int = 10,
        syncBudgetMs: Int = 10,
        onAsyncLate: @escaping @Sendable (Int64, PredictionOutcome) -> Void
    ) -> PredictionOutcome? {
        guard !committedContext.isEmpty, !seeds.isEmpty,
              let model = activeModelProvider() else {
            return nil
        }

        let requestId: Int64? = stateLock.withLock {
            if closed { return nil }
            latestRequestId &+= 1
            return latestRequestId
        }
        guard let requestId else { return nil }

        final class PredBox: @unchecked Sendable {
            let lock = NSLock()
            var outcome: PredictionOutcome?
            var timedOut = false
        }
        let box = PredBox()
        let sema = DispatchSemaphore(value: 0)

        worker.async { [weak self] in
            guard let self else {
                sema.signal()
                return
            }
            guard self.isCurrentRequest(requestId) else {
                sema.signal()
                return
            }
            self.idleWorkItem?.cancel()
            self.idleWorkItem = nil
            defer { self.scheduleIdleUnloadOnWorker(expectedRequestId: requestId) }

            guard let handle = self.ensureLoadedOnWorker(model: model),
                  self.isCurrentRequest(requestId),
                  let seedsData = try? JSONEncoder().encode(seeds),
                  let seedsJson = String(data: seedsData, encoding: .utf8) else {
                sema.signal()
                return
            }

            let t0 = DispatchTime.now().uptimeNanoseconds
            let raw = MigalaCoreBridge.predictRerankerRaw(handle: handle, context: committedContext, seedsJson: seedsJson, limit: limit)
            let elapsedMs = Float(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0

            guard let raw,
                  let data = raw.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let preds = obj["predictions"] as? [String],
                  self.isCurrentRequest(requestId) else {
                sema.signal()
                return
            }
            let promoted = (obj["promoted"] as? Bool) ?? false
            self.recordStats(latencyMs: elapsedMs, topCandidate: preds.first ?? "", promoted: promoted)

            if !preds.isEmpty && (preds != seeds || promoted) {
                let outcome = PredictionOutcome(predictions: preds, promoted: promoted)
                let fireAsync: Bool = box.lock.withLock {
                    if box.timedOut {
                        return true
                    } else {
                        box.outcome = outcome
                        return false
                    }
                }
                sema.signal()
                if fireAsync && self.isCurrentRequest(requestId) {
                    onAsyncLate(requestId, outcome)
                }
            } else {
                sema.signal()
            }
        }

        if syncBudgetMs > 0 {
            if sema.wait(timeout: .now() + .milliseconds(syncBudgetMs)) == .success {
                return box.lock.withLock { box.outcome }
            }
        }
        return box.lock.withLock {
            box.timedOut = true
            let raced = box.outcome
            box.outcome = nil
            return raced
        }
    }

    // MARK: - Pure Scoring & Pinyin Reordering Algorithms (100% Parity with Android)

    public static func competingSlice(_ candidates: [Candidate]) -> (start: Int, end: Int)? {
        guard candidates.count >= 2,
              let start = candidates.firstIndex(where: { !$0.pinned }),
              start + 1 < candidates.count else {
            return nil
        }
        let span = candidates[start].consumedSyllables
        var end = start
        while end < candidates.count && (end - start) < maxCandidates && !candidates[end].pinned && candidates[end].consumedSyllables == span {
            end += 1
        }
        return (end - start) >= 2 ? (start, end) : nil
    }

    public static func applyScores(
        candidates: [Candidate],
        start: Int,
        end: Int,
        neuralScores: [Float],
        lambda: Float = 1.6
    ) -> [Candidate] {
        let slice = Array(candidates[start..<end])
        let distinctPinyins = Set(slice.map(\.pinyin).filter { !$0.isEmpty }).count
        let entropyBoost: Float
        if distinctPinyins >= 3 {
            entropyBoost = 1.25
        } else if distinctPinyins == 2 {
            entropyBoost = 1.10
        } else {
            entropyBoost = 1.0
        }

        let ranked = slice.indices.map { i -> (idx: Int, score: Float) in
            let charLen = Double(min(max(slice[i].text.count, 1), 6))
            let effectiveLambda = lambda * entropyBoost * Float(pow(charLen, 0.65))
            let loyaltyShield: Float = slice[i].userBoosted ? 1.4 : 0
            return (i, slice[i].score + loyaltyShield + effectiveLambda * neuralScores[i])
        }.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.idx < b.idx
        }

        var result: [Candidate] = []
        result.reserveCapacity(candidates.count)
        result.append(contentsOf: candidates[0..<start])
        for item in ranked {
            result.append(slice[item.idx].withScore(item.score))
        }
        result.append(contentsOf: candidates[end..<candidates.count])
        return result
    }

    public static func reorderPinyinChoices(composition: Composition, reranked: [Candidate]) -> [PinyinChoice] {
        let choices = composition.pinyinChoices
        guard choices.count >= 2 else { return choices }
        let slot = choices[0].slot
        if composition.locks[slot] != nil { return choices }

        var preferred: [String] = []
        for cand in reranked.prefix(4) {
            let syls = cand.pinyin.split(separator: " ").map(String.init)
            let match = slot < syls.count ? syls[slot] : syls.first
            if let match, !match.isEmpty, !preferred.contains(match) {
                preferred.append(match)
            }
        }
        guard !preferred.isEmpty else { return choices }

        var prioritized: [PinyinChoice] = []
        prioritized.reserveCapacity(choices.count)
        for pref in preferred {
            if let found = choices.first(where: { $0.spelling == pref }) {
                prioritized.append(found)
            }
        }
        for item in choices where !prioritized.contains(item) {
            prioritized.append(item)
        }
        return prioritized
    }

    public static func runDiagnostic(model: TextRerankerModelStore.Model) -> DiagnosticResult? {
        let h = MigalaCoreBridge.openReranker(modelDir: model.directory.path)
        guard h != 0 else { return nil }
        defer { MigalaCoreBridge.destroyReranker(h) }

        _ = MigalaCoreBridge.scoreReranker(handle: h, context: "今天去医院", candidatesJson: #"["挂好","挂号"]"#)
        let t0 = DispatchTime.now().uptimeNanoseconds
        guard let hospRaw = MigalaCoreBridge.scoreReranker(handle: h, context: "今天去医院", candidatesJson: #"["挂好","挂号","刮豪","寡好","褂号","呱号"]"#),
              let hospData = hospRaw.data(using: .utf8),
              let hospScores = try? JSONDecoder().decode([Float].self, from: hospData),
              hospScores.count >= 2 else {
            return nil
        }
        let elapsedMs = Float(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let hospMargin = hospScores[1] - hospScores[0]
        let hospWinner = hospScores[1] >= hospScores[0] ? "挂号" : "挂好"

        guard let meetRaw = MigalaCoreBridge.scoreReranker(handle: h, context: "参加下午的", candidatesJson: #"["回忆","会议"]"#),
              let meetData = meetRaw.data(using: .utf8),
              let meetScores = try? JSONDecoder().decode([Float].self, from: meetData),
              meetScores.count >= 2 else {
            return nil
        }
        let meetMargin = meetScores[1] - meetScores[0]
        let meetWinner = meetScores[1] >= meetScores[0] ? "会议" : "回忆"

        return DiagnosticResult(
            latencyMs: elapsedMs,
            hospitalWinner: hospWinner,
            hospitalMargin: hospMargin,
            meetingWinner: meetWinner,
            meetingMargin: meetMargin,
            passed: hospWinner == "挂号" && meetWinner == "会议"
        )
    }

    // MARK: - Private Worker Helpers

    private func isCurrentRequest(_ requestId: Int64) -> Bool {
        stateLock.withLock { !closed && latestRequestId == requestId }
    }

    private func ensureLoadedOnWorker(model: TextRerankerModelStore.Model) -> UInt64? {
        if nativeHandle != 0 && loadedModelId == model.id {
            return nativeHandle
        }
        unloadOnWorker()
        let opened = MigalaCoreBridge.openReranker(modelDir: model.directory.path)
        guard opened != 0 else { return nil }
        nativeHandle = opened
        loadedModelId = model.id
        return opened
    }

    private func unloadOnWorker() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
        let old = nativeHandle
        nativeHandle = 0
        loadedModelId = nil
        if old != 0 {
            MigalaCoreBridge.destroyReranker(old)
        }
    }

    private func scheduleIdleUnloadOnWorker(expectedRequestId: Int64) {
        guard nativeHandle != 0 else { return }
        idleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.isCurrentRequest(expectedRequestId) {
                self.unloadOnWorker()
            }
        }
        idleWorkItem = item
        worker.asyncAfter(deadline: .now() + idleSeconds, execute: item)
    }

    private static func runScores(handle: UInt64, context: String, slice: [Candidate]) -> [Float]? {
        let texts = slice.map(\.text)
        guard let jsonData = try? JSONEncoder().encode(texts),
              let jsonStr = String(data: jsonData, encoding: .utf8),
              let raw = MigalaCoreBridge.scoreReranker(handle: handle, context: context, candidatesJson: jsonStr),
              let outData = raw.data(using: .utf8),
              let scores = try? JSONDecoder().decode([Float].self, from: outData),
              scores.count == slice.count else {
            return nil
        }
        return scores
    }

    private func recordStats(latencyMs: Float, topCandidate: String, promoted: Bool) {
        stateLock.withLock {
            runCount += 1
            if promoted { promoCount += 1 }
            liveStats = LiveStats(
                totalRuns: runCount,
                totalPromotions: promoCount,
                lastLatencyMs: latencyMs,
                lastTopCandidate: topCandidate,
                lastPromoted: promoted
            )
        }
    }
}
