use migala_core::{
    dictionary::StaticDictionary, syllables, InputMode, KeyAction, MigalaEngine, Position,
    QwertyScheme, ShuangpinSchemeLoader, SyllableId, UserDict, MAX_SYLLABLES,
};
use std::{collections::BTreeSet, path::Path};

fn scheme(mode: i32) -> QwertyScheme {
    QwertyScheme::try_from(mode).unwrap()
}

#[test]
fn independent_reference_codes_and_keycaps() {
    let words = "a ai an ang ao e ei en eng er o ou zhong chi shi nü lüe xue ming kuai liang guang jiu yun guo";
    for (mode, codes) in [
        (
            3,
            "aa ai an ah ao ee ei en eg er oo ou vs ii ui nv lt xt mk kk ll gl jq yy go",
        ),
        (
            4,
            "aa ai an ah ao ee ei en eg er oo ou vs ii ui nv lt xt my ky ld gd jq yp go",
        ),
        (
            5,
            "oa ol oj oh ok oe oz of og or oo ob vs ii ui ny lv xt m; ky ld gd jq yp go",
        ),
        (
            6,
            "oa ol oj oh ok oe oz of og or oo ob vs ii ui ny lt xt m; ky ld gd jq yp go",
        ),
        (
            7,
            "oa ol oj oh ok oe oq of og or oo ob as ei vi nv lm xm my kc lt gt jr yn go",
        ),
        (
            8,
            "aa as af ag ad ee ew er et eq oo op vy ui ii nv lx xx mq kx lh gh jn yz go",
        ),
    ] {
        let profile = scheme(mode);
        assert_eq!(
            words.split_whitespace().count(),
            codes.split_whitespace().count()
        );
        for (word, code) in words.split_whitespace().zip(codes.split_whitespace()) {
            assert_eq!(
                profile.decode(code),
                &[SyllableId::parse(word).unwrap()],
                "{mode} {code} {word}"
            );
        }
        let mut seen = BTreeSet::new();
        let grouped = scheme(mode + 10);
        assert_eq!(grouped.hints()[""].len(), 14);
        let group = |key: char| {
            "qw er ty ui op as df gh jk l; zx cv bn m"
                .split_whitespace()
                .find(|pair| pair.contains(key))
                .unwrap()
                .chars()
                .next()
                .unwrap()
                .to_ascii_uppercase()
        };
        let keys = &profile.hints()[""];
        assert_eq!(keys.contains_key(&';'), matches!(mode, 5 | 6));
        assert!(profile.decode(";").is_empty());
        for &first in keys.keys() {
            let prefix = first.to_string();
            let options = profile.decode(&prefix);
            for &last in keys.keys() {
                let code = format!("{prefix}{last}");
                assert_eq!(grouped.decode(&code), profile.decode(&code));
                for id in profile.decode(&code) {
                    for start in [first, group(first)] {
                        for end in [last, group(last)] {
                            assert!(grouped.decode(&format!("{start}{end}")).contains(id));
                            assert!(grouped.hints()[&start.to_string()].contains_key(&end));
                        }
                    }
                }
                let ids = profile.decode(&code);
                let hint = profile.hints().get(&prefix).and_then(|row| row.get(&last));
                assert_eq!(hint.is_some(), !ids.is_empty(), "{mode} {code}");
                if ids.len() > 1 {
                    assert_eq!(code, "lo");
                    assert_eq!(hint.unwrap(), "o/uo");
                }
                for id in ids {
                    assert!(options.contains(id));
                    seen.insert(id.spelling());
                }
            }
        }
        assert_eq!(seen.into_iter().collect::<Vec<_>>(), syllables());
        assert_eq!(profile.decode("lo").len(), 2);
        assert_eq!(
            profile.decode("ju"),
            profile.decode(if matches!(mode, 5 | 6) { "jy" } else { "jv" })
        );
    }
    assert!(scheme(5).decode("lt").is_empty());
    assert!(scheme(6).decode("lv").is_empty());
    assert_eq!(scheme(6).decode("ly")[0].spelling(), "lü");
    assert_eq!(scheme(5).decode("lv")[0].spelling(), "lüe");
    assert_eq!(scheme(8).decode("oq"), scheme(8).decode("eq"));
    assert!(QwertyScheme::try_from(9).is_err());
}

#[test]
fn production_dictionary_partial_selection_rollback_and_mode_switch() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(&path).unwrap() },
        UserDict::in_memory().unwrap(),
    );
    let select = |engine: &mut MigalaEngine, word: &str| {
        let index = engine
            .snapshot()
            .candidates
            .iter()
            .position(|item| item.text == word)
            .unwrap();
        engine.select_candidate_deferred(index).unwrap();
    };
    for (mode, code) in [
        (3, "vsgo"),
        (4, "vsgo"),
        (5, "vsgo"),
        (6, "vsgo"),
        (7, "asgo"),
        (8, "vygo"),
    ] {
        engine.set_mode(InputMode::QwertyShuangpin(scheme(mode)));
        assert_eq!(engine.input_pinyin_letter(';').unwrap(), KeyAction::NoOp);
        for key in code.chars() {
            assert_eq!(engine.input_pinyin_letter(key).unwrap(), KeyAction::Input);
        }
        assert_eq!(engine.snapshot().candidates[0].text, "中国");
        engine.backspace().unwrap();
        assert_eq!(engine.snapshot().position, Position::OddPos);
        assert_eq!(engine.snapshot().syllable_count, 2);
        assert!(!engine.snapshot().candidates.is_empty());
        engine.input_pinyin_letter('o').unwrap();
        engine.focus_syllable(1).unwrap();
        engine.lock_syllable(1, "guo").unwrap();
        engine.checkpoint_composition().unwrap();
        select(&mut engine, "中");
        assert_eq!(engine.snapshot().preedit, "go");
        assert_eq!(engine.snapshot().locks, [(0, "guo")]);
        engine.settle_composition(false).unwrap();
        assert_eq!(engine.snapshot().preedit, code);
        select(&mut engine, "中");
        select(&mut engine, "国");
        assert_eq!(engine.snapshot().committed_text, Some("国"));
        assert_eq!(engine.snapshot().completed_phrase, Some("中国"));
        assert_eq!(engine.snapshot().deferred_reading, Some("zhong guo"));
        assert_eq!(engine.snapshot().position, Position::Idle);
        engine.input_pinyin_letter('m').unwrap();
    }
    assert_eq!(
        scheme(13)
            .decode("BU")
            .iter()
            .map(|id| id.spelling())
            .collect::<BTreeSet<_>>(),
        BTreeSet::from(["bi", "bu", "ni", "nu"])
    );
    for (mode, code) in [
        (InputMode::QwertyShuangpin(scheme(13)), "BUGC"),
        (InputMode::QwertyShuangpin(scheme(14)), "BUGJ"),
        (InputMode::FourteenQuanpin, "BUGAO"),
        (InputMode::FourteenQuanpin, "niGAO"),
    ] {
        engine.clear();
        engine.set_mode(mode);
        for key in code.chars() {
            assert_eq!(engine.input_pinyin_letter(key).unwrap(), KeyAction::Input);
        }
        assert_eq!(engine.snapshot().preedit, code);
        assert!(engine
            .snapshot()
            .candidates
            .iter()
            .any(|item| item.text == "你好"));
        engine.lock_syllable(0, "ni").unwrap();
        assert!(engine.lock_syllable(0, "zhong").is_err());
        engine.focus_syllable(1).unwrap();
        engine
            .lock_syllable(
                if mode == InputMode::FourteenQuanpin {
                    2
                } else {
                    1
                },
                "hao",
            )
            .unwrap();
        select(&mut engine, "你好");
        assert_eq!(engine.snapshot().committed_text, Some("你好"));
    }
    engine.set_mode(InputMode::QwertyShuangpin(scheme(5)));
    for key in "m;'tm".chars() {
        engine.input_pinyin_letter(key).unwrap();
    }
    assert_eq!(engine.snapshot().preedit, "m;'tm");
    for expected in ["m;'t", "m;'", "m;", "m", ""] {
        engine.backspace().unwrap();
        assert_eq!(engine.snapshot().preedit, expected);
    }
    engine.set_mode(InputMode::QwertyQuanpin);
    engine.input_pinyin_letter('m').unwrap();
    engine.set_mode(InputMode::T9Shuangpin);
    assert_eq!(engine.snapshot().position, Position::Idle);
    let mut session = migala_core::InputSession::default();
    session.set_mode(InputMode::QwertyShuangpin(scheme(3)));
    for key in "ni".repeat(MAX_SYLLABLES).chars() {
        assert_eq!(session.input_key(key), KeyAction::Input);
    }
    assert_eq!(session.input_key('n'), KeyAction::NoOp);
}
