#![allow(clippy::missing_safety_doc)]
use std::{
    ffi::{c_char, CStr, CString},
    ptr,
};

use migala_core::{InputSession, KeyAction, ShuangpinSchemeLoader};

pub struct MigalaEngine {
    _scheme: migala_core::ShuangpinScheme,
    session: InputSession,
}

#[no_mangle]
pub unsafe extern "C" fn migala_engine_new(scheme_json: *const c_char) -> *mut MigalaEngine {
    let scheme = if scheme_json.is_null() {
        ShuangpinSchemeLoader::builtin().ok()
    } else {
        // SAFETY: caller provides a NUL-terminated UTF-8 string for the duration of this call.
        unsafe { CStr::from_ptr(scheme_json) }
            .to_str()
            .ok()
            .and_then(|json| ShuangpinSchemeLoader::from_json(json).ok())
    };
    scheme
        .map(|scheme| {
            Box::into_raw(Box::new(MigalaEngine {
                _scheme: scheme,
                session: InputSession::new(),
            }))
        })
        .unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn migala_engine_free(engine: *mut MigalaEngine) {
    if !engine.is_null() {
        drop(Box::from_raw(engine));
    }
}

#[no_mangle]
pub unsafe extern "C" fn migala_engine_key(engine: *mut MigalaEngine, key: u8) -> u8 {
    engine
        .as_mut()
        .map(|engine| match engine.session.input_key(key as char) {
            KeyAction::NoOp => 0,
            KeyAction::Space => 1,
            KeyAction::DirectPunctuation => 2,
            KeyAction::Commit => 3,
            KeyAction::LockDelimiter => 4,
            KeyAction::Input => 5,
        })
        .unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn migala_engine_snapshot_json(engine: *const MigalaEngine) -> *mut c_char {
    let Some(engine) = engine.as_ref() else {
        return ptr::null_mut();
    };
    let snapshot = engine.session.snapshot();
    let json = serde_json::json!({"digits": snapshot.digits, "position": format!("{:?}", snapshot.position), "locked": snapshot.locked.iter().map(|(slot, syllable)| serde_json::json!({"slot": slot, "syllable": syllable.spelling()})).collect::<Vec<_>>()});
    CString::new(json.to_string())
        .ok()
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn migala_string_free(value: *mut c_char) {
    if !value.is_null() {
        drop(CString::from_raw(value));
    }
}

#[cfg(feature = "jni-bridge")]
pub mod jni_bridge {
    use super::*;
    use jni::{
        objects::{JClass, JString},
        sys::jlong,
        JNIEnv,
    };
    #[no_mangle]
    pub extern "system" fn Java_org_zacard_migalaime_core_MigalaNative_create(
        mut env: JNIEnv,
        _: JClass,
        json: JString,
    ) -> jlong {
        env.get_string(&json)
            .ok()
            .and_then(|value| CString::new(value.to_bytes()).ok())
            .map_or(0, |json| unsafe { migala_engine_new(json.as_ptr()) }
                as jlong)
    }
    #[no_mangle]
    #[allow(clippy::missing_safety_doc)]
    pub unsafe extern "system" fn Java_org_zacard_migalaime_core_MigalaNative_destroy(
        _: JNIEnv,
        _: JClass,
        handle: jlong,
    ) {
        migala_engine_free(handle as *mut MigalaEngine);
    }
}
