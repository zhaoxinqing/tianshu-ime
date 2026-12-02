import Foundation

/// Swift C-ABI wrapper over `migala_ffi.h` for iOS `KeyboardExtension` & `HostApp`.
/// Provides 3-mode decoding, Super Jianpin, Mixed CJK-English, Fuzzy Pinyin, Slot Focus,
/// 10 ms Nova anti-flicker AI reranking, and AI-enhanced post-commit next-word predictions.
public enum MigalaInputMode: Int32, CaseIterable, Sendable {
    case t9Shuangpin = 0
    case t9Quanpin = 1
    case qwertyQuanpin = 2
}

public struct MigalaPredictionResult: Equatable, Sendable {
    public let predictions: [String]
    public let aiPromoted: Bool

    public init(predictions: [String], aiPromoted: Bool = false) {
        self.predictions = predictions
        self.aiPromoted = aiPromoted
    }
}

/// C-ABI declarations matching `crates/migala-ffi/include/migala_ffi.h`.
/// When linking `MigalaFFI.xcframework`, these bind directly to the static Rust symbols.
@_silgen_name("migala_engine_open")
private func c_migala_engine_open(
    _ dict: UnsafePointer<CChar>,
    _ user: UnsafePointer<CChar>,
    _ scheme: UnsafePointer<CChar>?
) -> UInt64

@_silgen_name("migala_engine_destroy")
private func c_migala_engine_destroy(_ handle: UInt64)

@_silgen_name("migala_engine_set_mode")
private func c_migala_engine_set_mode(_ handle: UInt64, _ mode: Int32) -> Int32

@_silgen_name("migala_engine_set_fuzzy")
private func c_migala_engine_set_fuzzy(_ handle: UInt64, _ flags: UInt32) -> Int32

@_silgen_name("migala_engine_focus_slot")
private func c_migala_engine_focus_slot(_ handle: UInt64, _ slot: UInt32) -> Int32

@_silgen_name("migala_engine_set_context")
private func c_migala_engine_set_context(_ handle: UInt64, _ context: UnsafePointer<CChar>?) -> Int32

@_silgen_name("migala_engine_input_key")
private func c_migala_engine_input_key(_ handle: UInt64, _ scalar: UInt32) -> Int32

@_silgen_name("migala_engine_backspace")
private func c_migala_engine_backspace(_ handle: UInt64) -> Int32

@_silgen_name("migala_engine_clear")
private func c_migala_engine_clear(_ handle: UInt64) -> Int32

@_silgen_name("migala_engine_select_candidate")
private func c_migala_engine_select_candidate(_ handle: UInt64, _ index: UInt32) -> Int32

@_silgen_name("migala_engine_lock_syllable")
private func c_migala_engine_lock_syllable(_ handle: UInt64, _ slot: UInt32, _ syllable: UnsafePointer<CChar>) -> Int32

@_silgen_name("migala_engine_snapshot_json")
private func c_migala_engine_snapshot_json(_ handle: UInt64) -> UnsafeMutablePointer<CChar>?

@_silgen_name("migala_engine_predict_json")
private func c_migala_engine_predict_json(_ handle: UInt64, _ context: UnsafePointer<CChar>?, _ limit: UInt32) -> UnsafeMutablePointer<CChar>?

@_silgen_name("migala_reranker_open")
private func c_migala_reranker_open(_ modelDir: UnsafePointer<CChar>) -> UInt64

@_silgen_name("migala_reranker_destroy")
private func c_migala_reranker_destroy(_ handle: UInt64)

@_silgen_name("migala_reranker_score")
private func c_migala_reranker_score(
    _ handle: UInt64,
    _ context: UnsafePointer<CChar>,
    _ candidatesJson: UnsafePointer<CChar>
) -> UnsafeMutablePointer<CChar>?

@_silgen_name("migala_reranker_predict")
private func c_migala_reranker_predict(
    _ handle: UInt64,
    _ context: UnsafePointer<CChar>,
    _ seedsJson: UnsafePointer<CChar>,
    _ limit: UInt32
) -> UnsafeMutablePointer<CChar>?

@_silgen_name("migala_string_free")
private func c_migala_string_free(_ ptr: UnsafeMutablePointer<CChar>?)

public final class MigalaCoreBridge {
    private var engineHandle: UInt64 = 0
    private var rerankerHandle: UInt64 = 0

    public init?(dictPath: String, userDictPath: String, schemeJson: String? = nil) {
        let handle: UInt64 = dictPath.withCString { dPtr in
            userDictPath.withCString { uPtr in
                if let schemeJson {
                    return schemeJson.withCString { sPtr in
                        c_migala_engine_open(dPtr, uPtr, sPtr)
                    }
                } else {
                    return c_migala_engine_open(dPtr, uPtr, nil)
                }
            }
        }
        guard handle != 0 else { return nil }
        self.engineHandle = handle
    }

    deinit {
        closeReranker()
        if engineHandle != 0 {
            c_migala_engine_destroy(engineHandle)
            engineHandle = 0
        }
    }

    /// Release neural LM handle immediately on `didReceiveMemoryWarning()` or keyboard hide
    /// so `KeyboardExtension` stays comfortably below the 60 MB iOS Jetsam ceiling.
    public func closeReranker() {
        if rerankerHandle != 0 {
            c_migala_reranker_destroy(rerankerHandle)
            rerankerHandle = 0
        }
    }

    @discardableResult
    public func loadReranker(modelDir: String) -> Bool {
        closeReranker()
        rerankerHandle = modelDir.withCString { c_migala_reranker_open($0) }
        return rerankerHandle != 0
    }

    public func setMode(_ mode: MigalaInputMode) {
        _ = c_migala_engine_set_mode(engineHandle, mode.rawValue)
    }

    public func setFuzzy(_ flags: UInt32) {
        _ = c_migala_engine_set_fuzzy(engineHandle, flags)
    }

    public func focusSlot(_ slot: Int) {
        guard slot >= 0 else { return }
        _ = c_migala_engine_focus_slot(engineHandle, UInt32(slot))
    }

    public func inputKey(_ ch: Character) {
        guard let scalar = ch.unicodeScalars.first else { return }
        _ = c_migala_engine_input_key(engineHandle, scalar.value)
    }

    public func backspace() {
        _ = c_migala_engine_backspace(engineHandle)
    }

    public func clear() {
        _ = c_migala_engine_clear(engineHandle)
    }

    public func selectCandidate(_ index: Int) {
        guard index >= 0 else { return }
        _ = c_migala_engine_select_candidate(engineHandle, UInt32(index))
    }

    public func lockSyllable(slot: Int, spelling: String) {
        guard slot >= 0 else { return }
        spelling.withCString { ptr in
            _ = c_migala_engine_lock_syllable(engineHandle, UInt32(slot), ptr)
        }
    }

    public func snapshotJson() -> String? {
        takeOwnedString(c_migala_engine_snapshot_json(engineHandle))
    }

    /// Post-commit next-word predictions combining Stage-1 lexicon/bigrams with optional Stage-2 local GPT-2 LM.
    public func predictNext(context: String, limit: Int = 10) -> MigalaPredictionResult {
        let clamped = UInt32(max(1, min(limit, 20)))
        let stage1Json: String? = context.withCString { ctxPtr in
            takeOwnedString(c_migala_engine_predict_json(engineHandle, ctxPtr, clamped))
        }
        guard let stage1Json,
              let data = stage1Json.data(using: .utf8),
              let seeds = (try? JSONSerialization.jsonObject(with: data)) as? [String],
              !seeds.isEmpty else {
            return MigalaPredictionResult(predictions: [], aiPromoted: false)
        }

        guard rerankerHandle != 0 else {
            return MigalaPredictionResult(predictions: seeds, aiPromoted: false)
        }

        let aiJson: String? = context.withCString { ctxPtr in
            stage1Json.withCString { seedsPtr in
                takeOwnedString(c_migala_reranker_predict(rerankerHandle, ctxPtr, seedsPtr, clamped))
            }
        }
        guard let aiJson,
              let aiData = aiJson.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: aiData)) as? [String: Any],
              let preds = obj["predictions"] as? [String] else {
            return MigalaPredictionResult(predictions: seeds, aiPromoted: false)
        }
        let promoted = (obj["promoted"] as? Bool) ?? false
        return MigalaPredictionResult(predictions: preds, aiPromoted: promoted)
    }

    private func takeOwnedString(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
        guard let raw else { return nil }
        defer { c_migala_string_free(raw) }
        return String(cString: raw)
    }
}
