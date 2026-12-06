use std::path::Path;

use migala_core::{
    dictionary::StaticDictionary, LearningIntent, MigalaEngine, ShuangpinSchemeLoader, SyllableId,
    UserDict,
};

fn engine(user: UserDict) -> MigalaEngine {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(path).unwrap() },
        user,
    )
}

fn type_code(engine: &mut MigalaEngine, code: &str) {
    engine.clear();
    engine.clear_context();
    for key in code.chars() {
        engine.input_key(key).unwrap();
    }
}

fn rank(engine: &MigalaEngine, word: &str) -> Option<usize> {
    engine
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == word)
        .map(|i| i + 1)
}

fn choose_three(engine: &mut MigalaEngine, word: &str, code: &str) -> usize {
    type_code(engine, code);
    for _ in 0..3 {
        let index = rank(engine, word).unwrap_or_else(|| panic!("lost {word} for {code}")) - 1;
        engine.select_candidate(index).unwrap();
        assert_eq!(engine.snapshot().completed_phrase, Some(word));
        type_code(engine, code);
    }
    rank(engine, word).unwrap()
}

#[test]
fn meeting_and_hold_reach_first_after_three_choices() {
    for (word, code, initial_rank) in [("会议", "4694", 4), ("举行", "5891", 12)] {
        let mut e = engine(UserDict::in_memory().unwrap());
        type_code(&mut e, code);
        assert_eq!(rank(&e, word), Some(initial_rank));
        assert_eq!(choose_three(&mut e, word, code), 1);
    }
}

#[test]
fn default_repetition_does_not_drown_out_explicit_correction() {
    for count in [3, 20, 100] {
        let mut e = engine(UserDict::in_memory().unwrap());
        for _ in 0..count {
            type_code(&mut e, "4694");
            e.input_key('0').unwrap();
            assert_eq!(e.snapshot().completed_phrase, Some("回忆"));
        }
        let row = e.user_dict().get_state("回忆", "hui yi").unwrap().unwrap();
        assert_eq!(row.frequency, 1);
        assert_eq!(
            choose_three(&mut e, "会议", "4694"),
            1,
            "after {count} default accepts"
        );
    }
}

#[test]
fn deep_rank_cohort_improves_after_three_choices() {
    // A fixed cohort to avoid changing the denominator when the display order changes.
    // All 399 selectable ranks >10 on d9c54eb from the independent wordfreq panel;
    // the old learning policy promoted 146/399 (36.59%) after three choices.
    let baseline = include_str!("../../accuracy-bench/data/wordfreq-zh-deep-baseline.tsv");
    let mut e = engine(UserDict::in_memory().unwrap());
    let mut first = 0;
    let mut total = 0;
    for line in baseline.lines().filter(|line| !line.starts_with('#')) {
        let mut fields = line.split('\t');
        let word = fields.next().unwrap();
        let code = fields.next().unwrap();
        assert!(fields.next().unwrap().parse::<usize>().unwrap() > 10);
        first += usize::from(choose_three(&mut e, word, code) == 1);
        for row in e.user_dict().all().unwrap() {
            e.user_dict().remove(&row.word, &row.pinyin).unwrap();
        }
        total += 1;
    }
    assert_eq!(total, 399);
    println!(
        "deep cohort: {first}/{total} reach #1 ({:.2}%)",
        100.0 * first as f64 / total as f64
    );
    assert!(
        first * 100 >= total * 90,
        "only {first}/{total} reached first"
    );
}

#[test]
fn deferred_confirmation_and_rollback_preserve_intent_without_early_writes() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("user.sqlite");
    let mut e = engine(UserDict::open(&path).unwrap());
    type_code(&mut e, "4694");
    e.checkpoint_composition().unwrap();
    e.input_key_deferred('0').unwrap();
    assert_eq!(e.snapshot().completed_phrase, Some("回忆"));
    assert_eq!(
        e.snapshot().deferred_learning_intent,
        Some(LearningIntent::Default)
    );
    assert!(e.user_dict().all().unwrap().is_empty());
    e.settle_composition(false).unwrap();
    assert!(e.snapshot().deferred_learning_intent.is_none());
    for _ in 0..3 {
        type_code(&mut e, "4694");
        e.select_candidate_deferred(rank(&e, "会议").unwrap() - 1)
            .unwrap();
        let snapshot = e.snapshot();
        e.user_dict()
            .learn_mandarin(
                snapshot.completed_phrase.unwrap(),
                snapshot.deferred_reading.unwrap(),
                snapshot.deferred_learning_intent.unwrap(),
            )
            .unwrap();
    }
    drop(e);
    let mut e = engine(UserDict::open(&path).unwrap());
    type_code(&mut e, "4694");
    assert_eq!(rank(&e, "会议"), Some(1));
}

fn shuangpin_code(reading: &str) -> String {
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    reading
        .split_whitespace()
        .flat_map(|s| scheme.encode(SyllableId::parse(s).unwrap()).digits())
        .map(|d| char::from(b'0' + d))
        .collect()
}

#[test]
fn long_oov_phrases_do_not_reach_first_after_three_explicit_corrections() {
    for (word, reading) in [
        ("妮豪世届", "ni hao shi jie"),
        ("妮豪世届津", "ni hao shi jie jin"),
    ] {
        let mut e = engine(UserDict::in_memory().unwrap());
        let code = shuangpin_code(reading);
        // Seed a newly composed OOV phrase, then explicitly reselect it three times.
        e.user_dict()
            .learn_mandarin(word, reading, LearningIntent::Default)
            .unwrap();
        type_code(&mut e, &code);
        for _ in 0..3 {
            let position = rank(&e, word).expect("learned OOV remains selectable");
            assert!(position > 1, "{word}: rank {position}");
            e.select_candidate(position - 1).unwrap();
            assert_eq!(e.snapshot().completed_phrase, Some(word));
            type_code(&mut e, &code);
        }
        let position = rank(&e, word);
        assert!(position.is_some_and(|r| r > 1), "{word}: rank {position:?}");
        let learned = e.user_dict().get_state(word, reading).unwrap().unwrap();
        assert_eq!(learned.frequency, 1 + 3 * 8);
    }
}

#[test]
fn oov_phrases_use_a_conservative_prior_but_can_be_pinned() {
    for (word, reading) in [
        ("妮豪", "ni hao"),
        ("知湿", "zhi shi"),
        ("妮豪迪", "ni hao di"),
    ] {
        let code = shuangpin_code(reading);
        let mut e = engine(UserDict::in_memory().unwrap());
        for _ in 0..3 {
            e.user_dict()
                .learn_mandarin(word, reading, LearningIntent::Correction)
                .unwrap();
            type_code(&mut e, &code);
            let position = rank(&e, word);
            assert!(position.is_some_and(|r| r > 1), "{word}: rank {position:?}");
        }
        e.pin(word, reading, true).unwrap();
        assert_eq!(rank(&e, word), Some(1));
    }
}
