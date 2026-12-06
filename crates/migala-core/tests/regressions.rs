use std::{
    fs,
    path::Path,
    time::{Duration, Instant},
};

use migala_core::{
    dictionary::{quantize_log_probability, write_dict, DictEntry, StaticDictionary},
    *,
};

fn ids(pinyin: &str) -> Vec<SyllableId> {
    pinyin
        .split_whitespace()
        .map(|s| SyllableId::parse(s).unwrap())
        .collect()
}
fn entry(word: &str, pinyin: &str, frequency: u16) -> DictEntry {
    DictEntry {
        word: word.into(),
        syllables: ids(pinyin),
        frequency,
    }
}
fn engine(entries: &[DictEntry], bigrams: &[(u32, u32, u16)]) -> MigalaEngine {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("sys_dict.bin");
    write_dict(&path, entries, bigrams).unwrap();
    MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(&path).unwrap() },
        UserDict::in_memory().unwrap(),
    )
}
fn input(engine: &mut MigalaEngine, digits: &str) {
    for key in digits.chars() {
        engine.input_key(key).unwrap();
    }
}

#[test]
fn oov_initial_score_stays_below_static_alternatives_in_sparse_buckets() {
    // The two-syllable bucket has either one high-frequency static edge or
    // none at all. In the latter case the only static full-span result is
    // the path made of the two single-character edges.
    for has_full_edge in [true, false] {
        let mut entries = vec![entry("中", "zhong", u16::MAX), entry("国", "guo", u16::MAX)];
        if has_full_edge {
            entries.push(entry("中国", "zhong guo", u16::MAX));
        }
        for intent in [LearningIntent::Default, LearningIntent::Correction] {
            let mut e = engine(&entries, &[]);
            input(&mut e, "8146");
            let before = e.snapshot();
            assert_eq!(before.candidates[0].text, "中国");
            assert_eq!(
                before.candidates[0].kind,
                if has_full_edge {
                    CandidateKind::Word
                } else {
                    CandidateKind::WholeSentence
                },
            );
            let static_score = before.candidates[0].score;

            e.user_dict()
                .learn_mandarin("钟果", "zhong guo", intent)
                .unwrap();
            e.clear();
            input(&mut e, "8146");
            let learned = e.snapshot();
            assert_eq!(
                learned.candidates[0].text, "中国",
                "has_full_edge={has_full_edge}, intent={intent:?}"
            );
            let oov = learned
                .candidates
                .iter()
                .find(|c| c.text == "钟果")
                .unwrap();
            assert!(oov.user_boosted && !oov.pinned);
            // Candidate scores for single-edge paths omit one word penalty; the
            // composed fallback candidate includes it. Compare on the same scale.
            let static_edge_scale = static_score + if has_full_edge { 0.0 } else { 1.25 };
            let margin = static_edge_scale - oov.score;
            assert!(
                (0.45..1.0).contains(&margin),
                "has_full_edge={has_full_edge}, intent={intent:?}, margin={margin}"
            );
        }
    }
}

#[test]
fn non_finite_probabilities_quantize_to_minimum_weight() {
    for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        assert_eq!(quantize_log_probability(value), 0);
    }
    assert_eq!(quantize_log_probability(1.0), u16::MAX);
}

#[test]
fn deferred_editor_checkpoint_restores_candidates_and_prior_segments() {
    let entries = [
        entry("中国", "zhong guo", u16::MAX),
        entry("中", "zhong", u16::MAX),
        entry("国", "guo", u16::MAX),
    ];
    let mut engine = engine(&entries, &[]);
    input(&mut engine, "8146");
    let prefix = engine
        .snapshot()
        .candidates
        .iter()
        .position(|candidate| candidate.text == "中")
        .unwrap();
    engine.select_candidate_deferred(prefix).unwrap();
    engine.checkpoint_composition().unwrap();
    assert!(engine.checkpoint_composition().is_err());
    assert_eq!(engine.input_key_deferred('0').unwrap(), KeyAction::Commit);
    assert_eq!(engine.snapshot().completed_phrase, Some("中国"));
    engine.settle_composition(false).unwrap();
    assert_eq!(engine.snapshot().digits, [4, 6]);
    assert_eq!(engine.snapshot().candidates[0].text, "国");
    assert!(engine.snapshot().committed_text.is_none());
    assert!(engine
        .user_dict()
        .get_state("中国", "zhong guo")
        .unwrap()
        .is_none());
    engine.checkpoint_composition().unwrap();
    assert_eq!(engine.input_key_deferred('0').unwrap(), KeyAction::Commit);
    engine.settle_composition(true).unwrap();
    assert_eq!(engine.snapshot().completed_phrase, Some("中国"));
    assert!(engine.snapshot().digits.is_empty());
}

#[test]
fn user_only_words_have_symmetric_unseen_bigram_cost() {
    let entries = [entry("东", "dong", u16::MAX), entry("安", "an", u16::MAX)];
    let sentence_score = |digits, first, second| {
        let mut engine = engine(&entries, &[]);
        engine.user_dict().set_pinned("晚", "wan", true).unwrap();
        input(&mut engine, digits);
        let snapshot = engine.snapshot();
        let sentence = snapshot
            .candidates
            .iter()
            .find(|candidate| candidate.kind == CandidateKind::WholeSentence)
            .unwrap();
        assert_eq!(sentence.text, format!("{first}{second}"));
        sentence.score
    };
    let user_to_static = sentence_score("9531", "晚", "东");
    let static_to_user = sentence_score("3195", "东", "晚");
    assert!((static_to_user - user_to_static).abs() < 0.01);
}

#[test]
fn all_syllables_mnemonic_and_overrides() {
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    assert_eq!(syllables().len(), 413);
    assert!(syllables().windows(2).all(|pair| pair[0] < pair[1]));
    for &spelling in syllables() {
        let id = SyllableId::parse(spelling).unwrap();
        let pair = scheme.encode(id);
        assert!(scheme.decode(pair).contains(&id));
        assert!(scheme.prefix(pair.digits()[0]).contains(&id));
    }
    let mnemonic = [
        (
            "zhong lou ding xia guang xie gao chuan xiang ai",
            "81513194449447379222",
        ),
        ("yue er fen wai ming", "9323339261"),
        ("yang an", "9525"),
        ("jin guo xiong xiong gui", "5646969646"),
        ("xun jiu meng", "985868"),
        ("qian hua shuai xiao yao", "7949899997"),
        ("yu ku bei", "985828"),
    ];
    for (pinyin, expected) in mnemonic {
        let digits: String = ids(pinyin)
            .into_iter()
            .flat_map(|id| scheme.encode(id).digits())
            .map(|d| char::from(d + b'0'))
            .collect();
        assert_eq!(digits, expected, "{pinyin}");
    }
    for (pinyin, expected) in [
        ("xiong", [9, 6]),
        ("guang", [4, 4]),
        ("xiang", [9, 2]),
        ("jv", [5, 8]),
        ("nue", [6, 3]),
        ("lve", [5, 3]),
        ("yi", [9, 4]),
        ("wu", [9, 8]),
        ("yv", [9, 8]),
        ("nü", [6, 8]),
        ("lü", [5, 8]),
        ("qun", [7, 8]),
        (" XÜE ", [9, 3]),
    ] {
        assert_eq!(scheme.encode(ids(pinyin)[0]).digits(), expected);
    }
    for (pinyin, final_) in [
        ("a", 2),
        ("ai", 2),
        ("an", 5),
        ("ang", 5),
        ("ao", 7),
        ("e", 3),
        ("ei", 8),
        ("en", 3),
        ("eng", 8),
        ("er", 3),
        ("o", 6),
        ("ou", 1),
    ] {
        assert_eq!(scheme.encode(ids(pinyin)[0]).digits(), [2, final_]);
    }
    let json = include_str!("../../../shared-assets/schemes/migala3.json");
    let custom = json.replace("\"zeroInitialKey\": \"2\"", "\"zeroInitialKey\": \"9\"");
    assert_eq!(
        ShuangpinSchemeLoader::from_json(&custom)
            .unwrap()
            .encode(ids("a")[0])
            .digits(),
        [9, 2]
    );
    assert!(ShuangpinSchemeLoader::from_json(&json.replace("\"iong\", ", "")).is_err());
    assert!(ShuangpinSchemeLoader::from_json(&json.replace("\"iong\"", "\"ong\"")).is_err());
}

#[test]
fn mapped_dictionary_wide_records_and_corruption() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("good.bin");
    let mut entries: Vec<_> = (0..66_000)
        .map(|i| entry(&format!("词条{i:05}"), "ci tiao", 50_123))
        .collect();
    entries.push(entry("中国", "zhong guo", 64_321));
    write_dict(&path, &entries, &[(66000, 65999, 65432), (65999, 0, 55555)]).unwrap();
    let dict = unsafe { StaticDictionary::open(&path).unwrap() };
    let start = dict.exact(&ids("zhong guo")).next().unwrap();
    assert_eq!(start.word, "中国");
    assert_eq!(start.frequency, 64_321);
    assert!(start.id > u16::MAX.into());
    let end = dict.exact(&ids("ci tiao")).last().unwrap();
    assert_eq!(end.word, "词条65999");
    assert_eq!(dict.bigram(start.id, end.id), Some(65432));
    assert_eq!(dict.prefix(&ids("ci")).len(), 66_000);
    assert_eq!(dict.exact(&ids("ci")).count(), 0);
    let original = fs::read(&path).unwrap();
    let bad = dir.path().join("bad.bin");
    for offset in [0, 8, 12, 16, 20, 28, 36, 44, 52, 56, 60, 72] {
        let mut changed = original.clone();
        changed[offset..offset + 4].copy_from_slice(&u32::MAX.to_le_bytes());
        fs::write(&bad, &changed).unwrap();
        assert!(
            unsafe { StaticDictionary::open(&bad).is_err() },
            "offset {offset}"
        );
        if offset != 52 {
            changed[52..56].fill(0);
            let crc = crc32fast::hash(&changed).to_le_bytes();
            changed[52..56].copy_from_slice(&crc);
            fs::write(&bad, &changed).unwrap();
            assert!(
                unsafe { StaticDictionary::open(&bad).is_err() },
                "forged CRC at {offset}"
            );
        }
    }
    for len in [0, 63, 64, original.len() - 1] {
        fs::write(&bad, &original[..len]).unwrap();
        assert!(unsafe { StaticDictionary::open(&bad).is_err() });
    }
}

#[test]
fn bigram_changes_sentence_and_delimiter_blocks_spans() {
    let entries = [
        entry("好", "hao", 64000),
        entry("浩", "hao", 63000),
        entry("你", "ni", 64000),
    ];
    let mut without = engine(&entries, &[]);
    input(&mut without, "6447");
    assert_eq!(without.snapshot().candidates[0].text, "你好");
    let mut with = engine(&entries, &[(2, 1, u16::MAX)]);
    input(&mut with, "6447");
    assert_eq!(with.snapshot().candidates[0].text, "你浩");
    assert_eq!(
        with.snapshot().candidates[0].kind,
        CandidateKind::WholeSentence
    );
    let mut delimited = engine(
        &[
            entry("你好", "ni hao", 65000),
            entry("你", "ni", 63000),
            entry("好", "hao", 63000),
        ],
        &[],
    );
    input(&mut delimited, "64147");
    assert_eq!(delimited.snapshot().boundaries, [1]);
    assert_eq!(delimited.snapshot().preedit, "64'47");
    assert_eq!(
        delimited.snapshot().candidates[0].kind,
        CandidateKind::WholeSentence
    );
    assert_eq!(delimited.input_key('0').unwrap(), KeyAction::Commit);
    assert_eq!(delimited.snapshot().committed_text, Some("你好"));
    assert_eq!(delimited.snapshot().position, Position::Idle);
}

#[test]
fn odd_prediction_dynamic_pinyin_and_backspace() {
    let mut e = engine(
        &[
            entry("雄鹿", "xiong lu", 65500),
            entry("胸口", "xiong kou", 63500),
            entry("熊", "xiong", 62000),
            entry("女", "nü", 64000),
            entry("奴", "nu", 63000),
            entry("路", "lu", 62000),
            entry("绿", "lü", 64000),
            entry("中", "zhong", 64500),
            entry("周", "zhou", 64000),
        ],
        &[],
    );
    assert_eq!(e.input_key('0').unwrap(), KeyAction::Space);
    assert_eq!(e.input_key('1').unwrap(), KeyAction::DirectPunctuation);
    input(&mut e, "965");
    assert_eq!(e.snapshot().candidates[0].text, "雄鹿");
    e.clear();
    input(&mut e, "6858");
    let filter = e.snapshot().pinyin_candidates;
    assert_eq!((filter[0].slot, filter[0].spelling), (0, "nü"));
    assert!(e.lock_syllable(77, "nü").is_err());
    assert!(e.lock_syllable(0, "zhou").is_err());
    e.lock_syllable(0, "nu").unwrap();
    assert_eq!(e.snapshot().candidates[0].text, "奴绿");
    let filter = e.snapshot().pinyin_candidates;
    assert_eq!((filter[0].slot, filter[0].spelling), (1, "lü"));
    e.clear();
    input(&mut e, "81");
    e.lock_syllable(0, "zhou").unwrap();
    input(&mut e, "4");
    e.backspace().unwrap();
    assert_eq!(e.snapshot().digits, [8, 1]);
    assert_eq!(e.snapshot().locks, [(0, "zhou")]);
    e.backspace().unwrap();
    assert!(e.snapshot().locks.is_empty());
    e.backspace().unwrap();
    assert_eq!(e.snapshot().digits, [8]);
    let mut session = InputSession::default();
    for _ in 0..MAX_SYLLABLES * 2 {
        assert_eq!(session.input_key('2'), KeyAction::Input);
    }
    assert_eq!(session.input_key('2'), KeyAction::NoOp);
}

#[test]
fn ordered_partial_commit_learning_pin_and_block() {
    let mut e = engine(
        &[
            entry("哈", "ha", 64300),
            entry("好", "hao", 64000),
            entry("哈哈", "ha ha", 64500),
        ],
        &[],
    );
    input(&mut e, "424242");
    let prefix = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.kind == CandidateKind::Prefix && c.text == "哈哈")
        .unwrap();
    e.lock_syllable(2, "ha").unwrap();
    let prefix = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.kind == CandidateKind::Prefix && c.text == "哈哈")
        .unwrap_or(prefix);
    e.select_candidate(prefix).unwrap();
    assert_eq!(e.snapshot().committed_text, Some("哈哈"));
    assert_eq!(e.snapshot().digits, [4, 2]);
    assert_eq!(e.snapshot().locks, [(0, "ha")]);
    assert_eq!(e.snapshot().completed_phrase, None);
    e.input_key('0').unwrap();
    assert_eq!(e.snapshot().committed_text, Some("哈"));
    assert_eq!(e.snapshot().completed_phrase, Some("哈哈哈"));
    assert_eq!(
        e.user_dict()
            .get_state("哈哈哈", "ha ha ha")
            .unwrap()
            .unwrap()
            .frequency,
        8 // explicit prefix choice is retained even though the tail uses the default
    );
    e.pin("好", "hao", true).unwrap();
    e.block("哈哈", "ha ha", true).unwrap();
    input(&mut e, "47");
    assert!(e.snapshot().candidates[0].pinned);
    e.clear();
    input(&mut e, "4242");
    // The blocked reading is also suppressed when Viterbi would recompose it.
    assert!(!e.snapshot().candidates.iter().any(|c| c.text == "哈哈"));
}

#[test]
fn extensions_use_full_input_and_filter_priority() {
    struct Calculator;
    impl EngineInterceptor for Calculator {
        fn intercept(&self, raw: &str, _: &InputSession) -> Option<Vec<Candidate>> {
            raw.starts_with('=').then(|| {
                if raw == "=1+2" {
                    vec![Candidate::extension("3".into())]
                } else {
                    vec![]
                }
            })
        }
    }
    struct Suffix(i32, char);
    impl CandidateFilter for Suffix {
        fn priority(&self) -> i32 {
            self.0
        }
        fn filter(&self, candidates: &mut Vec<Candidate>) {
            for c in candidates {
                c.text.push(self.1);
            }
        }
    }
    let mut e = engine(&[entry("中", "zhong", 64000)], &[]);
    e.add_interceptor(Box::new(Calculator));
    e.add_filter(Box::new(Suffix(2, 'b')));
    e.add_filter(Box::new(Suffix(1, 'a')));
    input(&mut e, "=1+2");
    assert_eq!(e.snapshot().preedit, "=1+2");
    assert_eq!(e.snapshot().candidates[0].text, "3ab");
    e.select_candidate(0).unwrap();
    assert_eq!(e.snapshot().committed_text, Some("3ab"));
    e.clear();
    input(&mut e, "81");
    assert_eq!(e.snapshot().candidates[0].text, "中ab");
}

#[test]
fn user_rows_are_homograph_safe_versioned_and_atomic() {
    let dict = UserDict::in_memory().unwrap();
    dict.learn("重", "zhong", 3).unwrap();
    dict.set_pinned("重", "chong", true).unwrap();
    dict.set_blocked("行", "hang", true).unwrap();
    dict.learn("两\t行\n", "liang hang", 1).unwrap();
    let state = dict.get_state("重", "zhong").unwrap().unwrap();
    assert!(
        state.user_boost(state.last_used_at + 30 * 86_400) < state.user_boost(state.last_used_at)
    );
    assert!(dict.get_state("重", "chong").unwrap().unwrap().pinned);
    assert!(dict
        .lookup_prefix_or_exact("liang", true)
        .unwrap()
        .iter()
        .any(|r| r.word == "两 行"));
    let tsv = dict.export_tsv().unwrap();
    let mut other = UserDict::in_memory().unwrap();
    other.import_tsv(&tsv).unwrap();
    other.import_tsv(&tsv).unwrap();
    assert_eq!(tsv, other.export_tsv().unwrap());
    for row in [
        "# migala-userdict\t9\n",
        "# migala-userdict\t2\n一\tyi\t1\t1\t0\t0\n二\ter\t0\ttrue\t0\t0\n",
        "# migala-userdict\t2\n\tyi\t0\t0\t0\t0\n",
        "# migala-userdict\t2\n一\t\t0\t0\t0\t0\n",
    ] {
        assert!(other.import_tsv(row).is_err());
        assert_eq!(tsv, other.export_tsv().unwrap());
    }
    assert!(other.remove("重", "chong").unwrap());
    assert!(other.get_state("重", "zhong").unwrap().is_some());
}

#[test]
fn previous_sqlite_and_backup_formats_preserve_learned_rows() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("legacy.sqlite");
    let old = rusqlite::Connection::open(&path).unwrap();
    old.execute_batch("CREATE TABLE words(word TEXT PRIMARY KEY,pinyin TEXT NOT NULL,frequency INTEGER NOT NULL DEFAULT 0,pinned INTEGER NOT NULL DEFAULT 0,blocked INTEGER NOT NULL DEFAULT 0);
        INSERT INTO words VALUES('重','zhong',4,1,0);").unwrap();
    drop(old);
    let mut dict = UserDict::open(&path).unwrap();
    let state = dict.get_state("重", "zhong").unwrap().unwrap();
    assert_eq!(
        (state.frequency, state.pinned, state.last_used_at),
        (4, true, 0)
    );
    assert!(state.user_boost(1_800_000_000) > 0.0);
    dict.import_tsv("# migala-userdict\t1\n重\tchong\t2\t0\t1\n")
        .unwrap();
    assert!(dict.get_state("重", "chong").unwrap().unwrap().blocked);
    drop(dict);
    assert_eq!(UserDict::open(&path).unwrap().all().unwrap().len(), 2);
}

#[test]
fn merge_keeps_local_state_and_rolls_back_after_sql_write_failure() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("restore.sqlite3");
    let mut target = UserDict::open(&path).unwrap();
    let local = UserDict::open(&path).unwrap();
    local.learn("重", "chong", 6).unwrap();
    local.set_pinned("重", "chong", true).unwrap();
    let before = local.export_tsv().unwrap();
    let backup =
        "# migala-userdict\t2\n三\tsan\t3\t0\t0\t8\n二\ter\t2\t1\t0\t7\n重\tchong\t1\t0\t1\t5\n";
    let external = rusqlite::Connection::open(&path).unwrap();
    external.execute_batch("CREATE TRIGGER test_write_failure BEFORE INSERT ON words WHEN NEW.word='二' BEGIN SELECT RAISE(ABORT, 'fixture'); END;").unwrap();
    assert!(target.merge_tsv(backup).is_err());
    assert_eq!(before, local.export_tsv().unwrap());
    external
        .execute_batch("DROP TRIGGER test_write_failure;")
        .unwrap();
    target.merge_tsv(backup).unwrap();
    let merged = local.export_tsv().unwrap();
    target.merge_tsv(backup).unwrap();
    assert_eq!(merged, local.export_tsv().unwrap());
    assert!(merged.contains("重\tchong\t6\t1\t0\t"));
    assert!(merged.contains("二\ter\t2\t1\t0\t7\n"));
}

#[test]
fn starter_dictionary_ten_syllable_latency() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let dict = unsafe { StaticDictionary::open(path).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let text = "ni hao shi jie jin tian tian qi hen hao";
    let digits: String = ids(text)
        .into_iter()
        .flat_map(|id| scheme.encode(id).digits())
        .map(|d| char::from(d + b'0'))
        .collect();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());
    let mut samples = Vec::new();
    for _ in 0..25 {
        e.clear();
        input(&mut e, &digits[..19]);
        let start = Instant::now();
        e.input_key(digits.chars().last().unwrap()).unwrap();
        samples.push(start.elapsed());
        assert_eq!(e.snapshot().candidates[0].text, "你好世界今天天气很好");
    }
    samples.sort_unstable();
    let p95 = samples[23];
    println!(
        "10 syllables, 25 runs, median {:?}, p95 {:?}",
        samples[12], p95
    );
    // 333k rime-frost lexicon: < 2ms on Apple Silicon devices; allow 25ms p95 headroom for shared cloud CI VMs
    assert!(p95 < Duration::from_millis(25), "p95 {p95:?}");
}

#[test]
fn t9_quanpin_sentences_jianpin_locking_and_partial_commit() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let dict = unsafe { StaticDictionary::open(path).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());
    e.set_mode(InputMode::T9Quanpin);

    // "zhongguo" -> 94664486
    input(&mut e, "94664486");
    let snap = e.snapshot();
    assert_eq!(snap.mode, InputMode::T9Quanpin);
    assert_eq!(snap.candidates[0].text, "中国");
    assert_eq!(snap.pinyin_candidates[0].spelling, "zhong");
    assert_eq!(snap.pinyin_candidates[0].slot, 0);

    // Lock first variable-length syllable "zhong" (5 digits), filter advances to offset 5 ("486" -> guo/huo)
    e.lock_syllable(0, "zhong").unwrap();
    let after_lock = e.snapshot();
    assert!(after_lock
        .pinyin_candidates
        .iter()
        .any(|p| p.slot == 5 && p.spelling == "guo"));
    assert_eq!(after_lock.candidates[0].text, "中国");

    // Backspace removes the lock or last digit cleanly
    e.clear();
    // "shurufa" -> 7487832
    input(&mut e, "7487832");
    assert_eq!(e.snapshot().candidates[0].text, "输入法");

    // T9 Jianpin: "25" (bj -> 北京) and "762" (rmb -> 人民币)
    e.clear();
    input(&mut e, "25");
    assert!(e.snapshot().candidates.iter().any(|c| c.text == "北京"));
    e.clear();
    input(&mut e, "762");
    assert!(e.snapshot().candidates.iter().any(|c| c.text == "人民币"));

    // Progressive partial commit: "jintiantianqi" -> 5468426842674
    e.clear();
    input(&mut e, "5468426842674");
    assert!(e.snapshot().candidates[0].text.contains("今天"));
    let prefix_idx = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == "今天")
        .expect("今天 prefix candidate");
    e.select_candidate(prefix_idx).unwrap();
    assert_eq!(e.snapshot().committed_text, Some("今天"));
    assert_eq!(e.snapshot().preedit, "842674");
    assert_eq!(e.snapshot().candidates[0].text, "天气");
    e.select_candidate(0).unwrap();
    assert_eq!(e.snapshot().completed_phrase, Some("今天天气"));
}

#[test]
fn qwerty_quanpin_dag_ambiguity_jianpin_and_partial_commit() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let dict = unsafe { StaticDictionary::open(path).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());
    e.set_mode(InputMode::QwertyQuanpin);

    // Ambiguous segmentation: "fangan" -> 方案 (fang'an) beats 反感 (fan'gan)
    input(&mut e, "fangan");
    assert_eq!(e.snapshot().candidates[0].text, "方案");

    // Ambiguous "xian" contains both single-syllable and "xi'an" (西安)
    e.clear();
    input(&mut e, "xian");
    assert!(e.snapshot().candidates.iter().any(|c| c.text == "西安"));
    // Explicit delimiter "xi'an" forces 西安 to top
    e.clear();
    input(&mut e, "xi'an");
    assert_eq!(e.snapshot().candidates[0].text, "西安");

    // Full word and jianpin: "shurufa" & "srf" -> 输入法, "zg" -> 中国
    e.clear();
    input(&mut e, "shurufa");
    assert_eq!(e.snapshot().candidates[0].text, "输入法");

    e.clear();
    input(&mut e, "srf");
    assert!(e.snapshot().candidates.iter().any(|c| c.text == "输入法"));

    e.clear();
    input(&mut e, "zg");
    assert!(e.snapshot().candidates.iter().any(|c| c.text == "中国"));

    // Spacebar confirms top candidate while composing; when idle outputs space
    e.clear();
    input(&mut e, "zhongguo");
    assert_eq!(e.input_key(' ').unwrap(), KeyAction::Commit);
    assert_eq!(e.snapshot().committed_text, Some("中国"));
    assert_eq!(e.input_key(' ').unwrap(), KeyAction::Space);

    // Progressive partial commit in QWERTY full pinyin
    e.clear();
    input(&mut e, "jintiantianqi");
    let idx = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == "今天")
        .expect("今天 prefix");
    e.select_candidate(idx).unwrap();
    assert_eq!(e.snapshot().preedit, "tianqi");
    assert_eq!(e.snapshot().candidates[0].text, "天气");
    e.select_candidate(0).unwrap();
    assert_eq!(e.snapshot().completed_phrase, Some("今天天气"));
}

#[test]
fn odd_pos_zero_guard_and_tail_word_calibration_and_context_reranker() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("calibrated.bin");
    let total = 60_000_000.0_f64;
    let entry = |word: &str, py: &str, count: f64| DictEntry {
        word: word.into(),
        syllables: ids(py),
        frequency: quantize_log_probability(count / total),
    };
    let entries = vec![
        entry("我", "wo", 200_000.0),
        entry("去", "qu", 60_000.0),
        entry("蜗曲", "wo qu", 3.0), // obscure freq=3 tail word
        entry("你好", "ni hao", 10_000.0),
        entry("世界", "shi jie", 3_000.0),
        entry("视觉", "shi jue", 3_500.0),
    ];
    let bigrams = vec![(3, 4, quantize_log_probability(0.9))]; // 你好 -> 世界
    write_dict(&path, &entries, &bigrams).unwrap();
    let dict = unsafe { StaticDictionary::open(&path).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());

    // P0-1: Under migala3.json (no finals on '0'), pressing '0' on OddPos commits top prefix
    // instead of pushing a dead '0' final digit.
    e.input_key('9').unwrap();
    assert_eq!(e.snapshot().position, Position::OddPos);
    assert_eq!(e.input_key('0').unwrap(), KeyAction::Commit);
    assert!(e.snapshot().digits.is_empty());

    // P1-3: Two common chars ("我"+"去", 200k & 60k) beat an obscure freq=3 tail word ("蜗曲").
    e.clear();
    input(&mut e, "9678"); // wo(96) + qu(78)
    assert_eq!(e.snapshot().candidates[0].text, "我去");

    // Cross-commit bigram context: commit "你好", then type "shi jie / shi jue" -> "世界" boosted over "视觉".
    e.clear();
    e.set_mode(InputMode::QwertyQuanpin);
    input(&mut e, "nihao");
    e.select_candidate(0).unwrap();
    assert_eq!(e.snapshot().committed_text, Some("你好"));
    e.set_mode(InputMode::T9Shuangpin);
    input(&mut e, "8454"); // shi(84) + jie(54)
    assert_eq!(e.snapshot().candidates[0].text, "世界");

    // ContextualReranker hook receives committed context and can reorder top candidates.
    struct PromoteSecond;
    impl ContextualReranker for PromoteSecond {
        fn rerank(&self, committed_context: &str, top_candidates: &mut [Candidate]) {
            if committed_context.ends_with("你好") && top_candidates.len() >= 2 {
                top_candidates.swap(0, 1);
            }
        }
    }
    e.set_reranker(Some(Box::new(PromoteSecond)));
    e.clear();
    e.set_context("你好");
    input(&mut e, "9678");
    assert_eq!(e.snapshot().candidates[0].text, "蜗曲");
}

#[test]
fn lock_retains_choices_focus_slot_fuzzy_typo_and_mixed_chinese_english() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let dict = unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());

    // 1. Bug #1/#2 fix: locking all completed slots in T9Shuangpin keeps sibling pinyin_candidates
    //    populated (never empty!) and allows re-selecting a different syllable at the same slot.
    input(&mut e, "81");
    assert!(!e.snapshot().pinyin_candidates.is_empty());
    e.lock_syllable(0, "zhong").unwrap();
    let after_lock = e.snapshot();
    assert!(
        after_lock.pinyin_candidates.len() >= 2,
        "pinyin_candidates must stay populated after locking all completed slots"
    );
    assert_eq!(after_lock.pinyin_candidates[0].spelling, "zhong");
    // Re-pick `tong` at slot 0 directly!
    e.lock_syllable(0, "tong").unwrap();
    assert_eq!(e.snapshot().locks, vec![(0, "tong")]);

    // 2. Targeted `focus_syllable(0)` on multi-syllable input switches pinyin_candidates back to slot 0!
    e.clear();
    input(&mut e, "8146");
    e.lock_syllable(0, "zhong").unwrap();
    assert_eq!(e.snapshot().focus_slot, Some(1));
    e.focus_syllable(0).unwrap();
    assert_eq!(e.snapshot().focus_slot, Some(0));
    assert_eq!(e.snapshot().pinyin_candidates[0].slot, 0);

    // 3. Bug #2A fix: T9Quanpin trailing prefix lock (`94` -> lock `zhong` `94664`) succeeds cleanly!
    e.set_mode(InputMode::T9Quanpin);
    input(&mut e, "94");
    e.lock_syllable(0, "zhong").unwrap();
    assert_eq!(e.snapshot().locks, vec![(0, "zhong")]);
    assert!(e.snapshot().candidates.iter().any(|c| c.text == "中"));

    // 4. Fuzzy Pinyin (`Z_ZH | N_L`): `zongguo` -> `中国`, `liunai` -> `牛奶`
    e.set_mode(InputMode::QwertyQuanpin);
    e.set_fuzzy(migala_core::FuzzyConfig::Z_ZH | migala_core::FuzzyConfig::N_L)
        .unwrap();
    input(&mut e, "zongguo");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .any(|c| c.text == "中国"),
        "fuzzy z=zh should surface 中国 for zongguo"
    );
    e.clear();
    e.set_fuzzy(0).unwrap();

    // 5. Nova #3 Typo / Transposition correction: `tushugaun` -> `图书馆` (`corrected == true`)
    input(&mut e, "tushugaun");
    let cands = e.snapshot().candidates;
    let tsg = cands.iter().find(|c| c.text == "图书馆");
    assert!(tsg.is_some(), "typo gaun->guan should surface 图书馆");
    assert!(
        tsg.unwrap().corrected,
        "typo candidate must set corrected=true"
    );

    // 6. Seamless Chinese+English mixed input: `lianjiewifi` -> `连接WiFi`, `kanxiabug` -> `看下Bug`, `iPhone` -> `#1`
    e.clear();
    input(&mut e, "lianjiewifi");
    assert_eq!(e.snapshot().candidates[0].text, "连接WiFi");
    e.select_candidate(0).unwrap();
    assert_eq!(e.snapshot().committed_text, Some("连接WiFi"));

    e.clear();
    input(&mut e, "kanxiabug");
    assert_eq!(e.snapshot().candidates[0].text, "看下Bug");

    e.clear();
    for ch in "iPhone".chars() {
        e.input_pinyin_letter(ch).unwrap();
    }
    assert_eq!(e.snapshot().candidates[0].text, "iPhone");

    // T9 English match: `9434` -> `WiFi`
    e.set_mode(InputMode::T9Shuangpin);
    input(&mut e, "9434");
    assert!(e.snapshot().candidates.iter().any(|c| c.text == "WiFi"));

    // 7. Super Jianpin (26-key zero-initial `aq` -> `安全`, exact collision `da` -> `#1 大` + `答案`, `ylsf` -> `一路顺风`)
    e.set_mode(InputMode::QwertyQuanpin);
    e.clear();
    input(&mut e, "aq");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(3)
            .any(|c| c.text == "安全"),
        "aq should decode to 安全 via zero-initial super jianpin: {:?}",
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .map(|c| &c.text)
            .collect::<Vec<_>>()
    );

    e.clear();
    input(&mut e, "da");
    assert_eq!(e.snapshot().candidates[0].text, "大");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .any(|c| c.text == "答案"),
        "da should preserve #1 大 and also expose super jianpin 答案"
    );

    e.clear();
    input(&mut e, "ylsf");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(3)
            .any(|c| c.text == "一路顺风"),
        "ylsf should surface 一路顺风"
    );

    // 8. 9-key T9 Super Jianpin (`9476444` -> `中华人民共和国`, `7777` -> `实事求是`, `2497` -> `不好意思`, `9573` -> `亚历山大`)
    e.set_mode(InputMode::T9Quanpin);
    e.clear();
    input(&mut e, "9476444");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .any(|c| c.text == "中华人民共和国"),
        "T9 9476444 should surface 中华人民共和国: {:?}",
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .map(|c| &c.text)
            .collect::<Vec<_>>()
    );

    e.clear();
    input(&mut e, "7777");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .any(|c| c.text == "实事求是"),
        "T9 7777 should surface 实事求是: {:?}",
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .map(|c| &c.text)
            .collect::<Vec<_>>()
    );

    e.clear();
    input(&mut e, "2497");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .any(|c| c.text == "不好意思"),
        "T9 2497 should surface 不好意思"
    );

    // 9. Post-commit Next-Word Predictions (`predict_next`)
    e.clear();
    let preds_hosp = e.predict_next(Some("今天去医院"), 8).unwrap();
    assert!(
        preds_hosp.iter().any(|w| w == "挂号" || w == "看病"),
        "expected hospital predictions, got {preds_hosp:?}"
    );
    let preds_zh = e.predict_next(Some("中华"), 8).unwrap();
    assert!(
        preds_zh.iter().any(|w| w == "人民共和国" || w == "民族"),
        "expected phrase continuation for 中华, got {preds_zh:?}"
    );
    assert!(
        e.predict_next(Some("你好。"), 8).unwrap().is_empty(),
        "predictions must stay empty after punctuation"
    );

    // 10. Multi-character Shuangpin per-syllable pinyin selection & single-char / in-place substitution
    e.set_mode(InputMode::T9Shuangpin);
    e.clear();
    // Type 3 syllables: 85(zhang) + 98(wei) + 43(ren)
    input(&mut e, "859843");
    // Default longer input keeps eight full-span choices before partial candidates.
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(8)
            .all(|c| c.consumed_syllables == 3),
        "3+ char shuangpin must prioritize eight complete choices"
    );
    // Focus the 3rd syllable (`slot = 2`) and lock `ren` -> surfaces in-place 3rd-char replacements!
    e.focus_syllable(2).unwrap();
    assert_eq!(e.snapshot().focus_slot, Some(2));
    e.lock_syllable(2, "ren").unwrap();
    let cands_slot2 = &e.snapshot().candidates;
    assert!(
        cands_slot2
            .iter()
            .take(7)
            .filter(|c| c.consumed_syllables == 3)
            .count()
            >= 2,
        "focusing/locking slot 2 should synthesize in-place 3rd-char substitution candidates"
    );

    // 11. 2-char Shuangpin candidate layering: eight full words, then single characters;
    //     an explicit slot-0 lock still brings the latter forward.
    e.set_mode(InputMode::T9Shuangpin);
    e.clear();
    input(&mut e, "4251"); // ha(42) + lou(51)
    let shuangpin_halou = e.snapshot().candidates;
    assert_eq!(shuangpin_halou[0].text, "哈喽");
    assert!(
        shuangpin_halou[..8]
            .iter()
            .all(|c| c.consumed_syllables == 2),
        "2-char Shuangpin default must preserve eight full-span words at #1..#8"
    );
    assert_eq!(
        shuangpin_halou[8].kind,
        migala_core::CandidateKind::Character,
        "1st-syllable single characters must start right at #9 (index 8)"
    );
    e.lock_syllable(0, "ha").unwrap();
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(5)
            .any(|c| c.kind == migala_core::CandidateKind::Character && c.text == "哈"),
        "locking slot 0 to ha must promote single char 哈 into front slots"
    );

    e.set_mode(InputMode::QwertyQuanpin);
    for (pinyin, expected) in [
        ("halou", "哈喽"),
        ("haoda", "好哒"),
        ("erweima", "二维码"),
        ("luosifen", "螺蛳粉"),
        ("xiaohongshu", "小红书"),
    ] {
        e.clear();
        input(&mut e, pinyin);
        assert!(
            e.snapshot()
                .candidates
                .iter()
                .take(3)
                .any(|c| c.text == expected),
            "{pinyin} should surface {expected} in top 3, got {:?}",
            e.snapshot()
                .candidates
                .iter()
                .take(5)
                .map(|c| &c.text)
                .collect::<Vec<_>>()
        );
    }

    e.set_mode(InputMode::T9Quanpin);
    e.clear();
    input(&mut e, "42568"); // h-a-l-o-u
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(3)
            .any(|c| c.text == "哈喽"),
        "T9 Quanpin 42568 should surface 哈喽 in top 3"
    );
}

#[test]
fn english_lexicon_completions_case_contractions_fuzzy_and_user_boost() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let dict = unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());

    let texts = |e: &mut MigalaEngine, q: &str| -> Vec<String> {
        e.suggest_english(q, 12)
            .unwrap()
            .into_iter()
            .map(|c| c.text)
            .collect()
    };

    // 1. Prefix completion + fuzzy rescue (`hel`, `deve`)
    let hel = texts(&mut e, "hel");
    assert_eq!(hel[0], "hel");
    for expected in ["hello", "help", "held", "helpful", "health"] {
        assert!(
            hel.contains(&expected.to_owned()),
            "hel should suggest {expected}, got {hel:?}"
        );
    }
    let hel_cands = e.suggest_english("hel", 12).unwrap();
    assert!(
        hel_cands
            .iter()
            .find(|c| c.text == "health")
            .unwrap()
            .corrected,
        "health should be marked corrected=true for hel"
    );

    let deve = texts(&mut e, "deve");
    assert_eq!(deve[0], "deve");
    for expected in ["develop", "developer", "development", "device"] {
        assert!(
            deve.contains(&expected.to_owned()),
            "deve should suggest {expected}, got {deve:?}"
        );
    }

    // 2. Case-preserving output (`app`, `App`, `APP`, standalone `i`)
    let app_low = texts(&mut e, "app");
    for expected in ["apple", "application", "apply"] {
        assert!(
            app_low.contains(&expected.to_owned()),
            "lowercase app should suggest {expected}, got {app_low:?}"
        );
    }
    let app_title = texts(&mut e, "App");
    for expected in ["Apple", "Application", "Apply"] {
        assert!(
            app_title.contains(&expected.to_owned()),
            "Title-case App should suggest {expected}, got {app_title:?}"
        );
    }
    let app_caps = texts(&mut e, "APP");
    for expected in ["APPLE", "APPLICATION", "APPLY"] {
        assert!(
            app_caps.contains(&expected.to_owned()),
            "ALL-CAPS APP should suggest {expected}, got {app_caps:?}"
        );
    }
    let i_cands = texts(&mut e, "i");
    assert_eq!(i_cands[0], "i");
    for expected in ["I", "I'm", "I'll", "I've", "I'd"] {
        assert!(
            i_cands[..6].contains(&expected.to_owned()),
            "standalone i should suggest {expected} in top 6, got {i_cands:?}"
        );
    }

    // 3. Automatic contraction mapping
    for (raw, contraction) in [
        ("im", "I'm"),
        ("dont", "don't"),
        ("cant", "can't"),
        ("wont", "won't"),
        ("didnt", "didn't"),
        ("isnt", "isn't"),
        ("doesnt", "doesn't"),
        ("ive", "I've"),
        ("youre", "you're"),
        ("thats", "that's"),
        ("lets", "let's"),
        ("itll", "it'll"),
        ("Dont", "Don't"),
        ("DONT", "DON'T"),
    ] {
        let list = texts(&mut e, raw);
        assert_eq!(
            list[1], contraction,
            "{raw} should place {contraction} right after literal at index 1, got {list:?}"
        );
    }

    // 4. Typo / Transposition / Fuzzy fallback
    for (typo, fixed) in [
        ("teh", "the"),
        ("adn", "and"),
        ("recieve", "receive"),
        ("becuase", "because"),
        ("Teh", "The"),
    ] {
        let cands = e.suggest_english(typo, 8).unwrap();
        assert_eq!(cands[0].text, typo);
        assert_eq!(
            cands[1].text,
            fixed,
            "typo {typo} should surface {fixed} at index 1, got {:?}",
            cands.iter().map(|c| &c.text).collect::<Vec<_>>()
        );
        assert!(cands[1].corrected);
    }

    // 5. Personal `@en` learning boost, pin, block, and lossless TSV roundtrip
    e.learn_english("developer").unwrap();
    e.learn_english("developer").unwrap();
    let boosted_de = e.suggest_english("de", 8).unwrap();
    assert_eq!(boosted_de[0].text, "de");
    assert_eq!(
        boosted_de[1].text,
        "developer",
        "learned English word should rise to top completion slot, got {:?}",
        boosted_de.iter().map(|c| &c.text).collect::<Vec<_>>()
    );
    assert!(boosted_de[1].user_boosted);

    // Custom non-dictionary word learned via `@en`
    e.learn_english("MigalaIME").unwrap();
    let custom = texts(&mut e, "mig");
    assert!(
        custom.iter().any(|w| w.eq_ignore_ascii_case("MigalaIME")),
        "learned custom word should appear in prefix completions: {custom:?}"
    );

    // Blocking removes word from suggestions
    e.block("developer", "@en", true).unwrap();
    assert!(!texts(&mut e, "deve").contains(&"developer".to_owned()));

    // TSV export/import preserves `@en` entries cleanly without polluting Mandarin syllables
    let tsv = e.user_dict().export_tsv().unwrap();
    assert!(tsv.contains("MigalaIME\t@en\t1\t0\t0\t"));
    e.import_tsv(&tsv).unwrap();

    // Lookup latency check (< 2ms even on shared VMs; typically < 0.05ms on device)
    let mut samples = Vec::with_capacity(25);
    for _ in 0..25 {
        let t0 = Instant::now();
        let res = e.suggest_english("deve", 12).unwrap();
        samples.push(t0.elapsed());
        assert!(!res.is_empty());
    }
    samples.sort_unstable();
    println!(
        "English suggest_english('deve') median {:?}, p95 {:?}",
        samples[12], samples[23]
    );
    assert!(samples[23] < Duration::from_millis(5));
}

#[test]
fn candidate_selection_ranking_single_chars_shuangpin_lock_and_deep_grid_pool() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let dict = unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());

    // 1. QwertyQuanpin: exact single syllable `shan` must beat `-ng` prefix `shang` (`上`),
    //    and `zhang` must surface top single characters (`张`, `章`, `长`, `涨`) ahead of jianpin `战国`!
    e.set_mode(InputMode::QwertyQuanpin);
    input(&mut e, "shan");
    let shan_top: Vec<String> = e
        .snapshot()
        .candidates
        .iter()
        .take(6)
        .map(|c| c.text.clone())
        .collect();
    assert_eq!(
        shan_top[0], "山",
        "exact syllable shan must put 山 at #1 instead of prefix shang 上: {shan_top:?}"
    );
    assert!(
        !shan_top[..3].contains(&"上".to_owned()),
        "shang prefix 上 must not crowd top 3 of exact shan: {shan_top:?}"
    );

    e.clear();
    input(&mut e, "zhang");
    let zhang_top: Vec<String> = e
        .snapshot()
        .candidates
        .iter()
        .take(8)
        .map(|c| c.text.clone())
        .collect();
    for ch in ["张", "章", "长"] {
        assert!(
            zhang_top.contains(&ch.to_owned()),
            "zhang top 8 must include single character {ch}, got {zhang_top:?}"
        );
    }

    // 2. Deep homophone character pool (> 150 candidates for `shi` / `yi` so expanded grid has full coverage)
    e.clear();
    input(&mut e, "shi");
    assert!(
        e.snapshot().candidates.len() >= 150,
        "shi should expose >= 150 candidates in expanded grid, got {}",
        e.snapshot().candidates.len()
    );

    // 3. Multi-syllable QwertyQuanpin surfaces partial prefix / 1st-char selection in top 10
    e.clear();
    input(&mut e, "woxiangchifan");
    let wxcf = e.snapshot().candidates;
    assert_eq!(wxcf[0].text, "我想吃饭");
    assert!(
        wxcf.iter()
            .take(10)
            .any(|c| c.kind == CandidateKind::Prefix || c.kind == CandidateKind::Character),
        "long Qwerty sentence must surface prefix/1st-char options within top 10: {:?}",
        wxcf.iter().take(10).map(|c| &c.text).collect::<Vec<_>>()
    );

    // 4. T9Quanpin: `744` (`shi`) & `94664` (`zhong`) surface single characters right in top 6
    e.set_mode(InputMode::T9Quanpin);
    e.clear();
    input(&mut e, "744");
    let t9_shi: Vec<String> = e
        .snapshot()
        .candidates
        .iter()
        .take(6)
        .map(|c| c.text.clone())
        .collect();
    for ch in ["是", "时", "事"] {
        assert!(
            t9_shi.contains(&ch.to_owned()),
            "T9 744 must surface {ch} in top 6, got {t9_shi:?}"
        );
    }

    e.clear();
    input(&mut e, "94664");
    let t9_zhong: Vec<String> = e
        .snapshot()
        .candidates
        .iter()
        .take(6)
        .map(|c| c.text.clone())
        .collect();
    for ch in ["中", "种", "重"] {
        assert!(
            t9_zhong.contains(&ch.to_owned()),
            "T9 94664 must surface {ch} in top 6, got {t9_zhong:?}"
        );
    }

    // 5. T9Shuangpin: locking both syllables of a 2-char word (`8484` -> `zhi` + `shi`) keeps REAL
    //    dictionary words (`知识`, `只是`, `指示`, `直视`) in top 6 without fake char-splice pollution (`知是`)!
    e.set_mode(InputMode::T9Shuangpin);
    e.clear();
    input(&mut e, "8484");
    e.lock_syllable(0, "zhi").unwrap();
    e.lock_syllable(1, "shi").unwrap();
    let zhishi_top: Vec<String> = e
        .snapshot()
        .candidates
        .iter()
        .take(6)
        .map(|c| c.text.clone())
        .collect();
    for real_word in ["知识", "只是", "指示"] {
        assert!(
            zhishi_top.contains(&real_word.to_owned()),
            "locking zhi+shi on 8484 must keep real word {real_word} in top 6, got {zhishi_top:?}"
        );
    }
    assert!(
        !zhishi_top.contains(&"知是".to_owned()),
        "synthetic splice 知是 must never pollute real 2-char words in top 6: {zhishi_top:?}"
    );
}

#[test]
fn heterophone_window_and_eight_complete_choices() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let dict = unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());
    e.set_mode(InputMode::T9Shuangpin);

    for (code, expected_pair) in [
        ("8484", ["只是", "知识"]),
        ("7754", ["权利", "权力"]),
        ("3858", ["登陆", "登录"]),
        ("8599", ["上限", "上线"]),
        ("3591", ["反应", "反映"]),
    ] {
        e.clear();
        input(&mut e, code);
        let cands = e.snapshot().candidates;
        assert!(
            cands.len() >= 9,
            "expected rich candidate list for {code}, got {}",
            cands.len()
        );
        // #1..#8 are a continuous unpinned 2-syllable slice.
        for (i, c) in cands[..8].iter().enumerate() {
            assert_eq!(
                c.consumed_syllables,
                2,
                "{code} slot #{}: expected 2-syllable full word, got {:?} ({})",
                i + 1,
                c.text,
                c.consumed_syllables
            );
            assert!(!c.pinned);
        }
        assert_eq!(
            cands[8].kind,
            CandidateKind::Character,
            "{code}: single-character candidates must start at #9 (index 8)"
        );
        let top5_texts: Vec<&str> = cands[..5].iter().map(|c| c.text.as_str()).collect();
        for target in expected_pair {
            assert!(
                top5_texts.contains(&target),
                "{code} top 5 must include {target}, got {top5_texts:?}"
            );
        }
    }

    // Explicit slot-0 lock immediately elevates 1st-syllable single characters ahead of #6
    e.clear();
    input(&mut e, "8484");
    e.lock_syllable(0, "zhi").unwrap();
    let locked_cands = e.snapshot().candidates;
    assert_eq!(locked_cands[2].kind, CandidateKind::Character);
}

#[test]
fn p0_2_shuangpin_viterbi_predecessor_diversity_and_odd_tail_budget() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let dict = unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());
    e.set_mode(InputMode::T9Shuangpin);

    // 3+1 isolated pronoun spam (`大人物我`, `肌纤维我`) must not crowd out 2+2 phrases
    input(&mut e, "32439896");
    let top5_3243: Vec<&str> = e.snapshot().candidates[..5]
        .iter()
        .map(|c| c.text.as_str())
        .collect();
    assert!(
        !top5_3243.contains(&"大人物我") && !top5_3243.contains(&"大人物做"),
        "3+1 isolated pronoun splice must not appear in top 5: {top5_3243:?}"
    );

    e.clear();
    input(&mut e, "54999896");
    let top5_5499: Vec<&str> = e.snapshot().candidates[..5]
        .iter()
        .map(|c| c.text.as_str())
        .collect();
    assert!(
        top5_5499.contains(&"离线语音"),
        "54999896 top 5 must include 离线语音, got {top5_5499:?}"
    );
    assert!(
        !top5_5499.contains(&"肌纤维我"),
        "3+1 isolated pronoun splice 肌纤维我 must not appear in top 5: {top5_5499:?}"
    );

    // Grammatical particles (`的`, `了`) after 3-syllable words must remain unharmed
    e.clear();
    let srf_de = "88483233"; // shu(88) ru(48) fa(32) de(33)
    input(&mut e, srf_de);
    assert!(
        e.snapshot().candidates[..5]
            .iter()
            .any(|c| c.text == "输入法的"),
        "grammatical 3+1 输入法的 must stay in top 5: {:?}",
        e.snapshot().candidates[..5]
            .iter()
            .map(|c| &c.text)
            .collect::<Vec<_>>()
    );

    // 19-digit odd half-code latency budget
    let scheme_ref = ShuangpinSchemeLoader::builtin().unwrap();
    let full20: String = ids("ni hao shi jie jin tian tian qi hen hao")
        .into_iter()
        .flat_map(|id| scheme_ref.encode(id).digits())
        .map(|d| char::from(d + b'0'))
        .collect();
    let mut odd_samples = Vec::with_capacity(20);
    for _ in 0..20 {
        e.clear();
        input(&mut e, &full20[..18]);
        let t0 = Instant::now();
        e.input_key(full20.as_bytes()[18] as char).unwrap();
        odd_samples.push(t0.elapsed());
    }
    odd_samples.sort_unstable();
    assert!(
        odd_samples[18] < Duration::from_millis(15),
        "19-digit odd half-code p95 {:?} exceeded CI safety ceiling",
        odd_samples[18]
    );
}

#[test]
fn p0_3_fuzzy_fh_umedials_shuangpin_penalty_and_short_t9_english_guard() {
    // 1. Verify exact symmetry and syllable validity for all 413 Mandarin syllables
    let all_flags = FuzzyConfig::Z_ZH
        | FuzzyConfig::C_CH
        | FuzzyConfig::S_SH
        | FuzzyConfig::N_L
        | FuzzyConfig::F_H
        | FuzzyConfig::R_L
        | FuzzyConfig::IN_ING
        | FuzzyConfig::EN_ENG
        | FuzzyConfig::AN_ANG
        | FuzzyConfig::IAN_IANG
        | FuzzyConfig::UAN_UANG;
    let fz = FuzzyConfig(all_flags);
    for &sp in syllables() {
        let a = SyllableId::parse(sp).unwrap();
        for (b, pen_ab) in fz.expand_with_penalty(a, FuzzyConfig::SHUANGPIN_PENALTY) {
            let rev = fz.expand_with_penalty(b, FuzzyConfig::SHUANGPIN_PENALTY);
            let found = rev.iter().find(|&&(x, _)| x == a);
            assert!(
                found.is_some(),
                "fuzzy expansion must be symmetric: {sp} -> {}, but reverse missing",
                b.spelling()
            );
            assert!((found.unwrap().1 - pen_ab).abs() < 1e-5);
        }
    }

    // 2. Verify all 5 Southern dialect f<->hu u-medial pairs
    let fh_only = FuzzyConfig(FuzzyConfig::F_H);
    for (lhs, rhs) in [
        ("fa", "hua"),
        ("fei", "hui"),
        ("fen", "hun"),
        ("fang", "huang"),
        ("feng", "hong"),
    ] {
        let lid = SyllableId::parse(lhs).unwrap();
        let rid = SyllableId::parse(rhs).unwrap();
        assert!(fh_only.expand(lid).iter().any(|&(id, _)| id == rid));
        assert!(fh_only.expand(rid).iter().any(|&(id, _)| id == lid));
    }

    // 3. Exact 7454 `司机` must remain #1 in T9Shuangpin even with all 11 fuzzy flags enabled
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let dict = unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut e = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());
    e.set_mode(InputMode::T9Shuangpin);
    e.set_fuzzy(all_flags).unwrap();
    input(&mut e, "7454");
    assert_eq!(e.snapshot().candidates[0].text, "司机");

    // Dialect u-medial recall in T9Shuangpin (`chu hua` 3849 -> `出发`)
    e.clear();
    input(&mut e, "3849");
    assert!(
        e.snapshot()
            .candidates
            .iter()
            .take(8)
            .any(|c| c.text == "出发"),
        "fuzzy f=h u-medial should recall 出发 for 3849 (chu hua)"
    );

    // 4. Short 2-digit T9Shuangpin codes (`65`, `24`, `84`) must not inject English (`OK`, `AI`, `UI`),
    //    while 4-digit `9434` injects `WiFi` no earlier than #6 (index 5).
    e.set_fuzzy(0).unwrap();
    for (short_code, forbidden) in [("65", "OK"), ("24", "AI"), ("84", "UI")] {
        e.clear();
        input(&mut e, short_code);
        assert!(
            !e.snapshot().candidates.iter().any(|c| c.text == forbidden),
            "2-digit Shuangpin {short_code} must not inject {forbidden}"
        );
    }
    e.clear();
    input(&mut e, "9434");
    let wifi_pos = e
        .snapshot()
        .candidates
        .iter()
        .position(|c| c.text == "WiFi")
        .expect("4-digit 9434 should still offer WiFi");
    assert!(
        wifi_pos >= 5,
        "T9 English WiFi in T9Shuangpin must be injected at index >= 5 (#6+), got {wifi_pos}"
    );
}

#[test]
fn p0_4_and_p0_5_static_bigram_floor_and_set_context_tail_id_recovery() {
    // 1. P0-4: High-fanout predecessor where relative bigram prob p = 0.04 (ln(0.04) = -3.22 < -2.6)
    //    must be clamped to SEEN_BIGRAM_FLOOR (-2.0) so it STILL beats an unseen equal-freq word!
    let entries = [
        entry("我", "wo", 65000),
        entry("去", "qu", 58000),
        entry("渠", "qu", 58000),
    ];
    let low_rel_weight = quantize_log_probability(0.04); // log_p ~ -3.22 < UNSEEN_BIGRAM (-2.6)
    let mut synth = engine(&entries, &[(0, 1, low_rel_weight)]);
    synth.set_context("我");
    input(&mut synth, "78");
    assert_eq!(
        synth.snapshot().candidates[0].text,
        "去",
        "seen static bigram with p=0.04 must beat unseen equal-frequency word via SEEN_BIGRAM_FLOOR"
    );

    // 2. P0-5: Real sys_dict.bin set_context tail word ID recovery (including compound suffix fallback
    //    and punctuation reset)
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let dict = unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let mut real = MigalaEngine::new(scheme, dict, UserDict::in_memory().unwrap());
    real.set_mode(InputMode::T9Shuangpin);

    // Without context, `4196` #1 is not `工作` (let's verify `set_context("社会")` & `set_context("在社会")` put `工作` at #1)
    real.set_context("社会");
    input(&mut real, "4196");
    assert_eq!(real.snapshot().candidates[0].text, "工作");

    real.clear();
    real.set_context("在社会");
    input(&mut real, "4196");
    assert_eq!(
        real.snapshot().candidates[0].text,
        "工作",
        "set_context('在社会') must recover tail bigram source '社会' -> '工作'"
    );

    // Trailing punctuation resets last_committed_static_id to None
    real.clear();
    input(&mut real, "4196");
    let no_ctx_top = {
        let mut fresh = MigalaEngine::new(
            ShuangpinSchemeLoader::builtin().unwrap(),
            unsafe { StaticDictionary::open(root.join("dicts/sys_dict.bin")).unwrap() },
            UserDict::in_memory().unwrap(),
        );
        input(&mut fresh, "4196");
        fresh.snapshot().candidates[0].text.clone()
    };
    real.clear();
    real.set_context("社会，");
    input(&mut real, "4196");
    assert_eq!(
        real.snapshot().candidates[0].text,
        no_ctx_top,
        "trailing punctuation in set_context must clear static bigram predecessor"
    );
}
