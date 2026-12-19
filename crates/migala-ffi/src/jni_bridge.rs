use jni::{
    objects::{JObject, JString},
    sys::{jboolean, jint, jlong, jstring},
    JNIEnv,
};

use super::*;

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_rankNative(
    mut env: JNIEnv,
    _: JObject,
    request: JString,
) -> jstring {
    let json = java_text(&mut env, &request);
    java_string(&mut env, || ranking::rank(&json?))
}

fn java_text(env: &mut JNIEnv<'_>, value: &JString<'_>) -> Result<String> {
    if value.is_null() {
        return Err(invalid("required Java string is null"));
    }
    let java_str = env
        .get_string(value)
        .map_err(|_| invalid("could not read Java string"))?;
    Ok(String::from(java_str))
}

fn java_string(env: &mut JNIEnv<'_>, f: impl FnOnce() -> Result<String>) -> jstring {
    guarded(|| {
        env.new_string(f()?)
            .map(|value| value.into_raw())
            .map_err(|_| invalid("could not allocate Java string"))
    })
    .unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_qwertyHintsNative(
    mut env: JNIEnv,
    _: JObject,
    mode: jint,
) -> jstring {
    java_string(&mut env, || qwerty_hints(mode))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_candidateFirstStrokesNative(
    _: JNIEnv,
    _: JObject,
    _: JString,
    _: jint,
) -> jint {
    0 // Reserved for older APKs.
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_validateSchemeNative(
    mut env: JNIEnv,
    _: JObject,
    value: JString,
) -> jint {
    status(guarded(|| {
        ShuangpinSchemeLoader::from_json(&java_text(&mut env, &value)?)?;
        Ok(())
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_backupUserDictNative(
    mut env: JNIEnv,
    _: JObject,
    user: JString,
) -> jstring {
    let path = java_text(&mut env, &user);
    java_string(&mut env, || UserDict::open(path?)?.export_tsv())
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_restoreUserDictNative(
    mut env: JNIEnv,
    _: JObject,
    user: JString,
    value: JString,
) -> jint {
    status(guarded(|| {
        let text = java_text(&mut env, &value)?;
        UserDict::open(java_text(&mut env, &user)?)?.merge_tsv(&text)
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_openNative(
    mut env: JNIEnv,
    _: JObject,
    dict: JString,
    user: JString,
    scheme: JString,
) -> jlong {
    guarded(|| {
        let json = if scheme.is_null() {
            None
        } else {
            Some(java_text(&mut env, &scheme)?)
        };
        open(
            &java_text(&mut env, &dict)?,
            &java_text(&mut env, &user)?,
            json.as_deref(),
        )
    })
    .unwrap_or(0) as jlong
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_destroyNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
) {
    migala_engine_destroy(id as u64);
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_keyNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    scalar: jint,
) -> jint {
    migala_engine_input_key(id as u64, scalar as u32)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_keyDeferredNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    scalar: jint,
) -> jint {
    status(with_engine(id as u64, |engine| {
        let key = char::from_u32(scalar as u32).ok_or_else(|| invalid("invalid Unicode scalar"))?;
        engine.input_key_deferred(key)?;
        Ok(())
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_setModeNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    mode: jint,
) -> jint {
    migala_engine_set_mode(id as u64, mode)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_setFuzzyNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    flags: jint,
) -> jint {
    migala_engine_set_fuzzy(id as u64, flags as u32)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_focusSlotNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    slot: jint,
) -> jint {
    if slot < 0 {
        return -1;
    }
    migala_engine_focus_slot(id as u64, slot as u32)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_setContextNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    context: JString,
) -> jint {
    status(guarded(|| {
        with_engine(id as u64, |engine| {
            if context.is_null() {
                engine.clear_context();
            } else {
                engine.set_context(&java_text(&mut env, &context)?);
            }
            Ok(())
        })
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_pinyinNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    scalar: jint,
) -> jint {
    status(with_engine(id as u64, |engine| {
        let key = char::from_u32(scalar as u32).ok_or_else(|| invalid("invalid Unicode scalar"))?;
        engine.input_pinyin_letter(key)?;
        Ok(())
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_checkpointNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
) -> jint {
    status(with_engine(id as u64, MigalaEngine::checkpoint_composition))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_settleNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    keep: jboolean,
) -> jint {
    status(with_engine(id as u64, |engine| {
        engine.settle_composition(keep != 0)
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_backspaceNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
) -> jint {
    migala_engine_backspace(id as u64)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_clearNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
) -> jint {
    migala_engine_clear(id as u64)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_refreshUserDictNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
) -> jint {
    status(with_engine(
        id as u64,
        MigalaEngine::refresh_user_dictionary,
    ))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_selectNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    index: jint,
) -> jint {
    migala_engine_select_candidate(id as u64, index as u32)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_selectDeferredNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
    index: jint,
) -> jint {
    status(with_engine(id as u64, |engine| {
        engine.select_candidate_deferred(index as u32 as usize)
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_learnNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    word: JString,
    pinyin: JString,
) -> jint {
    status(with_engine(id as u64, |engine| {
        engine.user_dict().learn(
            &java_text(&mut env, &word)?,
            &java_text(&mut env, &pinyin)?,
            1,
        )
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_lockNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    slot: jint,
    value: JString,
) -> jint {
    status(guarded(|| {
        with_engine(id as u64, |engine| {
            engine.lock_syllable(slot as u32 as usize, &java_text(&mut env, &value)?)
        })
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_snapshotNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
) -> jstring {
    java_string(&mut env, || with_engine(id as u64, snapshot))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_mobileSnapshotNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
) -> jstring {
    java_string(&mut env, || {
        with_engine(id as u64, |engine| engine.mobile_snapshot_json())
    })
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_predictionExclusionsNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    context: JString,
) -> jstring {
    let context = java_text(&mut env, &context);
    java_string(&mut env, || {
        with_engine(id as u64, |engine| {
            engine.prediction_exclusions_json(&context?)
        })
    })
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_predictNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    context: JString,
    limit: jint,
) -> jstring {
    let ctx_res = if context.is_null() {
        Ok(None)
    } else {
        java_text(&mut env, &context).map(Some)
    };
    java_string(&mut env, || {
        let ctx = ctx_res?;
        with_engine(id as u64, |engine| {
            let list = engine.predict_next(ctx.as_deref(), (limit as usize).clamp(1, 24))?;
            Ok(serde_json::to_string(&list)?)
        })
    })
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_suggestEnglishNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    prefix: JString,
    limit: jint,
) -> jstring {
    let prefix_res = java_text(&mut env, &prefix);
    java_string(&mut env, || {
        let raw = prefix_res?;
        with_engine(id as u64, |engine| {
            let list = engine.suggest_english(&raw, (limit as usize).clamp(1, 32))?;
            Ok(serde_json::to_string(&list)?)
        })
    })
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_pinNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    word: JString,
    pinyin: JString,
    value: jboolean,
) -> jint {
    status(guarded(|| {
        with_engine(id as u64, |engine| {
            engine.pin(
                &java_text(&mut env, &word)?,
                &java_text(&mut env, &pinyin)?,
                value != 0,
            )
        })
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_blockNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    word: JString,
    pinyin: JString,
    value: jboolean,
) -> jint {
    status(guarded(|| {
        with_engine(id as u64, |engine| {
            engine.block(
                &java_text(&mut env, &word)?,
                &java_text(&mut env, &pinyin)?,
                value != 0,
            )
        })
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_exportNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
) -> jstring {
    java_string(&mut env, || with_engine(id as u64, export))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_importNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    value: JString,
) -> jint {
    status(guarded(|| {
        with_engine(id as u64, |engine| {
            engine.import_tsv(&java_text(&mut env, &value)?)
        })
    }))
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_openRerankerNative(
    mut env: JNIEnv,
    _: JObject,
    model_dir: JString,
) -> jlong {
    guarded(|| open_reranker(&java_text(&mut env, &model_dir)?)).unwrap_or(0) as jlong
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_destroyRerankerNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
) {
    migala_reranker_destroy(id as u64);
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_selfTestRerankerNative(
    _: JNIEnv,
    _: JObject,
    id: jlong,
) -> jint {
    migala_reranker_self_test(id as u64)
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_scoreRerankerNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    context: JString,
    candidates_json: JString,
) -> jstring {
    let ctx = java_text(&mut env, &context);
    let cands = java_text(&mut env, &candidates_json);
    java_string(&mut env, || {
        let ctx = ctx?;
        let cands = cands?;
        with_reranker(id as u64, |lm| score_reranker(lm, &ctx, &cands))
    })
}

#[no_mangle]
pub extern "system" fn Java_org_zacard_migalaime_spi_MigalaNative_00024Companion_predictRerankerNative(
    mut env: JNIEnv,
    _: JObject,
    id: jlong,
    context: JString,
    seeds_json: JString,
    limit: jint,
) -> jstring {
    let ctx = java_text(&mut env, &context);
    let seeds = java_text(&mut env, &seeds_json);
    java_string(&mut env, || {
        let ctx = ctx?;
        let seeds = seeds?;
        with_reranker(id as u64, |lm| {
            predict_reranker(lm, &ctx, &seeds, limit as usize)
        })
    })
}
