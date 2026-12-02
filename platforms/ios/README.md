# 天枢输入法（Tianshu IME v1.2.1）iOS Phase 5 (M5) Integration Guide

## 1. Building `MigalaFFI.xcframework`

Build `migala-ffi` for iPhone (`aarch64-apple-ios`) and Apple Silicon Simulator (`aarch64-apple-ios-sim`):

```sh
cargo build --locked --release -p migala-ffi --no-default-features --target aarch64-apple-ios
cargo build --locked --release -p migala-ffi --no-default-features --target aarch64-apple-ios-sim

xcodebuild -create-xcframework \
  -library target/aarch64-apple-ios/release/libmigala_ffi.a \
  -headers crates/migala-ffi/include \
  -library target/aarch64-apple-ios-sim/release/libmigala_ffi.a \
  -headers crates/migala-ffi/include \
  -output platforms/ios/MigalaFFI.xcframework
```

Drop `MigalaFFI.xcframework` and `Sources/MigalaCoreKit/MigalaBridge.swift` into both the `HostApp` and `KeyboardExtension` Xcode targets.

## 2. Shared Rust Core Parity (`migala_ffi.h`)

All core IME capabilities run inside zero-GC Rust (`crates/migala-core`) and work identically on Android and iOS:

- **3 Chinese Modes**: `migala_engine_set_mode` (`0 = T9Shuangpin`, `1 = T9Quanpin`, `2 = QwertyQuanpin`)
- **Super Jianpin (超级简拼)**:
  - 26-key zero-initial (`a/e/o`, e.g. `aq -> 安全`, `aw -> 安慰`) + exact-syllable collision coexistence (`da -> 大 / 答案`)
  - O(1) dictionary acronym index for both 26-key (`ylsf -> 一路顺风`, `zhrmghg -> 中华人民共和国`) and 9-key T9 (`9573 -> 一路顺风`, `2497 -> 不好意思`)
- **Seamless Mixed CJK-English**: Inline English DAG edges (`lianjiewifi -> 连接WiFi`, `kanxiabug -> 看下Bug`), prefix completions, T9 English (`9434 -> WiFi`), and uppercase Shift pass-through (`iPhone`)
- **Nova Typo Tolerance & 11-Pair Fuzzy Pinyin**: `migala_engine_set_fuzzy(handle, flags)`
- **Per-Syllable Focus & Re-Selection**: `migala_engine_focus_slot(handle, slot)` + `migala_engine_lock_syllable(handle, slot, spelling)`
- **Post-Commit Next-Word Predictions (自动联想词 + 本地 AI 接入)**:
  - Stage 1 (`< 0.2 ms`): `migala_engine_predict_json(handle, context, limit)` (UserDict personal continuations + Bigrams + Conversational Collocations + Phrase Suffixes)
  - Stage 2 (`< 8 ms` 10 ms anti-flicker sync window): `migala_reranker_predict(reranker_handle, context, seeds_json, limit)` (Causal GPT-2 Top-K next-character/2-char generation + contextual log-likelihood rerank)

## 3. iOS `UIInputViewController` 60–70 MB Jetsam Memory Budget

- Enable App Group `group.org.zacard.migalaime` for `HostApp` and `KeyboardExtension` (100% zero network APIs; CI symbol audit enforces zero `URLSession` / `Network.framework` imports).
- Store `sys_dict.bin` (`3.3 MB`, read-only `mmap`), `migala3.json`, `user_dict.sqlite3`, and optional text reranker weights inside the App Group container via atomic rename.
- Dirty heap inside `KeyboardExtension`:
  - `MigalaEngine` + `LexiconAux` (`u64` packed keys): **`~1.8 MB`**
  - `NeuralLm` KV-cache: **`~2.5 MB`** (weights are read-only `mmap`; release handle on `viewDidDisappear` / `didReceiveMemoryWarning`)
  - Offline `SenseVoice-Small` / `WhisperKit` ASR runs in **`HostApp`** (microphone capture + Darwin Notification + App Group IPC `< 100 ms` back to `KeyboardExtension`).

## 4. iOS UI Layout Geometry Parity

Match the shared iOS Native Minimalist tokens (`IosMinimal`):
- Compact height: `44pt` header (`16pt` preedit without raw digit suffix + `28pt` candidate strip) + `196pt` body (`240pt` total).
- Widened T9 side columns: Left column `17.5%` (always padded to `>= 4` slots), Center 3 T9 columns `21.0% × 3`, Right function column `19.5%` (`⌫`, **`清空`** for 1-tap composition/prediction clear, and 2-row `#007AFF` Return CTA). Status bar houses the pure vector mode icon and single microphone key.
