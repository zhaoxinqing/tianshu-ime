use std::{
    ffi::{CStr, CString},
    path::Path,
    ptr,
};

use migala_ffi::*;

fn read(ptr: *mut std::ffi::c_char) -> String {
    assert!(!ptr.is_null());
    unsafe {
        let text = CStr::from_ptr(ptr).to_str().unwrap().to_owned();
        migala_string_free(ptr);
        text
    }
}

#[test]
fn ffi_typing_lifecycle_and_invalid_handles() {
    let storage = tempfile::tempdir().unwrap();
    let dict = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let dict = CString::new(dict.to_str().unwrap()).unwrap();
    let user = CString::new(storage.path().join("user.sqlite").to_str().unwrap()).unwrap();
    let baseline = unsafe { migala_engine_open(dict.as_ptr(), user.as_ptr(), ptr::null()) };
    assert_ne!(baseline, 0);
    for _ in 0..8 {
        let id = unsafe { migala_engine_open(dict.as_ptr(), user.as_ptr(), ptr::null()) };
        assert_ne!(id, 0);
        assert_eq!(migala_engine_input_key(id, 0xd800), -1);
        for ch in "8146".chars() {
            assert_eq!(migala_engine_input_key(id, ch as u32), 0);
        }
        let snapshot: serde_json::Value =
            serde_json::from_str(&read(migala_engine_snapshot_json(id))).unwrap();
        assert_eq!(snapshot["preedit"], "8146");
        assert_eq!(snapshot["candidates"][0]["text"], "中国");
        assert!(!snapshot["pinyin_candidates"].as_array().unwrap().is_empty());
        assert_eq!(
            unsafe { migala_engine_lock_syllable(id, 0, ptr::null()) },
            -1
        );
        let reading = CString::new("zhong").unwrap();
        assert_eq!(
            unsafe { migala_engine_lock_syllable(id, 0, reading.as_ptr()) },
            0
        );
        assert_eq!(migala_engine_select_candidate(id, 0), 0);
        let commit: serde_json::Value =
            serde_json::from_str(&read(migala_engine_snapshot_json(id))).unwrap();
        assert_eq!(commit["committed_text"], "中国");
        assert_eq!(commit["position"], "Idle");
        let exported = CString::new(read(migala_engine_export_tsv(id))).unwrap();
        assert_eq!(
            unsafe { migala_engine_import_tsv(id, exported.as_ptr()) },
            0
        );
        let en_prefix = CString::new("dont").unwrap();
        let en_cands: serde_json::Value = serde_json::from_str(&read(unsafe {
            migala_engine_suggest_english_json(id, en_prefix.as_ptr(), 8)
        }))
        .unwrap();
        assert_eq!(en_cands[0]["text"], "dont");
        assert_eq!(en_cands[1]["text"], "don't");
        assert_eq!(en_cands[1]["pinyin"], "@en");
        migala_engine_destroy(id);
        migala_engine_destroy(id);
        assert!(migala_engine_snapshot_json(id).is_null());
        assert_eq!(migala_engine_backspace(id), -1);
    }
    migala_engine_destroy(baseline);
    assert_eq!(
        unsafe { migala_engine_open(ptr::null(), user.as_ptr(), ptr::null()) },
        0
    );
    assert!(migala_engine_snapshot_json(0).is_null());
    unsafe {
        migala_string_free(ptr::null_mut());
    }
}

#[test]
fn ffi_qwerty_pinyin_scheme_validation_and_userdict_backup() {
    let storage = tempfile::tempdir().unwrap();
    let dict = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let scheme_file =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/schemes/migala3.json");
    let scheme_json = CString::new(std::fs::read_to_string(scheme_file).unwrap()).unwrap();
    assert_eq!(unsafe { migala_scheme_validate(scheme_json.as_ptr()) }, 0);
    let bad_scheme = CString::new("{\"invalid\":true}").unwrap();
    assert_eq!(unsafe { migala_scheme_validate(bad_scheme.as_ptr()) }, -1);

    let dict_c = CString::new(dict.to_str().unwrap()).unwrap();
    let user_c = CString::new(storage.path().join("ios_user.sqlite3").to_str().unwrap()).unwrap();
    let id = unsafe { migala_engine_open(dict_c.as_ptr(), user_c.as_ptr(), scheme_json.as_ptr()) };
    assert_ne!(id, 0);
    assert_eq!(migala_engine_set_mode(id, 2), 0); // QwertyQuanpin
    for ch in "zhongguo".chars() {
        assert_eq!(migala_engine_input_pinyin(id, ch as u32), 0);
    }
    let snap: serde_json::Value =
        serde_json::from_str(&read(migala_engine_snapshot_json(id))).unwrap();
    assert_eq!(snap["candidates"][0]["text"], "中国");
    assert_eq!(migala_engine_select_candidate(id, 0), 0);

    let ctx = CString::new("今天去医院").unwrap();
    let pred_json = read(unsafe { migala_engine_predict_json(id, ctx.as_ptr(), 8) });
    let preds: Vec<String> = serde_json::from_str(&pred_json).unwrap();
    assert!(!preds.is_empty());

    let backup = read(unsafe { migala_userdict_backup(user_c.as_ptr()) });
    assert!(backup.contains("中国"));
    let backup_c = CString::new(backup).unwrap();
    let user2_c = CString::new(storage.path().join("ios_user2.sqlite3").to_str().unwrap()).unwrap();
    assert_eq!(
        unsafe { migala_userdict_restore(user2_c.as_ptr(), backup_c.as_ptr()) },
        0
    );
    assert_eq!(migala_engine_refresh_user_dict(id), 0);
    migala_engine_destroy(id);
}

#[test]
fn ios_cmigala_header_matches_canonical_ffi_header() {
    let canonical = include_str!("../include/migala_ffi.h");
    let ios_copy = include_str!("../../../platforms/ios/Sources/CMigalaFFI/include/cmigala_ffi.h");
    assert_eq!(canonical, ios_copy);
}

#[test]
fn exact_jni_symbol_and_signature_parity() {
    let kotlin = include_str!("../../../platforms/android/core-spi/src/main/kotlin/org/zacard/migalaime/spi/MigalaNative.kt");
    let rust = include_str!("../src/jni_bridge.rs");
    let package = kotlin
        .lines()
        .find_map(|l| l.strip_prefix("package "))
        .unwrap()
        .replace('.', "_");
    let rust_exports: Vec<_> = rust
        .match_indices("pub extern \"system\" fn ")
        .map(|(i, token)| &rust[i + token.len()..])
        .collect();
    let mut matched = 0;
    let (companion, instance) = kotlin.split_once("    fun key(").unwrap();
    let declarations = [
        (companion, "MigalaNative_00024Companion"),
        (instance, "MigalaNative"),
    ]
    .into_iter()
    .flat_map(|(source, class)| {
        source.lines().filter_map(move |line| {
            line.trim()
                .strip_prefix("private external fun ")
                .map(|declaration| (class, declaration))
        })
    });
    for (class, line) in declarations {
        let (method, signature) = line.split_once('(').unwrap();
        let (parameters, result) = signature.split_once(')').unwrap();
        let name = format!("Java_{package}_{class}_{method}(");
        let declaration = rust_exports
            .iter()
            .find_map(|s| s.strip_prefix(&name))
            .unwrap_or_else(|| panic!("Missing {name}"));
        let (rust_parameters, rust_result) = declaration.split_once(')').unwrap();
        let mut rust_parameters = rust_parameters
            .split(',')
            .filter(|s| !s.trim().is_empty())
            .map(|s| s.split_once(':').unwrap().1.trim());
        assert_eq!(rust_parameters.next(), Some("JNIEnv"));
        assert_eq!(rust_parameters.next(), Some("JObject"));
        for parameter in parameters.split(',').filter(|s| !s.is_empty()) {
            let ty = parameter.split_once(':').unwrap().1.trim();
            assert_eq!(
                rust_parameters.next(),
                Some(native_type(ty, false)),
                "{method}"
            );
        }
        assert!(rust_parameters.next().is_none(), "{method}");
        let expected = result
            .trim()
            .strip_prefix(':')
            .map_or("", |ty| native_type(ty.trim(), true));
        assert_eq!(
            rust_result
                .split('{')
                .next()
                .unwrap()
                .trim()
                .trim_start_matches("-> "),
            expected,
            "{method}"
        );
        matched += 1;
    }
    assert_eq!(matched, 33);
    assert_eq!(matched, rust_exports.len());
}

fn native_type(kotlin: &str, result: bool) -> &'static str {
    match kotlin {
        "Long" => "jlong",
        "Int" => "jint",
        "Boolean" => "jboolean",
        "String" | "String?" if result => "jstring",
        "String" | "String?" => "JString",
        _ => panic!("unknown Kotlin type {kotlin}"),
    }
}
