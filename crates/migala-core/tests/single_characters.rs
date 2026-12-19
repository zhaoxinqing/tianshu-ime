use migala_core::{
    dictionary::StaticDictionary, CandidateKind, FuzzyConfig, InputMode, MigalaEngine,
    QwertyScheme, ShuangpinSchemeLoader, UserDict,
};
use std::path::Path;

fn engine() -> MigalaEngine {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(path).unwrap() },
        UserDict::in_memory().unwrap(),
    )
}

fn type_code(e: &mut MigalaEngine, code: &str) {
    e.clear();
    for key in code.chars() {
        e.input_key_deferred(key).unwrap();
    }
}

fn select(e: &mut MigalaEngine, text: &str, py: &str, units: usize) -> usize {
    let index = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| {
            c.text == text
                && c.pinyin == py
                && serde_json::to_value(c).unwrap()["consumed_units"] == units
        })
        .unwrap_or_else(|| panic!("missing {text} {py}"));
    e.select_candidate_deferred(index).unwrap();
    let s = e.snapshot();
    assert_eq!(s.committed_text, Some(text));
    assert_eq!(s.deferred_reading, Some(py));
    assert!(s.preedit.is_empty());
    index + 1
}

#[test]
fn frequent_homophones_compounds_and_continuations() {
    let mut e = engine();
    for (mode, gong, yuan) in [
        (InputMode::T9Shuangpin, "41", "97"),
        (InputMode::T9Quanpin, "4664", "9826"),
        (InputMode::QwertyQuanpin, "gong", "yuan"),
        (InputMode::FourteenQuanpin, "GOBG", "TUAB"),
        (
            InputMode::QwertyShuangpin(QwertyScheme::try_from(3).unwrap()),
            "gs",
            "yr",
        ),
        (
            InputMode::QwertyShuangpin(QwertyScheme::try_from(13).unwrap()),
            "GA",
            "TE",
        ),
    ] {
        e.set_mode(mode);
        for ch in ["园", "圆", "院", "员"] {
            e.clear_context();
            type_code(&mut e, yuan);
            assert!(select(&mut e, ch, "yuan", yuan.len()) <= if ch == "园" { 5 } else { 20 });
        }
        e.clear_context();
        type_code(&mut e, &format!("{gong}{yuan}"));
        assert!(e
            .snapshot()
            .candidates
            .iter()
            .take(6)
            .any(|c| c.text == "公元"));
        assert!(select(&mut e, "公园", "gong yuan", gong.len() + yuan.len()) <= 12);
        e.clear_context();
        type_code(&mut e, gong);
        select(&mut e, "公", "gong", gong.len());
        assert!(e
            .predict_next(None, 10)
            .unwrap()
            .iter()
            .take(6)
            .any(|s| s == "园"));
        type_code(&mut e, yuan);
        assert!(select(&mut e, "园", "yuan", yuan.len()) <= 2);
    }
}

#[test]
fn exact_readings_and_deep_selections() {
    let mut e = engine();
    for (py, chars) in [
        ("wei", "偎巍猬"),
        ("li", "雳"),
        ("wu", "梧蜈鹉"),
        ("xi", "蟋"),
        ("yun", "耘酝"),
        ("fu", "咐"),
        ("ji", "缉"),
        ("xun", "汛"),
        ("xu", "酗"),
        ("xing", "行"),
        ("hang", "行"),
        ("heng", "行"),
        ("zhang", "长"),
        ("chang", "长"),
        ("ng", "嗯"),
        ("m", "呣呒"),
        ("hng", "哼"),
        ("biang", "𰻝"),
        ("fiao", "覅"),
    ] {
        let code: String = t9_code(py);
        for ch in chars.chars() {
            for lock in [false, true] {
                e.clear_context();
                type_code(&mut e, &code);
                if lock {
                    e.lock_syllable(0, py).unwrap();
                }
                let word = ch.to_string();
                let item = e
                    .snapshot()
                    .candidates
                    .iter()
                    .find(|c| c.kind == CandidateKind::Character && c.text == word)
                    .unwrap();
                if lock {
                    assert_eq!(item.pinyin, py);
                }
                let reading = item.pinyin.clone();
                if !lock && "梧嗯呣呒哼".contains(ch) {
                    let index = position(&e, &word, &reading, 2);
                    e.select_candidate_deferred(index).unwrap();
                    assert_eq!(e.snapshot().committed_text, Some(word.as_str()));
                    assert_eq!(e.snapshot().deferred_reading, None);
                } else {
                    select(&mut e, &word, &reading, 2);
                }
            }
        }
    }
    e.clear_context();
    type_code(&mut e, "98");
    let c = e.snapshot().candidates.last().unwrap().clone();
    assert!(c.text.chars().next().unwrap() as u32 > 65535);
    let packed = e.mobile_snapshot_json().unwrap();
    let full = serde_json::to_string(&e.snapshot()).unwrap();
    assert!(packed.len() * 3 < full.len());
    let index = position(&e, &c.text, &c.pinyin, 2);
    assert!(index > 2000);
    e.select_candidate_deferred(index).unwrap();
    assert_eq!(e.snapshot().committed_text, Some(c.text.as_str()));
    assert_eq!(e.snapshot().deferred_reading, None); // Both xu and yu on 98.
}

fn t9_code(py: &str) -> String {
    let [a, b] = ShuangpinSchemeLoader::builtin()
        .unwrap()
        .encode(migala_core::SyllableId::parse(py).unwrap())
        .digits();
    format!("{a}{b}")
}

#[test]
fn personal_states_precede_static_backoff() {
    let mut e = engine();
    e.set_mode(InputMode::QwertyQuanpin);
    e.set_context("公");
    e.pin("圆", "yuan", true).unwrap();
    e.block("园", "yuan", true).unwrap();
    type_code(&mut e, "yuan");
    assert_eq!(e.snapshot().candidates[0].text, "圆");
    assert!(!e
        .snapshot()
        .candidates
        .iter()
        .any(|c| c.text == "园" && c.pinyin == "yuan"));
    assert!(!e
        .predict_next(Some("公"), 10)
        .unwrap()
        .iter()
        .any(|text| text == "园"));
    e.block("园", "yuan", false).unwrap();
    e.block("公司", "gong si", true).unwrap();
    let excluded: Vec<String> =
        serde_json::from_str(&e.prediction_exclusions_json("公").unwrap()).unwrap();
    assert!(excluded.iter().any(|s| s == "司"));
    assert!(!e
        .predict_next(Some("公"), 10)
        .unwrap()
        .iter()
        .any(|s| s == "司"));
    e.block("公司", "gong si", false).unwrap();
    assert_eq!(e.prediction_exclusions_json("公").unwrap(), "[]");
    e.pin("圆", "yuan", false).unwrap();
    e.user_dict().learn("园", "yuan", 10).unwrap();
    type_code(&mut e, "yuan");
    assert!(e.snapshot().candidates[0].user_boosted);
    assert_eq!(select(&mut e, "园", "yuan", 4), 1);
    e.clear_context();
    e.user_dict().learn("𠀀", "yuan", 1).unwrap();
    type_code(&mut e, "yuan");
    select(&mut e, "𠀀", "yuan", 4);
}

fn position(e: &MigalaEngine, word: &str, reading: &str, units: usize) -> usize {
    e.snapshot()
        .candidates
        .iter()
        .position(|item| {
            item.text == word
                && item.pinyin == reading
                && !item.corrected
                && serde_json::to_value(item).unwrap()["consumed_units"] == units
        })
        .unwrap_or_else(|| panic!("{} missing {word} {reading}", e.snapshot().preedit))
}

fn double(mode: i32) -> InputMode {
    InputMode::QwertyShuangpin(QwertyScheme::try_from(mode).unwrap())
}

#[test]
fn partial_selection_keeps_the_unconsumed_suffix() {
    let mut e = engine();
    for (mode, prefix, first, reading, rest, last, final_py) in [
        (double(3), "bl", "𰻝", "biang", "mm", "面", "mian"),
        (double(3), "fn", "覅", "fiao", "wo", "我", "wo"),
        (double(13), "BL", "𰻝", "biang", "MM", "面", "mian"),
        (
            InputMode::QwertyQuanpin,
            "biang",
            "𰻝",
            "biang",
            "mian",
            "面",
            "mian",
        ),
        (InputMode::T9Shuangpin, "98", "汛", "xun", "74", "期", "qi"),
        (InputMode::T9Shuangpin, "98", "𮬛", "xu", "74", "期", "qi"),
    ] {
        e.set_mode(mode);
        for lock in [false, true] {
            e.clear_context();
            type_code(&mut e, prefix);
            if lock {
                e.lock_syllable(0, reading).unwrap();
            }
            for key in rest.chars() {
                e.input_key_deferred(key).unwrap();
                position(&e, first, reading, prefix.len());
            }
            e.backspace().unwrap();
            position(&e, first, reading, prefix.len());
            e.input_key_deferred(rest.chars().last().unwrap()).unwrap();
            let index = position(&e, first, reading, prefix.len());
            e.select_candidate_deferred(index).unwrap();
            assert_eq!(e.snapshot().committed_text, Some(first));
            assert_eq!(e.snapshot().preedit, rest);
            assert_eq!(e.snapshot().deferred_reading, None);
            let index = position(&e, last, final_py, rest.len());
            e.select_candidate_deferred(index).unwrap();
            assert_eq!(e.snapshot().committed_text, Some(last));
            assert_eq!(
                e.snapshot().completed_phrase.unwrap(),
                format!("{first}{last}")
            );
            let ambiguous = first == "𮬛" && !lock;
            assert_eq!(
                e.snapshot().deferred_reading,
                (!ambiguous)
                    .then(|| format!("{reading} {final_py}"))
                    .as_deref()
            );
        }
    }
}

#[test]
fn locked_groups_can_switch_in_both_directions() {
    let mut e = engine();
    e.set_mode(double(13));
    for (code, a, b) in [("BL", "niang", "biang"), ("GG", "geng", "hng")] {
        type_code(&mut e, code);
        let options = |e: &MigalaEngine| {
            e.snapshot()
                .pinyin_candidates
                .iter()
                .map(|c| c.spelling)
                .collect::<std::collections::BTreeSet<_>>()
        };
        let all = options(&e);
        for py in [a, b, a] {
            e.lock_syllable(0, py).unwrap();
            assert_eq!(options(&e), all);
            assert_eq!(e.snapshot().locks, [(0, py)]);
            assert!(e.snapshot().candidates.iter().all(|c| c.pinyin == py));
        }
    }
}

#[test]
fn precise_double_codes_and_ambiguous_learning() {
    let mut e = engine();
    for mode in 3..=8 {
        e.set_mode(double(mode));
        for (pair, a, first, b, second) in [
            ("呣呒唔", "om", "m", "wm", "mu"),
            ("嗯", "on", "n", "wn", "en"),
            ("嗯", "oc", "ng", "wc", "eng"),
            ("噷", "ov", "hm", "wv", "hen"),
            ("哼", "ox", "hng", "wx", "heng"),
            ("咯囖", "qo", "lo", "xo", "luo"),
        ] {
            for ch in pair.chars() {
                let word = ch.to_string();
                for (code, py) in [(a, first), (b, second)] {
                    type_code(&mut e, code);
                    select(&mut e, &word, py, 2);
                    e.block(&word, py, true).unwrap();
                    type_code(&mut e, code);
                    assert!(!e.snapshot().candidates.iter().any(|c| c.text == word));
                    e.block(&word, py, false).unwrap();
                }
            }
        }
    }
    e.set_mode(double(3));
    for (code, word) in [
        ("eg", "嗯"),
        ("egmm", "嗯面"),
        ("mu", "呒"),
        ("hg", "哼"),
        ("lo", "咯"),
    ] {
        type_code(&mut e, code);
        let index = e
            .snapshot()
            .candidates
            .iter()
            .position(|c| c.text == word)
            .unwrap();
        e.select_candidate_deferred(index).unwrap();
        assert_eq!(e.snapshot().committed_text, Some(word));
        assert_eq!(e.snapshot().deferred_reading, None);
    }
    e.block("嗯", "eng", true).unwrap();
    for code in ["eg", "egmm"] {
        type_code(&mut e, code);
        assert!(!e
            .snapshot()
            .candidates
            .iter()
            .any(|c| c.text.starts_with('嗯')));
    }
    type_code(&mut e, "oc");
    select(&mut e, "嗯", "ng", 2);
}

#[test]
fn context_uses_multiple_characters_and_excludes_long_blocked_tails() {
    let mut e = engine();
    e.set_mode(InputMode::QwertyQuanpin);
    for (context, py, ch, max) in [
        ("幼儿", "yuan", "园", 2),
        ("图书", "guan", "馆", 2),
        ("", "yuan", "愿", 6),
        ("", "yuan", "圆", 6),
        ("", "lu", "撸", 6),
        ("", "jue", "撅", 6),
    ] {
        e.set_context(context);
        type_code(&mut e, py);
        assert!(position(&e, ch, py, py.len()) < max);
    }
    e.block(
        "不好意思让您久等了",
        "bu hao yi si rang nin jiu deng le",
        true,
    )
    .unwrap();
    let excluded: Vec<String> =
        serde_json::from_str(&e.prediction_exclusions_json("不好意思").unwrap()).unwrap();
    assert!(excluded.iter().any(|s| s == "让您久等了"));
    assert!(!e
        .predict_next(Some("不好意思"), 10)
        .unwrap()
        .iter()
        .any(|s| s == "让您久等了"));
}

#[test]
fn unique_word_uses_its_own_reading_and_consumed_slots() {
    let mut e = engine();
    e.set_mode(double(3));
    for (code, text, reading) in [
        ("lghg", "冷哼", "leng heng"),
        ("hghg", "哼哼", "heng heng"),
        ("hgih", "哼唱", "heng chang"),
        ("bilo", "吡咯", "bi luo"),
    ] {
        type_code(&mut e, code);
        select(&mut e, text, reading, code.len());
        assert!(e.user_dict().get_state(text, reading).unwrap().is_none());
        type_code(&mut e, code);
        let index = position(&e, text, reading, code.len());
        e.select_candidate(index).unwrap();
        assert_eq!(
            e.user_dict()
                .get_state(text, reading)
                .unwrap()
                .unwrap()
                .frequency,
            1
        );
    }
    type_code(&mut e, "lghgmm");
    let index = position(&e, "冷哼", "leng heng", 4);
    e.select_candidate_deferred(index).unwrap();
    assert_eq!(e.snapshot().preedit, "mm");
    e.select_candidate_deferred(position(&e, "面", "mian", 2))
        .unwrap();
    assert_eq!(e.snapshot().deferred_reading, Some("leng heng mian"));
    // A user word is also valid lexical evidence. Two compatible readings
    // of that same word require a lock or a precise code.
    e.user_dict().learn("哼面", "hng mian", 8).unwrap();
    type_code(&mut e, "hgmm");
    select(&mut e, "哼面", "hng mian", 4);
    e.user_dict().learn("哼面", "heng mian", 5).unwrap();
    type_code(&mut e, "hgmm");
    let index = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == "哼面")
        .unwrap();
    e.select_candidate_deferred(index).unwrap();
    assert_eq!(e.snapshot().deferred_reading, None);
    type_code(&mut e, "hgmm");
    e.lock_syllable(0, "heng").unwrap();
    select(&mut e, "哼面", "heng mian", 4);
    type_code(&mut e, "oxmm");
    select(&mut e, "哼面", "hng mian", 4);
    e.user_dict().learn("冷哼", "leng hng", 1).unwrap();
    type_code(&mut e, "lghg");
    let index = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == "冷哼")
        .unwrap();
    e.select_candidate_deferred(index).unwrap();
    assert_eq!(e.snapshot().deferred_reading, None);
    type_code(&mut e, "lgwx");
    select(&mut e, "冷哼", "leng heng", 4);
}

#[test]
fn pinned_prefix_keeps_the_selected_reading_but_does_not_infer_intent() {
    let mut e = engine();
    for (mode, code, rest, ch, py, other) in [
        (double(3), "hg", "mm", "哼", "hng", "heng"),
        (double(3), "eg", "mm", "嗯", "ng", "eng"),
        (double(13), "GG", "MM", "哼", "hng", "heng"),
        (double(13), "EG", "MM", "嗯", "ng", "eng"),
        (InputMode::T9Shuangpin, "48", "74", "哼", "hng", "heng"),
        (InputMode::T9Shuangpin, "28", "74", "嗯", "ng", "eng"),
        (InputMode::T9Shuangpin, "98", "74", "𮬛", "xu", "yu"),
        (InputMode::T9Shuangpin, "98", "74", "汛", "xun", ""),
    ] {
        e.set_mode(mode);
        let keys = format!("{code}{rest}");
        e.pin(ch, py, true).unwrap();
        type_code(&mut e, code);
        assert_eq!(position(&e, ch, py, 2), 0);
        for locked in [false, true] {
            type_code(&mut e, &keys);
            if locked {
                e.lock_syllable(0, py).unwrap();
            }
            let index = position(&e, ch, py, 2);
            assert!(e.snapshot().candidates[index].pinned);
            assert_eq!(
                e.snapshot()
                    .candidates
                    .iter()
                    .filter(|c| c.text == ch)
                    .count(),
                1
            );
            assert!(e
                .snapshot()
                .candidates
                .iter()
                .take(index)
                .all(|c| c.kind != CandidateKind::Character));
            e.select_candidate_deferred(index).unwrap();
            assert_eq!(e.snapshot().preedit, rest);
            let (last, last_py) = if rest == "74" {
                ("期", "qi")
            } else {
                ("面", "mian")
            };
            e.select_candidate_deferred(position(&e, last, last_py, 2))
                .unwrap();
            let expected = (locked || other.is_empty()).then(|| format!("{py} {last_py}"));
            assert_eq!(e.snapshot().deferred_reading, expected.as_deref());
        }
        type_code(&mut e, &keys);
        e.block(ch, py, true).unwrap();
        assert!(!e.snapshot().candidates.iter().any(|c| c.text == ch));
        if !other.is_empty() {
            e.lock_syllable(0, other).unwrap();
            let index = position(&e, ch, other, 2);
            assert!(!e.snapshot().candidates[index].pinned);
        }
        e.block(ch, py, false).unwrap();
        e.pin(ch, py, false).unwrap();
        type_code(&mut e, &keys);
        assert!(e
            .snapshot()
            .candidates
            .iter()
            .any(|c| c.text == ch && !c.pinned));
    }
}

fn choose_reading(e: &mut MigalaEngine, code: &str, word: &str) -> Option<String> {
    type_code(e, code);
    let index = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == word)
        .unwrap_or_else(|| panic!("missing {word} for {code}"));
    e.select_candidate_deferred(index).unwrap();
    let snapshot = e.snapshot();
    assert_eq!(snapshot.committed_text, Some(word));
    assert!(snapshot.preedit.is_empty());
    snapshot.deferred_reading.map(str::to_owned)
}

#[test]
fn incomplete_slots_keep_earlier_and_final_ambiguity() {
    let mut e = engine();
    for (mode, code, word) in [
        (InputMode::FourteenQuanpin, "LEBGZUE", "冷血"),
        (InputMode::T9Quanpin, "925854264", "鸭绿江"),
        (InputMode::T9Shuangpin, "96578475", "心宽体胖"),
        (double(3), "hg", "哼"),
        (double(13), "GG", "哼"),
        (InputMode::T9Shuangpin, "48", "哼"),
    ] {
        e.set_mode(mode);
        for keys in [code, &code[..code.len() - 1]] {
            assert_eq!(choose_reading(&mut e, keys, word), None, "{keys}");
        }
    }
    e.set_mode(InputMode::FourteenQuanpin);
    for py in ["xue", "xie"] {
        type_code(&mut e, "LEBGZU");
        e.lock_syllable(4, py).unwrap();
        select(&mut e, "冷血", &format!("leng {py}"), 6);
    }
    e.set_mode(InputMode::QwertyQuanpin);
    assert_eq!(choose_reading(&mut e, "lengx", "冷血"), None);
    assert_eq!(
        choose_reading(&mut e, "lengxue", "冷血").as_deref(),
        Some("leng xue")
    );
    assert_eq!(
        choose_reading(&mut e, "niha", "你好").as_deref(),
        Some("ni hao")
    );
    assert_eq!(
        choose_reading(&mut e, "nh", "你好").as_deref(),
        Some("ni hao")
    );
    // The same letters admit two different internal cuts. A delimiter or
    // explicit lock narrows the graph to the specified reading.
    e.user_dict().learn("静安", "jin gan", 2).unwrap();
    assert_eq!(choose_reading(&mut e, "jingan", "静安"), None);
    assert_eq!(
        choose_reading(&mut e, "jing'an", "静安").as_deref(),
        Some("jing an")
    );
    assert_eq!(
        choose_reading(&mut e, "jin'gan", "静安").as_deref(),
        Some("jin gan")
    );
    type_code(&mut e, "jinganmian");
    let pos = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == "静安")
        .unwrap();
    e.select_candidate_deferred(pos).unwrap();
    assert_eq!(e.snapshot().preedit, "mian");
    e.select_candidate_deferred(position(&e, "面", "mian", 4))
        .unwrap();
    assert_eq!(e.snapshot().deferred_reading, None);
}

#[test]
fn only_unblocked_lexical_readings_count_even_with_personal_history() {
    let mut e = engine();
    for (mode, code, word, a, b) in [
        (double(13), "UABA", "刹那", "cha na", "sha na"),
        (InputMode::T9Shuangpin, "3238", "大夫", "dai fu", "da fu"),
        (double(3), "lghg", "冷哼", "leng hng", "leng heng"),
        (double(3), "hgmm", "哼面", "hng mian", "heng mian"),
    ] {
        e.set_mode(mode);
        e.user_dict().learn(word, a, 3).unwrap();
        e.user_dict().learn(word, b, 5).unwrap();
        e.pin(word, a, true).unwrap();
        assert_eq!(choose_reading(&mut e, code, word), None);
        if word == "冷哼" {
            assert_eq!(choose_reading(&mut e, "lgh", word), None);
            assert_eq!(choose_reading(&mut e, "lgox", word).as_deref(), Some(a));
        }
        for (blocked, available) in [(a, b), (b, a)] {
            let frequency = |e: &MigalaEngine, py: &str| {
                e.user_dict()
                    .get_state(word, py)
                    .unwrap()
                    .unwrap()
                    .frequency
            };
            let before = frequency(&e, available);
            let excluded = frequency(&e, blocked);
            e.block(word, blocked, true).unwrap();
            assert_eq!(
                choose_reading(&mut e, code, word).as_deref(),
                Some(available)
            );
            assert_eq!(frequency(&e, available), before);
            type_code(&mut e, code);
            let pos = position(&e, word, available, code.len());
            e.select_candidate(pos).unwrap();
            assert_eq!(frequency(&e, available), before + 1);
            assert_eq!(frequency(&e, blocked), excluded);
            e.block(word, blocked, false).unwrap();
            assert_eq!(choose_reading(&mut e, code, word), None);
        }
    }
    e.set_mode(double(3));
    e.user_dict().remove("冷哼", "leng hng").unwrap();
    assert_eq!(
        choose_reading(&mut e, "lgh", "冷哼").as_deref(),
        Some("leng heng")
    );
    e.pin("哼", "hng", true).unwrap();
    e.block("哼", "heng", true).unwrap();
    for code in ["h", "hg", "hgmm"] {
        type_code(&mut e, code);
        assert!(!e.snapshot().candidates.iter().any(|c| c.text == "哼"));
    }
    assert_eq!(choose_reading(&mut e, "ox", "哼").as_deref(), Some("hng"));
}

#[test]
fn fuzzy_single_characters_expand_the_consumed_spelling_only() {
    let mut e = engine();
    e.set_fuzzy(FuzzyConfig::Z_ZH).unwrap();
    for (mode, code, word, py) in [
        (InputMode::QwertyQuanpin, "qin", "亲", "qin"),
        (InputMode::QwertyQuanpin, "ba", "把", "ba"),
        (InputMode::QwertyQuanpin, "jin", "劲", "jin"),
        (InputMode::QwertyQuanpin, "lia", "俩", "lia"),
        (InputMode::FourteenQuanpin, "CGA", "差", "cha"),
        (InputMode::FourteenQuanpin, "LUA", "俩", "lia"),
        (InputMode::T9Quanpin, "242", "差", "cha"),
        (InputMode::T9Quanpin, "58", "路", "lu"),
    ] {
        e.set_mode(mode);
        assert_eq!(
            choose_reading(&mut e, code, word).as_deref(),
            Some(py),
            "{code}"
        );
    }
    e.set_mode(InputMode::QwertyQuanpin);
    // Both za and zha read 咋. 炸 here is a unique fuzzy match and 白 a completion.
    assert_eq!(choose_reading(&mut e, "za", "咋"), None);
    assert_eq!(choose_reading(&mut e, "za", "炸").as_deref(), Some("zha"));
    assert_eq!(choose_reading(&mut e, "ba", "白").as_deref(), Some("bai"));
    assert_eq!(choose_reading(&mut e, "qi", "亲"), None);
    type_code(&mut e, "gaun");
    let typo = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == "管" && c.corrected)
        .unwrap();
    e.select_candidate_deferred(typo).unwrap();
    assert_eq!(e.snapshot().deferred_reading, Some("guan"));

    e.set_fuzzy(FuzzyConfig::IN_ING | FuzzyConfig::Z_ZH)
        .unwrap();
    for (mode, code) in [
        (InputMode::QwertyQuanpin, "qin"),
        (InputMode::T9Quanpin, "746"),
        (InputMode::FourteenQuanpin, "QUB"),
        (InputMode::T9Shuangpin, "76"),
        (double(3), "qb"),
        (double(13), "QB"),
    ] {
        e.set_mode(mode);
        assert_eq!(choose_reading(&mut e, code, "亲"), None, "{code}");
        type_code(&mut e, code);
        e.lock_syllable(0, "qin").unwrap();
        select(&mut e, "亲", "qin", code.len());
    }
    e.set_mode(InputMode::QwertyQuanpin);
    assert_eq!(choose_reading(&mut e, "qing", "亲"), None);
    assert_eq!(choose_reading(&mut e, "qin", "清").as_deref(), Some("qing"));
    e.block("亲", "qing", true).unwrap();
    assert_eq!(choose_reading(&mut e, "qin", "亲").as_deref(), Some("qin"));
    e.block("亲", "qing", false).unwrap();
    assert_eq!(choose_reading(&mut e, "qin", "亲"), None);

    for (mask, expected) in [
        (FuzzyConfig::Z_ZH, Some("qin mian")),
        (FuzzyConfig::IN_ING, None),
    ] {
        e.set_fuzzy(mask).unwrap();
        type_code(&mut e, "qinmian");
        e.select_candidate_deferred(position(&e, "亲", "qin", 3))
            .unwrap();
        assert_eq!(e.snapshot().preedit, "mian");
        e.select_candidate_deferred(position(&e, "面", "mian", 4))
            .unwrap();
        assert_eq!(e.snapshot().deferred_reading, expected);
    }
}
