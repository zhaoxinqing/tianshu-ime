use std::{
    collections::HashMap,
    ffi::{c_char, CStr, CString},
    panic::{catch_unwind, AssertUnwindSafe},
    path::Path,
    ptr,
    sync::{
        atomic::{AtomicU64, Ordering},
        LazyLock, Mutex,
    },
};

use migala_core::{
    dictionary::StaticDictionary, Error, InputMode, LearningIntent, MigalaEngine, NeuralLm, Result,
    ShuangpinSchemeLoader, UserDict,
};

#[cfg(feature = "jni-bridge")]
mod jni_bridge;

static HANDLES: LazyLock<Mutex<HashMap<u64, MigalaEngine>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static RERANKERS: LazyLock<Mutex<HashMap<u64, NeuralLm>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static NEXT_ID: AtomicU64 = AtomicU64::new(1);

fn invalid(message: &str) -> Error {
    Error::Invalid(message.into())
}

fn guarded<T>(f: impl FnOnce() -> Result<T>) -> Result<T> {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| Err(invalid("native engine panicked")))
}

fn open(dict: &str, user: &str, json: Option<&str>) -> Result<u64> {
    let scheme = json.map_or_else(
        ShuangpinSchemeLoader::builtin,
        ShuangpinSchemeLoader::from_json,
    )?;
    // The native ABI requires private, immutable dictionary files and atomic replacement.
    let dictionary = unsafe { StaticDictionary::open(Path::new(dict))? };
    let user = UserDict::open(user)?;
    // Keep compatibility with the workspace MSRV, before Atomic::try_update.
    #[allow(deprecated)]
    let id = NEXT_ID
        .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
        .map_err(|_| invalid("native handle space exhausted"))?;
    HANDLES
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .insert(id, MigalaEngine::new(scheme, dictionary, user));
    Ok(id)
}

fn destroy(id: u64) {
    let engine = HANDLES
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .remove(&id);
    drop(engine);
}

fn with_engine<T>(id: u64, f: impl FnOnce(&mut MigalaEngine) -> Result<T>) -> Result<T> {
    let mut engines = HANDLES.lock().unwrap_or_else(|error| error.into_inner());
    let engine = engines
        .get_mut(&id)
        .ok_or_else(|| invalid("engine is closed or invalid"))?;
    // Catch here so unwinding never poisons the registry or releases a live borrow.
    guarded(|| f(engine))
}

fn snapshot(engine: &mut MigalaEngine) -> Result<String> {
    Ok(serde_json::to_string(&engine.snapshot())?)
}
fn export(engine: &mut MigalaEngine) -> Result<String> {
    engine.user_dict().export_tsv()
}
fn key(engine: &mut MigalaEngine, scalar: u32) -> Result<()> {
    engine.input_key(char::from_u32(scalar).ok_or_else(|| invalid("invalid Unicode scalar"))?)?;
    Ok(())
}

unsafe fn text<'a>(ptr: *const c_char) -> Result<&'a str> {
    if ptr.is_null() {
        return Err(invalid("required string is null"));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| invalid("invalid UTF-8"))
}

fn status(result: Result<()>) -> i32 {
    if result.is_ok() {
        0
    } else {
        -1
    }
}
fn owned_string(result: Result<String>) -> *mut c_char {
    result
        .ok()
        .and_then(|text| CString::new(text).ok())
        .map_or(ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// Non-null strings must be valid NUL-terminated UTF-8 during the call. The
/// dictionary inode must remain immutable until the handle is destroyed.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_open(
    dict: *const c_char,
    user: *const c_char,
    scheme: *const c_char,
) -> u64 {
    guarded(|| unsafe {
        open(
            text(dict)?,
            text(user)?,
            if scheme.is_null() {
                None
            } else {
                Some(text(scheme)?)
            },
        )
    })
    .unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn migala_engine_destroy(id: u64) {
    let _ = guarded(|| {
        destroy(id);
        Ok(())
    });
}

fn parse_mode(mode: i32) -> Result<InputMode> {
    match mode {
        0 => Ok(InputMode::T9Shuangpin),
        1 => Ok(InputMode::T9Quanpin),
        2 => Ok(InputMode::QwertyQuanpin),
        _ => Err(invalid("unknown input mode")),
    }
}

#[no_mangle]
pub extern "C" fn migala_engine_set_mode(id: u64, mode: i32) -> i32 {
    status(guarded(|| {
        let mode = parse_mode(mode)?;
        with_engine(id, |engine| {
            engine.set_mode(mode);
            Ok(())
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_set_fuzzy(id: u64, flags: u32) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| engine.set_fuzzy(flags))
    }))
}

/// Host opt-in for the current editor only; private/no-learning routes must pass false.
#[no_mangle]
pub extern "C" fn migala_engine_set_code_bucket_enabled(id: u64, enabled: bool) -> i32 {
    use migala_core::code_bucket::CodeBucketMode;
    status(with_engine(id, |engine| {
        engine.set_code_bucket_mode(if enabled {
            CodeBucketMode::PriorAndPrevious
        } else {
            CodeBucketMode::Off
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_invalidate_code_bucket_context(id: u64) -> i32 {
    status(with_engine(id, |engine| {
        engine.invalidate_code_bucket_context();
        Ok(())
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_focus_slot(id: u64, slot: u32) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| engine.focus_syllable(slot as usize))
    }))
}

/// # Safety
/// Non-null `context` must be valid NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_set_context(id: u64, context: *const c_char) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| {
            if context.is_null() {
                engine.clear_context();
            } else {
                engine.set_context(unsafe { text(context)? });
            }
            Ok(())
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_input_key(id: u64, scalar: u32) -> i32 {
    status(guarded(|| with_engine(id, |engine| key(engine, scalar))))
}

#[no_mangle]
pub extern "C" fn migala_engine_input_key_deferred(id: u64, scalar: u32) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| {
            let ch = char::from_u32(scalar).ok_or_else(|| invalid("invalid Unicode scalar"))?;
            engine.input_key_deferred(ch)?;
            Ok(())
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_input_pinyin(id: u64, scalar: u32) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| {
            let ch = char::from_u32(scalar).ok_or_else(|| invalid("invalid Unicode scalar"))?;
            engine.input_pinyin_letter(ch)?;
            Ok(())
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_checkpoint(id: u64) -> i32 {
    status(guarded(|| {
        with_engine(id, MigalaEngine::checkpoint_composition)
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_settle(id: u64, keep: bool) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| engine.settle_composition(keep))
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_backspace(id: u64) -> i32 {
    status(guarded(|| with_engine(id, MigalaEngine::backspace)))
}

#[no_mangle]
pub extern "C" fn migala_engine_clear(id: u64) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| {
            engine.clear();
            Ok(())
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_refresh_user_dict(id: u64) -> i32 {
    status(guarded(|| {
        with_engine(id, MigalaEngine::refresh_user_dictionary)
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_select_candidate(id: u64, index: u32) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| engine.select_candidate(index as usize))
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_select_candidate_deferred(id: u64, index: u32) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| {
            engine.select_candidate_deferred(index as usize)
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_select_candidate_deferred_with_intent(
    id: u64,
    index: u32,
    correction: bool,
) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| {
            engine
                .select_candidate_deferred_with_intent(index as usize, learning_intent(correction))
        })
    }))
}

fn learning_intent(correction: bool) -> LearningIntent {
    if correction {
        LearningIntent::Correction
    } else {
        LearningIntent::Default
    }
}

/// # Safety
/// Non-null strings must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_learn_mandarin(
    id: u64,
    word: *const c_char,
    pinyin: *const c_char,
    correction: bool,
) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| unsafe {
            engine.user_dict().learn_mandarin(
                text(word)?,
                text(pinyin)?,
                learning_intent(correction),
            )
        })
    }))
}

/// # Safety
/// Non-null strings must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_learn(
    id: u64,
    word: *const c_char,
    pinyin: *const c_char,
) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| unsafe {
            engine.user_dict().learn(text(word)?, text(pinyin)?, 1)
        })
    }))
}

/// # Safety
/// Non-null `syllable` must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_lock_syllable(
    id: u64,
    slot: u32,
    syllable: *const c_char,
) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| {
            engine.lock_syllable(slot as usize, unsafe { text(syllable)? })
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_snapshot_json(id: u64) -> *mut c_char {
    guarded(|| Ok(owned_string(with_engine(id, snapshot)))).unwrap_or(ptr::null_mut())
}

/// # Safety
/// Non-null strings must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_pin(
    id: u64,
    word: *const c_char,
    pinyin: *const c_char,
    value: bool,
) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| unsafe {
            engine.pin(text(word)?, text(pinyin)?, value)
        })
    }))
}

/// # Safety
/// Non-null strings must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_block(
    id: u64,
    word: *const c_char,
    pinyin: *const c_char,
    value: bool,
) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| unsafe {
            engine.block(text(word)?, text(pinyin)?, value)
        })
    }))
}

#[no_mangle]
pub extern "C" fn migala_engine_export_tsv(id: u64) -> *mut c_char {
    guarded(|| Ok(owned_string(with_engine(id, export)))).unwrap_or(ptr::null_mut())
}

/// # Safety
/// Non-null `tsv` must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_import_tsv(id: u64, tsv: *const c_char) -> i32 {
    status(guarded(|| {
        with_engine(id, |engine| engine.import_tsv(unsafe { text(tsv)? }))
    }))
}

/// # Safety
/// Non-null `scheme_json` must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_scheme_validate(scheme_json: *const c_char) -> i32 {
    status(guarded(|| {
        ShuangpinSchemeLoader::from_json(unsafe { text(scheme_json)? })?;
        Ok(())
    }))
}

/// # Safety
/// Non-null `user_path` must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_userdict_backup(user_path: *const c_char) -> *mut c_char {
    guarded(|| {
        let path = unsafe { text(user_path)? };
        Ok(owned_string(UserDict::open(path).and_then(|u| u.export_tsv())))
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// Non-null `user_path` and `tsv` must be NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_userdict_restore(
    user_path: *const c_char,
    tsv: *const c_char,
) -> i32 {
    status(guarded(|| {
        let path = unsafe { text(user_path)? };
        let body = unsafe { text(tsv)? };
        UserDict::open(path)?.merge_tsv(body)
    }))
}

fn open_reranker(model_dir: &str) -> Result<u64> {
    // SAFETY: Caller guarantees immutable unpacked model directory; replaced atomically.
    let lm = unsafe { NeuralLm::open(Path::new(model_dir))? };
    #[allow(deprecated)]
    let id = NEXT_ID
        .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
        .map_err(|_| invalid("native handle space exhausted"))?;
    RERANKERS
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .insert(id, lm);
    Ok(id)
}

fn destroy_reranker(id: u64) {
    let lm = RERANKERS
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .remove(&id);
    drop(lm);
}

fn with_reranker<T>(id: u64, f: impl FnOnce(&NeuralLm) -> Result<T>) -> Result<T> {
    let rerankers = RERANKERS.lock().unwrap_or_else(|error| error.into_inner());
    let lm = rerankers
        .get(&id)
        .ok_or_else(|| invalid("reranker is closed or invalid"))?;
    guarded(|| f(lm))
}

fn score_reranker(lm: &NeuralLm, context: &str, candidates_json: &str) -> Result<String> {
    let candidates: Vec<String> = serde_json::from_str(candidates_json)?;
    let refs: Vec<&str> = candidates.iter().map(String::as_str).collect();
    let scores = lm.score_candidates(context, &refs);
    Ok(serde_json::to_string(&scores)?)
}

fn predict_reranker(
    lm: &NeuralLm,
    context: &str,
    seeds_json: &str,
    limit: usize,
) -> Result<String> {
    let seeds: Vec<String> = serde_json::from_str(seeds_json)?;
    let refs: Vec<&str> = seeds.iter().map(String::as_str).collect();
    let (predictions, promoted) = lm.predict_next(context, &refs, limit.clamp(1, 24));
    Ok(serde_json::json!({
        "predictions": predictions,
        "promoted": promoted,
    })
    .to_string())
}

/// # Safety
/// Non-null `context` must be valid NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_predict_json(
    id: u64,
    context: *const c_char,
    limit: u32,
) -> *mut c_char {
    guarded(|| {
        let ctx_opt = if context.is_null() {
            None
        } else {
            Some(unsafe { text(context)? })
        };
        Ok(owned_string(with_engine(id, |engine| {
            let list = engine.predict_next(ctx_opt, (limit as usize).clamp(1, 24))?;
            Ok(serde_json::to_string(&list)?)
        })))
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// Non-null `prefix` must be valid NUL-terminated UTF-8 for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_engine_suggest_english_json(
    id: u64,
    prefix: *const c_char,
    limit: u32,
) -> *mut c_char {
    guarded(|| {
        let raw = unsafe { text(prefix)? };
        Ok(owned_string(with_engine(id, |engine| {
            let list = engine.suggest_english(raw, (limit as usize).clamp(1, 32))?;
            Ok(serde_json::to_string(&list)?)
        })))
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `model_dir` must be a valid NUL-terminated UTF-8 path to an immutable unpacked model directory.
#[no_mangle]
pub unsafe extern "C" fn migala_reranker_open(model_dir: *const c_char) -> u64 {
    guarded(|| unsafe { open_reranker(text(model_dir)?) }).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn migala_reranker_destroy(id: u64) {
    let _ = guarded(|| {
        destroy_reranker(id);
        Ok(())
    });
}

#[no_mangle]
pub extern "C" fn migala_reranker_self_test(id: u64) -> i32 {
    status(guarded(|| with_reranker(id, NeuralLm::self_test)))
}

/// # Safety
/// `context` and `candidates_json` must be valid NUL-terminated UTF-8 strings for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_reranker_score(
    id: u64,
    context: *const c_char,
    candidates_json: *const c_char,
) -> *mut c_char {
    guarded(|| {
        let ctx = unsafe { text(context)? };
        let cands = unsafe { text(candidates_json)? };
        Ok(owned_string(with_reranker(id, |lm| {
            score_reranker(lm, ctx, cands)
        })))
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `context` and `seeds_json` must be valid NUL-terminated UTF-8 strings for this call.
#[no_mangle]
pub unsafe extern "C" fn migala_reranker_predict(
    id: u64,
    context: *const c_char,
    seeds_json: *const c_char,
    limit: u32,
) -> *mut c_char {
    guarded(|| {
        let ctx = unsafe { text(context)? };
        let seeds = unsafe { text(seeds_json)? };
        Ok(owned_string(with_reranker(id, |lm| {
            predict_reranker(lm, ctx, seeds, limit as usize)
        })))
    })
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// Pass null or a live, unmodified pointer returned by one of the string APIs.
/// Release each returned pointer exactly once.
#[no_mangle]
pub unsafe extern "C" fn migala_string_free(value: *mut c_char) {
    let _ = guarded(|| {
        if !value.is_null() {
            drop(unsafe { CString::from_raw(value) });
        }
        Ok(())
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contains_panics_at_exported_boundary() {
        struct PanicFilter;
        impl migala_core::CandidateFilter for PanicFilter {
            fn filter(&self, _: &mut Vec<migala_core::Candidate>) {
                panic!("FFI regression test");
            }
        }
        let dict =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
        let id = open(dict.to_str().unwrap(), ":memory:", None).unwrap();
        with_engine(id, |engine| {
            engine.add_filter(Box::new(PanicFilter));
            Ok(())
        })
        .unwrap();
        assert_eq!(migala_engine_input_key(id, '8' as u32), -1);
        assert_eq!(migala_engine_clear(id), 0);
        migala_engine_destroy(id);
        assert!(migala_engine_snapshot_json(id).is_null());
    }
}
