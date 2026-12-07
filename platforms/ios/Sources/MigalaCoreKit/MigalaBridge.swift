import CMigalaFFI
import Foundation

public struct MigalaPredictionResult: Equatable, Sendable {
    public let predictions: [String]
    public let aiPromoted: Bool

    public init(predictions: [String], aiPromoted: Bool = false) {
        self.predictions = predictions
        self.aiPromoted = aiPromoted
    }
}

public enum MigalaLearningIntent: String, Decodable, Sendable {
    case defaultAcceptance = "Default"
    case correction = "Correction"
}

public struct MigalaEngineSnapshot: Equatable, Sendable {
    public let composition: Composition
    public let action: String
    public let committedText: String?
    public let completedPhrase: String?
    public let deferredReading: String?
    public let deferredLearningIntent: MigalaLearningIntent?

    public init(
        composition: Composition,
        action: String = "NoOp",
        committedText: String? = nil,
        completedPhrase: String? = nil,
        deferredReading: String? = nil,
        deferredLearningIntent: MigalaLearningIntent? = nil
    ) {
        self.composition = composition
        self.action = action
        self.committedText = committedText
        self.completedPhrase = completedPhrase
        self.deferredReading = deferredReading
        self.deferredLearningIntent = deferredLearningIntent
    }
}

private struct RawCandidateDTO: Decodable {
    let text: String
    let score: Float
    let kind: CandidateKind
    let consumed_syllables: Int
    let pinyin: String
    let pinned: Bool
    let corrected: Bool
    let user_boosted: Bool
}

private struct RawPinyinCandidateDTO: Decodable {
    let slot: Int
    let spelling: String
}

private struct RawLockTupleDTO: Decodable {
    let slot: Int
    let spelling: String

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        self.slot = try container.decode(Int.self)
        self.spelling = try container.decode(String.self)
    }
}

private struct RawSnapshotDTO: Decodable {
    let preedit: String
    let digits: [Int]
    let syllable_count: Int
    let boundaries: [Int]?
    let locks: [RawLockTupleDTO]
    let focus_slot: Int?
    let candidates: [RawCandidateDTO]
    let pinyin_candidates: [RawPinyinCandidateDTO]
    let action: String
    let committed_text: String?
    let completed_phrase: String?
    let deferred_reading: String?
    let deferred_learning_intent: MigalaLearningIntent?
}

/// Swift C-ABI wrapper over `migala_ffi.h` (`CMigalaFFI`) for iOS `KeyboardExtension` & `HostApp`.
public final class MigalaCoreBridge {
    private var engineHandle: UInt64 = 0
    private var rerankerHandle: UInt64 = 0

    public init?(dictPath: String, userDictPath: String, schemeJson: String? = nil) {
        let handle: UInt64 = dictPath.withCString { dPtr in
            userDictPath.withCString { uPtr in
                if let schemeJson {
                    return schemeJson.withCString { sPtr in
                        migala_engine_open(dPtr, uPtr, sPtr)
                    }
                } else {
                    return migala_engine_open(dPtr, uPtr, nil)
                }
            }
        }
        guard handle != 0 else { return nil }
        self.engineHandle = handle
    }

    deinit {
        close()
    }

    public func close() {
        closeReranker()
        if engineHandle != 0 {
            migala_engine_destroy(engineHandle)
            engineHandle = 0
        }
    }

    /// Release neural LM handle immediately on `didReceiveMemoryWarning()` or keyboard hide
    /// so `KeyboardExtension` stays comfortably below the 60 MB iOS Jetsam ceiling.
    public func closeReranker() {
        if rerankerHandle != 0 {
            migala_reranker_destroy(rerankerHandle)
            rerankerHandle = 0
        }
    }

    @discardableResult
    public func loadReranker(modelDir: String) -> Bool {
        closeReranker()
        rerankerHandle = modelDir.withCString { migala_reranker_open($0) }
        return rerankerHandle != 0
    }

    @discardableResult
    public func setMode(_ mode: MigalaInputMode) -> Bool {
        migala_engine_set_mode(engineHandle, mode.rawValue) == 0
    }

    @discardableResult
    public func setFuzzy(_ flags: UInt32) -> Bool {
        migala_engine_set_fuzzy(engineHandle, flags) == 0
    }

    @discardableResult
    public func focusSlot(_ slot: Int) -> Bool {
        guard slot >= 0 else { return false }
        return migala_engine_focus_slot(engineHandle, UInt32(slot)) == 0
    }

    @discardableResult
    public func setContext(_ context: String?) -> Bool {
        if let context {
            return context.withCString { migala_engine_set_context(engineHandle, $0) == 0 }
        } else {
            return migala_engine_set_context(engineHandle, nil) == 0
        }
    }

    @discardableResult
    internal func setCodeBucketEnabled(_ enabled: Bool) -> Bool {
        migala_engine_set_code_bucket_enabled(engineHandle, enabled) == 0
    }

    // Immediate-learning C-ABI parity only. Editor input must use the deferred path.
    @discardableResult
    internal func inputKey(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        return migala_engine_input_key(engineHandle, scalar.value) == 0
    }

    @discardableResult
    public func inputKeyDeferred(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        return migala_engine_input_key_deferred(engineHandle, scalar.value) == 0
    }

    @discardableResult
    public func inputPinyin(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        return migala_engine_input_pinyin(engineHandle, scalar.value) == 0
    }

    @discardableResult
    public func checkpoint() -> Bool {
        migala_engine_checkpoint(engineHandle) == 0
    }

    @discardableResult
    public func settle(keep: Bool) -> Bool {
        migala_engine_settle(engineHandle, keep) == 0
    }

    @discardableResult
    public func backspace() -> Bool {
        migala_engine_backspace(engineHandle) == 0
    }

    @discardableResult
    public func clear() -> Bool {
        migala_engine_clear(engineHandle) == 0
    }

    @discardableResult
    public func refreshUserDictionary() -> Bool {
        migala_engine_refresh_user_dict(engineHandle) == 0
    }

    // Immediate-learning C-ABI parity only. Editor selection must wait for readback.
    @discardableResult
    internal func selectCandidate(_ index: Int) -> Bool {
        guard index >= 0 else { return false }
        return migala_engine_select_candidate(engineHandle, UInt32(index)) == 0
    }

    @discardableResult
    public func selectCandidateDeferred(_ index: Int) -> Bool {
        guard index >= 0 else { return false }
        return migala_engine_select_candidate_deferred(engineHandle, UInt32(index)) == 0
    }

    @discardableResult
    public func selectCandidateDeferred(_ index: Int, intent: MigalaLearningIntent) -> Bool {
        guard index >= 0 else { return false }
        return migala_engine_select_candidate_deferred_with_intent(engineHandle, UInt32(index), intent == .correction) == 0
    }

    // InputSessionCoordinator calls the write helpers only after editor readback.
    @discardableResult
    internal func learnMandarin(word: String, pinyin: String, intent: MigalaLearningIntent) -> Bool {
        word.withCString { wPtr in
            pinyin.withCString { pPtr in
                migala_engine_learn_mandarin(engineHandle, wPtr, pPtr, intent == .correction) == 0
            }
        }
    }

    @discardableResult
    internal func learn(word: String, pinyin: String) -> Bool {
        word.withCString { wPtr in
            pinyin.withCString { pPtr in
                migala_engine_learn(engineHandle, wPtr, pPtr) == 0
            }
        }
    }

    @discardableResult
    public func lockSyllable(slot: Int, spelling: String) -> Bool {
        guard slot >= 0 else { return false }
        return spelling.withCString { ptr in
            migala_engine_lock_syllable(engineHandle, UInt32(slot), ptr) == 0
        }
    }

    // Explicit dictionary changes also go through the coordinator's route check.
    @discardableResult
    internal func pin(word: String, pinyin: String, value: Bool) -> Bool {
        word.withCString { wPtr in
            pinyin.withCString { pPtr in
                migala_engine_pin(engineHandle, wPtr, pPtr, value) == 0
            }
        }
    }

    @discardableResult
    internal func block(word: String, pinyin: String, value: Bool) -> Bool {
        word.withCString { wPtr in
            pinyin.withCString { pPtr in
                migala_engine_block(engineHandle, wPtr, pPtr, value) == 0
            }
        }
    }

    public func exportUserDictTsv() -> String? {
        Self.takeOwnedString(migala_engine_export_tsv(engineHandle))
    }

    @discardableResult
    internal func importUserDictTsv(_ tsv: String) -> Bool {
        tsv.withCString { migala_engine_import_tsv(engineHandle, $0) == 0 }
    }

    public func snapshotJson() -> String? {
        Self.takeOwnedString(migala_engine_snapshot_json(engineHandle))
    }

    public func snapshot() -> MigalaEngineSnapshot? {
        guard let raw = snapshotJson(),
              let data = raw.data(using: .utf8),
              let dto = try? JSONDecoder().decode(RawSnapshotDTO.self, from: data) else {
            return nil
        }
        var locks: [Int: String] = [:]
        for item in dto.locks {
            locks[item.slot] = item.spelling
        }
        let candidates = dto.candidates.map { c in
            Candidate(
                text: c.text,
                pinyin: c.pinyin,
                kind: c.kind,
                consumedSyllables: c.consumed_syllables,
                pinned: c.pinned,
                score: c.score,
                corrected: c.corrected,
                userBoosted: c.user_boosted
            )
        }
        let choices = dto.pinyin_candidates.map { PinyinChoice(slot: $0.slot, spelling: $0.spelling) }
        let comp = Composition(
            preedit: dto.preedit,
            digits: dto.digits,
            locks: locks,
            candidates: candidates,
            pinyinChoices: choices,
            syllableCount: dto.syllable_count,
            boundaries: dto.boundaries ?? [],
            focusSlot: dto.focus_slot
        )
        return MigalaEngineSnapshot(
            composition: comp,
            action: dto.action,
            committedText: dto.committed_text,
            completedPhrase: dto.completed_phrase,
            deferredReading: dto.deferred_reading,
            deferredLearningIntent: dto.deferred_learning_intent
        )
    }

    public func stage1Predictions(context: String?, limit: Int = 10) -> [String] {
        let clamped = UInt32(max(1, min(limit, 24)))
        let json: String?
        if let context {
            json = context.withCString { Self.takeOwnedString(migala_engine_predict_json(engineHandle, $0, clamped)) }
        } else {
            json = Self.takeOwnedString(migala_engine_predict_json(engineHandle, nil, clamped))
        }
        guard let json,
              let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return list
    }

    /// Offline English word completions, contractions, case-preserving variants, and typo corrections.
    public func suggestEnglish(prefix: String, limit: Int = 16) -> [Candidate] {
        guard !prefix.isEmpty else { return [] }
        let clamped = UInt32(max(1, min(limit, 32)))
        guard let json = prefix.withCString({ Self.takeOwnedString(migala_engine_suggest_english_json(engineHandle, $0, clamped)) }),
              let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode([RawCandidateDTO].self, from: data) else {
            return []
        }
        return dtos.map { c in
            Candidate(
                text: c.text,
                pinyin: c.pinyin,
                kind: c.kind,
                consumedSyllables: c.consumed_syllables,
                pinned: c.pinned,
                score: c.score,
                corrected: c.corrected,
                userBoosted: c.user_boosted
            )
        }
    }

    /// Post-commit next-word predictions combining Stage-1 lexicon/bigrams with optional Stage-2 local LM.
    public func predictNext(context: String, limit: Int = 10) -> MigalaPredictionResult {
        let clamped = UInt32(max(1, min(limit, 20)))
        let seeds = stage1Predictions(context: context, limit: Int(clamped))
        guard !seeds.isEmpty else {
            return MigalaPredictionResult(predictions: [], aiPromoted: false)
        }
        guard rerankerHandle != 0,
              let seedsData = try? JSONEncoder().encode(seeds),
              let seedsJson = String(data: seedsData, encoding: .utf8) else {
            return MigalaPredictionResult(predictions: seeds, aiPromoted: false)
        }
        return Self.predictWithReranker(handle: rerankerHandle, context: context, seedsJson: seedsJson, fallback: seeds, limit: clamped)
    }

    // MARK: - Static Standalone Utilities (Scheme Validation, UserDict Backup/Restore, Reranker Raw Handles)

    public static func validateScheme(_ json: String) -> Bool {
        json.withCString { migala_scheme_validate($0) == 0 }
    }

    public static func backupUserDict(path: String) -> String? {
        path.withCString { takeOwnedString(migala_userdict_backup($0)) }
    }

    // Restore is an explicit backup operation exposed through LocalAssetStore.
    internal static func restoreUserDict(path: String, tsv: String) -> Bool {
        path.withCString { pPtr in
            tsv.withCString { tPtr in
                migala_userdict_restore(pPtr, tPtr) == 0
            }
        }
    }

    public static func openReranker(modelDir: String) -> UInt64 {
        modelDir.withCString { migala_reranker_open($0) }
    }

    public static func destroyReranker(_ handle: UInt64) {
        if handle != 0 {
            migala_reranker_destroy(handle)
        }
    }

    public static func selfTestReranker(_ handle: UInt64) -> Bool {
        guard handle != 0 else { return false }
        return migala_reranker_self_test(handle) == 0
    }

    public static func scoreReranker(handle: UInt64, context: String, candidatesJson: String) -> String? {
        guard handle != 0 else { return nil }
        return context.withCString { cPtr in
            candidatesJson.withCString { candPtr in
                takeOwnedString(migala_reranker_score(handle, cPtr, candPtr))
            }
        }
    }

    public static func predictRerankerRaw(handle: UInt64, context: String, seedsJson: String, limit: Int) -> String? {
        guard handle != 0 else { return nil }
        let clamped = UInt32(max(1, min(limit, 24)))
        return context.withCString { cPtr in
            seedsJson.withCString { sPtr in
                takeOwnedString(migala_reranker_predict(handle, cPtr, sPtr, clamped))
            }
        }
    }

    private static func predictWithReranker(
        handle: UInt64,
        context: String,
        seedsJson: String,
        fallback: [String],
        limit: UInt32
    ) -> MigalaPredictionResult {
        guard let aiJson = predictRerankerRaw(handle: handle, context: context, seedsJson: seedsJson, limit: Int(limit)),
              let aiData = aiJson.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: aiData)) as? [String: Any],
              let preds = obj["predictions"] as? [String] else {
            return MigalaPredictionResult(predictions: fallback, aiPromoted: false)
        }
        let promoted = (obj["promoted"] as? Bool) ?? false
        return MigalaPredictionResult(predictions: preds, aiPromoted: promoted)
    }

    private static func takeOwnedString(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
        guard let raw else { return nil }
        defer { migala_string_free(raw) }
        return String(cString: raw)
    }
}
