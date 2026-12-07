mod context;
mod frequency;

use std::{
    collections::BTreeMap,
    env, fs,
    path::{Path, PathBuf},
    time::Instant,
};

use migala_core::{
    dictionary::StaticDictionary, FuzzyConfig, InputMode, MigalaEngine, ShuangpinScheme,
    ShuangpinSchemeLoader, SyllableId, UserDict,
};
use serde::Serialize;

const ALL_FUZZY_FLAGS: u32 = FuzzyConfig::Z_ZH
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

const DIMENSIONS: [&str; 5] = [
    "daily_chat",
    "office_tech",
    "homophone_collision",
    "zero_initial_umlaut",
    "long_phrase_anti_noise",
];

#[derive(Clone, Debug)]
struct EvalCase {
    dimension: String,
    context: String,
    expected: String,
    syllables: Vec<SyllableId>,
}

#[derive(Clone, Copy, Debug)]
struct ModeSpec {
    id: &'static str,
    label: &'static str,
    mode: InputMode,
    fuzzy_flags: u32,
}

const MODES: [ModeSpec; 4] = [
    ModeSpec {
        id: "t9_shuangpin",
        label: "T9Shuangpin (Fuzzy Off)",
        mode: InputMode::T9Shuangpin,
        fuzzy_flags: 0,
    },
    ModeSpec {
        id: "t9_shuangpin_fuzzy_all",
        label: "T9Shuangpin (Fuzzy All)",
        mode: InputMode::T9Shuangpin,
        fuzzy_flags: ALL_FUZZY_FLAGS,
    },
    ModeSpec {
        id: "t9_quanpin",
        label: "T9Quanpin",
        mode: InputMode::T9Quanpin,
        fuzzy_flags: 0,
    },
    ModeSpec {
        id: "qwerty_quanpin",
        label: "QwertyQuanpin",
        mode: InputMode::QwertyQuanpin,
        fuzzy_flags: 0,
    },
];

#[derive(Default, Clone, Serialize)]
struct BucketStats {
    total: usize,
    top1: usize,
    top3: usize,
    top5: usize,
    top8: usize,
    one_shot: usize,
    multi_syl_total: usize,
    multi_syl_one_shot: usize,
    p50_us: f64,
    p95_us: f64,
    p99_us: f64,
}

impl BucketStats {
    fn finalize(&mut self, samples_us: &mut [f64]) {
        self.p50_us = percentile(samples_us, 0.50);
        self.p95_us = percentile(samples_us, 0.95);
        self.p99_us = percentile(samples_us, 0.99);
    }

    fn pct(numer: usize, denom: usize) -> f64 {
        if denom == 0 {
            0.0
        } else {
            (numer as f64) * 100.0 / (denom as f64)
        }
    }
}

#[derive(Serialize)]
struct LatencyStats {
    label: String,
    samples: usize,
    p50_us: f64,
    p95_us: f64,
    p99_us: f64,
}

#[derive(Serialize)]
struct DialectFuzzySummary {
    total: usize,
    top1: usize,
    top3: usize,
    top5: usize,
}

#[derive(Serialize)]
struct ModeReport {
    id: String,
    label: String,
    overall: BucketStats,
    by_dimension: BTreeMap<String, BucketStats>,
}

#[derive(Serialize)]
struct BenchmarkReport {
    high_frequency: Vec<frequency::FrequencyReport>,
    corpus_size: usize,
    modes: Vec<ModeReport>,
    dialect_fuzzy_t9_shuangpin: DialectFuzzySummary,
    stress_latency: Vec<LatencyStats>,
}

fn char_to_t9(ch: char) -> char {
    match ch.to_ascii_lowercase() {
        'a' | 'b' | 'c' => '2',
        'd' | 'e' | 'f' => '3',
        'g' | 'h' | 'i' => '4',
        'j' | 'k' | 'l' => '5',
        'm' | 'n' | 'o' => '6',
        'p' | 'q' | 'r' | 's' => '7',
        't' | 'u' | 'v' | 'ü' => '8',
        'w' | 'x' | 'y' | 'z' => '9',
        other => panic!("unexpected pinyin character {other:?}"),
    }
}

fn encode_keys(case: &EvalCase, mode: InputMode, scheme: &ShuangpinScheme) -> String {
    match mode {
        InputMode::T9Shuangpin => case
            .syllables
            .iter()
            .flat_map(|&id| scheme.encode(id).digits())
            .map(|d| char::from(b'0' + d))
            .collect(),
        InputMode::T9Quanpin => case
            .syllables
            .iter()
            .flat_map(|&id| id.spelling().chars())
            .map(char_to_t9)
            .collect(),
        InputMode::QwertyQuanpin => case
            .syllables
            .iter()
            .map(|&id| id.spelling().replace('ü', "v"))
            .collect(),
    }
}

fn percentile(samples: &mut [f64], p: f64) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    samples.sort_unstable_by(f64::total_cmp);
    let idx = (((samples.len() - 1) as f64) * p).round() as usize;
    samples[idx.min(samples.len() - 1)]
}

fn load_corpus(path: &Path) -> Vec<EvalCase> {
    let raw = fs::read_to_string(path)
        .unwrap_or_else(|e| panic!("failed to read corpus {}: {e}", path.display()));
    let mut out = Vec::new();
    for (line_no, line) in raw.lines().enumerate() {
        if line.trim().is_empty() || line.starts_with('#') {
            continue;
        }
        let cols: Vec<&str> = line.split('\t').collect();
        assert_eq!(
            cols.len(),
            4,
            "{}:{}: expected 4 tab-separated columns, got {}",
            path.display(),
            line_no + 1,
            cols.len()
        );
        let dimension = cols[0].trim().to_owned();
        assert!(
            DIMENSIONS.contains(&dimension.as_str()),
            "{}:{}: unknown dimension {dimension:?}",
            path.display(),
            line_no + 1
        );
        let context = cols[1].trim().to_owned();
        let expected = cols[2].trim().to_owned();
        let syllables: Vec<SyllableId> = cols[3]
            .split_whitespace()
            .map(|s| {
                SyllableId::parse(s).unwrap_or_else(|| {
                    panic!(
                        "{}:{}: invalid syllable {s:?} for {expected:?}",
                        path.display(),
                        line_no + 1
                    )
                })
            })
            .collect();
        assert_eq!(
            expected.chars().count(),
            syllables.len(),
            "{}:{}: char/syllable length mismatch for {expected:?}",
            path.display(),
            line_no + 1
        );
        out.push(EvalCase {
            dimension,
            context,
            expected,
            syllables,
        });
    }
    out
}

fn run_mode(
    spec: ModeSpec,
    cases: &[EvalCase],
    dict_path: &Path,
    scheme: &ShuangpinScheme,
    repeats: usize,
) -> ModeReport {
    let dict = unsafe { StaticDictionary::open(dict_path).expect("open sys_dict.bin") };
    let scheme_local = ShuangpinSchemeLoader::builtin().expect("builtin scheme");
    let mut engine = MigalaEngine::new(
        scheme_local,
        dict,
        UserDict::in_memory().expect("in-memory user dict"),
    );
    engine.set_mode(spec.mode);
    engine
        .set_fuzzy(spec.fuzzy_flags)
        .expect("set fuzzy config");

    // Exercise the production opt-in in the legacy sentence regression too.
    engine
        .set_code_bucket_mode(migala_core::code_bucket::CodeBucketMode::PriorAndPrevious)
        .unwrap();

    // Warmup decode cache / pages
    for case in cases.iter().take(20) {
        engine.clear();
        engine.clear_context();
        if !case.context.is_empty() {
            engine.set_context(&case.context);
        }
        for ch in encode_keys(case, spec.mode, scheme).chars() {
            engine.input_key_deferred(ch).expect("warmup key");
        }
    }

    let mut baseline = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(dict_path).unwrap() },
        UserDict::in_memory().unwrap(),
    );
    baseline.set_mode(spec.mode);
    baseline.set_fuzzy(spec.fuzzy_flags).unwrap();
    let mut overall = BucketStats::default();
    let mut overall_latencies = Vec::with_capacity(cases.len());
    let mut by_dim: BTreeMap<String, BucketStats> = DIMENSIONS
        .iter()
        .map(|&d| (d.to_owned(), BucketStats::default()))
        .collect();
    let mut dim_latencies: BTreeMap<String, Vec<f64>> = DIMENSIONS
        .iter()
        .map(|&d| (d.to_owned(), Vec::new()))
        .collect();

    let commit_key = match spec.mode {
        InputMode::T9Shuangpin | InputMode::T9Quanpin => '0',
        InputMode::QwertyQuanpin => ' ',
    };

    for case in cases {
        let keys = encode_keys(case, spec.mode, scheme);
        let chars: Vec<char> = keys.chars().collect();
        assert!(!chars.is_empty());

        let mut trial_us = Vec::with_capacity(repeats);
        let mut rank: Option<usize> = None;
        let mut one_shot_hit = false;

        for r in 0..repeats {
            engine.clear();
            engine.clear_context();
            if !case.context.is_empty() {
                engine.set_context(&case.context);
            }
            for &ch in &chars[..chars.len() - 1] {
                engine.input_key_deferred(ch).expect("prefix key");
            }
            let t0 = Instant::now();
            engine
                .input_key_deferred(*chars.last().unwrap())
                .expect("last key");
            let us = (t0.elapsed().as_nanos() as f64) / 1000.0;
            trial_us.push(us);

            if r == 0 {
                let snap = engine.snapshot();
                rank = snap.candidates.iter().position(|c| c.text == case.expected);
                baseline.clear();
                baseline.set_context(&case.context);
                for &ch in &chars {
                    baseline.input_key_deferred(ch).unwrap();
                }
                let old = baseline.snapshot();
                let old_rank = old.candidates.iter().position(|c| c.text == case.expected);
                for limit in [1, 3, 5, 8] {
                    assert!(
                        !old_rank.is_some_and(|i| i < limit) || rank.is_some_and(|i| i < limit),
                        "sentence regression ({}) at Top-{limit}: {:?}",
                        spec.id,
                        case.expected
                    );
                }
                baseline
                    .input_key_deferred(commit_key)
                    .expect("baseline commit key");
                let old_commit = baseline.snapshot().committed_text == Some(case.expected.as_str());
                engine.input_key_deferred(commit_key).expect("commit key");
                one_shot_hit = engine.snapshot().committed_text == Some(case.expected.as_str());
                assert!(
                    !old_commit || one_shot_hit,
                    "one-shot regression ({}): {:?}",
                    spec.id,
                    case.expected
                );
            }
        }

        trial_us.sort_unstable_by(f64::total_cmp);
        let median_us = trial_us[trial_us.len() / 2];

        for bucket in [
            &mut overall,
            by_dim.get_mut(&case.dimension).expect("known dimension"),
        ] {
            bucket.total += 1;
            if rank == Some(0) {
                bucket.top1 += 1;
            }
            if rank.is_some_and(|idx| idx < 3) {
                bucket.top3 += 1;
            }
            if rank.is_some_and(|idx| idx < 5) {
                bucket.top5 += 1;
            }
            if rank.is_some_and(|idx| idx < 8) {
                bucket.top8 += 1;
            }
            if one_shot_hit {
                bucket.one_shot += 1;
            }
            if case.syllables.len() >= 3 {
                bucket.multi_syl_total += 1;
                if one_shot_hit {
                    bucket.multi_syl_one_shot += 1;
                }
            }
        }
        overall_latencies.push(median_us);
        dim_latencies
            .get_mut(&case.dimension)
            .unwrap()
            .push(median_us);
    }

    overall.finalize(&mut overall_latencies);
    for (dim, bucket) in &mut by_dim {
        bucket.finalize(dim_latencies.get_mut(dim).unwrap());
    }

    ModeReport {
        id: spec.id.to_owned(),
        label: spec.label.to_owned(),
        overall,
        by_dimension: by_dim,
    }
}

/// Evaluate dialect fuzzy recall when user types the non-standard variant in T9Shuangpin
/// (covering z↔zh, c↔ch, s↔sh, n↔l, r↔l, f↔h including u-medial fa↔hua/fei↔hui/fen↔hun/fang↔huang/feng↔hong,
/// and nasal finals in↔ing, en↔eng, an↔ang, ian↔iang, uan↔uang).
fn run_dialect_fuzzy_suite(dict_path: &Path, scheme: &ShuangpinScheme) -> DialectFuzzySummary {
    let cases: &[(&str, &str)] = &[
        // f <-> h (including u-medials P0-3!)
        ("出发", "chu hua"),
        ("说话", "shuo fa"),
        ("飞机", "hui ji"),
        ("开会", "kai fei"),
        ("分开", "hun kai"),
        ("结婚", "jie fen"),
        ("方法", "huang hua"),
        ("黄色", "fang se"),
        ("丰富", "hong hu"),
        ("红色", "feng se"),
        ("福建", "hu jian"),
        ("湖南", "fu nan"),
        // z/c/s <-> zh/ch/sh
        ("中国", "zong guo"),
        ("自己", "zhi ji"),
        ("吃饭", "ci fan"),
        ("测试", "che si"),
        ("输入法", "su ru fa"),
        ("司机", "shi ji"),
        // n <-> l & r <-> l
        ("牛奶", "liu lai"),
        ("旅游", "nü you"),
        ("如果", "lu guo"),
        ("热烈", "le lie"),
        // Nasal finals
        ("人民", "ren ming"),
        ("安静", "ang jin"),
        ("认真", "ren zheng"),
        ("朋友", "pen you"),
        ("善良", "shang lian"),
        ("专业", "zhuang ye"),
    ];

    let dict = unsafe { StaticDictionary::open(dict_path).expect("open sys_dict.bin") };
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        dict,
        UserDict::in_memory().unwrap(),
    );
    engine.set_mode(InputMode::T9Shuangpin);
    engine.set_fuzzy(ALL_FUZZY_FLAGS).unwrap();

    let mut summary = DialectFuzzySummary {
        total: cases.len(),
        top1: 0,
        top3: 0,
        top5: 0,
    };

    for &(expected, typed_py) in cases {
        engine.clear();
        let digits: String = typed_py
            .split_whitespace()
            .map(|s| SyllableId::parse(s).unwrap_or_else(|| panic!("invalid fuzzy py {s}")))
            .flat_map(|id| scheme.encode(id).digits())
            .map(|d| char::from(b'0' + d))
            .collect();
        for ch in digits.chars() {
            engine.input_key_deferred(ch).unwrap();
        }
        let rank = engine
            .snapshot()
            .candidates
            .iter()
            .position(|c| c.text == expected);
        if rank == Some(0) {
            summary.top1 += 1;
        }
        if rank.is_some_and(|r| r < 3) {
            summary.top3 += 1;
        }
        if rank.is_some_and(|r| r < 5) {
            summary.top5 += 1;
        }
    }
    summary
}

/// Measure 10-syllable (20-digit) and odd-half-code (19-digit) latency under T9Shuangpin
/// (both Fuzzy Off and Fuzzy All) to verify P0-2 p95 < 1.2 ms budget.
fn run_stress_latency(dict_path: &Path, scheme: &ShuangpinScheme) -> Vec<LatencyStats> {
    let ten_syllable_sentences = [
        "ni hao shi jie jin tian tian qi hen hao",
        "wo men jin tian xia wu yi qi kai hui",
        "ren gong zhi neng ji shu kuai su fa zhan",
        "ma fan bang wo kan xia zhe ge wen ti",
        "xia ban yi hou wo men yi qi chi fan",
        "bao hu yin si he shu ju an quan ba",
        "zhong lou ding xia guang xie gao chuan xiang ai",
        "zuo tian wan shang xia le yi chang da yu",
        "qing wen fu jin na li you di tie zhan",
        "zhu ni sheng ri kuai le wan shi ru yi",
    ];

    let mut stats = Vec::new();
    for (fuzzy_label, flags) in [("Fuzzy Off", 0u32), ("Fuzzy All", ALL_FUZZY_FLAGS)] {
        let dict = unsafe { StaticDictionary::open(dict_path).expect("open sys_dict.bin") };
        let mut engine = MigalaEngine::new(
            ShuangpinSchemeLoader::builtin().unwrap(),
            dict,
            UserDict::in_memory().unwrap(),
        );
        engine.set_mode(InputMode::T9Shuangpin);
        engine.set_fuzzy(flags).unwrap();

        let encoded: Vec<String> = ten_syllable_sentences
            .iter()
            .map(|py| {
                py.split_whitespace()
                    .map(|s| SyllableId::parse(s).unwrap())
                    .flat_map(|id| scheme.encode(id).digits())
                    .map(|d| char::from(b'0' + d))
                    .collect()
            })
            .collect();

        // Warmup
        for code in &encoded {
            engine.clear();
            for ch in code.chars() {
                engine.input_key_deferred(ch).unwrap();
            }
        }

        let mut odd19_samples = Vec::with_capacity(encoded.len() * 15);
        let mut even20_samples = Vec::with_capacity(encoded.len() * 15);

        for _ in 0..15 {
            for code in &encoded {
                let chars: Vec<char> = code.chars().collect();
                assert_eq!(chars.len(), 20);
                engine.clear();
                for &ch in &chars[..18] {
                    engine.input_key_deferred(ch).unwrap();
                }
                let t_odd = Instant::now();
                engine.input_key_deferred(chars[18]).unwrap();
                odd19_samples.push((t_odd.elapsed().as_nanos() as f64) / 1000.0);

                let t_even = Instant::now();
                engine.input_key_deferred(chars[19]).unwrap();
                even20_samples.push((t_even.elapsed().as_nanos() as f64) / 1000.0);
            }
        }

        stats.push(LatencyStats {
            label: format!("19-digit Odd Half-Code ({fuzzy_label})"),
            samples: odd19_samples.len(),
            p50_us: percentile(&mut odd19_samples, 0.50),
            p95_us: percentile(&mut odd19_samples, 0.95),
            p99_us: percentile(&mut odd19_samples, 0.99),
        });
        stats.push(LatencyStats {
            label: format!("20-digit 10-Syllable ({fuzzy_label})"),
            samples: even20_samples.len(),
            p50_us: percentile(&mut even20_samples, 0.50),
            p95_us: percentile(&mut even20_samples, 0.95),
            p99_us: percentile(&mut even20_samples, 0.99),
        });
    }
    stats
}

fn print_diagnostic_spot_checks(dict_path: &Path) {
    let dict = unsafe { StaticDictionary::open(dict_path).expect("open sys_dict.bin") };
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        dict,
        UserDict::in_memory().unwrap(),
    );
    engine.set_mode(InputMode::T9Shuangpin);

    println!("\n=== Diagnostic Spot Checks (T9Shuangpin) ===");
    for (code, label) in [
        ("8484", "知识/只是"),
        ("7754", "权力/权利"),
        ("3858", "登录/登陆"),
        ("8599", "上线/上限"),
        ("3591", "反映/反应"),
        ("2498", "必需/必须"),
        ("94254654", "下班回家"),
        ("32439896", "发个微信"),
        ("95254768", "晚安好梦"),
        ("54999896", "离线语音"),
        ("43286232", "喝杯奶茶"),
        ("65", "short-code 65 (no OK<=#5)"),
        ("24", "short-code 24 (no AI<=#5)"),
        ("84", "short-code 84 (no UI<=#5)"),
    ] {
        engine.clear();
        engine.clear_context();
        engine.set_fuzzy(0).unwrap();
        for ch in code.chars() {
            engine.input_key_deferred(ch).unwrap();
        }
        let top6: Vec<String> = engine
            .snapshot()
            .candidates
            .iter()
            .take(6)
            .enumerate()
            .map(|(i, c)| format!("#{}:{}({})", i + 1, c.text, c.consumed_syllables))
            .collect();
        println!("  {code:<10} [{label:<24}] -> {}", top6.join(", "));
    }

    engine.clear();
    engine.set_fuzzy(ALL_FUZZY_FLAGS).unwrap();
    for ch in "7454".chars() {
        engine.input_key_deferred(ch).unwrap();
    }
    let fuzzy_7454: Vec<String> = engine
        .snapshot()
        .candidates
        .iter()
        .take(5)
        .enumerate()
        .map(|(i, c)| format!("#{}:{}", i + 1, c.text))
        .collect();
    println!(
        "  7454       [司机 (Fuzzy All-On)     ] -> {}",
        fuzzy_7454.join(", ")
    );

    engine.set_fuzzy(0).unwrap();
    for (ctx, code, target) in [
        ("我", "78", "我 -> 去"),
        ("我", "5689", "我 -> 今天"),
        ("社会", "4196", "社会 -> 工作"),
        ("人民", "3229", "人民 -> 代表"),
        ("自然", "9895", "自然 -> 语言"),
    ] {
        engine.clear();
        engine.set_context(ctx);
        for ch in code.chars() {
            engine.input_key_deferred(ch).unwrap();
        }
        let top5: Vec<String> = engine
            .snapshot()
            .candidates
            .iter()
            .take(5)
            .enumerate()
            .map(|(i, c)| format!("#{}:{}", i + 1, c.text))
            .collect();
        println!("  ctx+code   [{target:<24}] -> {}", top5.join(", "));
    }
}

fn default_paths() -> (PathBuf, PathBuf) {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let corpus = manifest_dir.join("data/corpus.tsv");
    let dict = manifest_dir.join("../../shared-assets/dicts/sys_dict.bin");
    (corpus, dict)
}

fn main() {
    let (mut corpus_path, mut dict_path) = default_paths();
    let mut frequency_path = Path::new(env!("CARGO_MANIFEST_DIR")).join("data/wordfreq-zh.tsv");
    let mut frequency_only = false;
    let mut context_only = false;
    let mut code_bucket_out = None;
    let mut legacy_android = false;
    let mut ranks_out = None;
    let mut json_out: Option<PathBuf> = None;
    let mut repeats: usize = 3;

    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--frequency" => {
                frequency_path = args.next().expect("missing path after --frequency").into()
            }
            "--frequency-only" => frequency_only = true,
            "--context" => context_only = true,
            "--generate-code-bucket" => {
                code_bucket_out = Some(PathBuf::from(
                    args.next().expect("missing table output path"),
                ));
            }
            "--legacy-android" => legacy_android = true,
            "--frequency-ranks" => {
                ranks_out = Some(PathBuf::from(
                    args.next().expect("missing path after --frequency-ranks"),
                ))
            }
            "--corpus" => {
                corpus_path = PathBuf::from(args.next().expect("missing path after --corpus"));
            }
            "--dict" => {
                dict_path = PathBuf::from(args.next().expect("missing path after --dict"));
            }
            "--json" => {
                json_out = Some(PathBuf::from(
                    args.next().expect("missing path after --json"),
                ));
            }
            "--repeats" => {
                repeats = args
                    .next()
                    .expect("missing count after --repeats")
                    .parse()
                    .expect("invalid --repeats");
            }
            "--help" | "-h" => {
                println!(
                    "Usage: accuracy-bench [--frequency PATH] [--frequency-only | --context | --generate-code-bucket OUT.bin] [--legacy-android] [--frequency-ranks OUT.tsv] [--corpus PATH] [--dict PATH] [--repeats N] [--json OUT.json]"
                );
                return;
            }
            other => panic!("unknown argument: {other}"),
        }
    }

    assert!(
        !(context_only && frequency_only),
        "choose --context or --frequency-only"
    );
    if let Some(output) = code_bucket_out {
        assert!(
            !frequency_only && !context_only,
            "generator and evaluator must run separately"
        );
        context::generate(&dict_path, &output);
        return;
    }
    if context_only {
        let report = context::run(&dict_path);
        if let Some(path) = json_out {
            write_json(&path, &report);
        }
        return;
    }

    let high_frequency = frequency::run(
        &frequency_path,
        &dict_path,
        ranks_out.as_deref(),
        legacy_android,
    );
    if frequency_path == Path::new(env!("CARGO_MANIFEST_DIR")).join("data/wordfreq-zh.tsv")
        && dict_path == default_paths().1
    {
        frequency::assert_cold_gate(&high_frequency);
    }
    if frequency_only {
        if let Some(path) = json_out {
            write_json(&path, &high_frequency);
        }
        return;
    }
    let cases = load_corpus(&corpus_path);
    let scheme = ShuangpinSchemeLoader::builtin().expect("load migala3 scheme");

    println!(
        "\n=== Secondary: sentence regression and latency ({} sentences across {} dimensions, repeats={}) ===",
        cases.len(),
        DIMENSIONS.len(),
        repeats
    );

    let mut mode_reports = Vec::with_capacity(MODES.len());
    for spec in MODES {
        let report = run_mode(spec, &cases, &dict_path, &scheme, repeats.max(1));
        println!("\n=== {} ===", report.label);
        println!(
            "{:<24} {:>5} {:>8} {:>8} {:>8} {:>8} {:>10} {:>10} {:>9} {:>9} {:>9}",
            "Dimension",
            "N",
            "Top-1",
            "Top-3",
            "Top-5",
            "Top-8",
            "OneShot",
            "Sent(3+)",
            "p50(us)",
            "p95(us)",
            "p99(us)"
        );
        println!("{}", "-".repeat(118));
        for &dim in &DIMENSIONS {
            let b = &report.by_dimension[dim];
            println!(
                "{:<24} {:>5} {:>7.2}% {:>7.2}% {:>7.2}% {:>7.2}% {:>9.2}% {:>9.2}% {:>9.1} {:>9.1} {:>9.1}",
                dim,
                b.total,
                BucketStats::pct(b.top1, b.total),
                BucketStats::pct(b.top3, b.total),
                BucketStats::pct(b.top5, b.total),
                BucketStats::pct(b.top8, b.total),
                BucketStats::pct(b.one_shot, b.total),
                BucketStats::pct(b.multi_syl_one_shot, b.multi_syl_total),
                b.p50_us,
                b.p95_us,
                b.p99_us,
            );
        }
        println!("{}", "-".repeat(118));
        let o = &report.overall;
        println!(
            "{:<24} {:>5} {:>7.2}% {:>7.2}% {:>7.2}% {:>7.2}% {:>9.2}% {:>9.2}% {:>9.1} {:>9.1} {:>9.1}",
            "OVERALL",
            o.total,
            BucketStats::pct(o.top1, o.total),
            BucketStats::pct(o.top3, o.total),
            BucketStats::pct(o.top5, o.total),
            BucketStats::pct(o.top8, o.total),
            BucketStats::pct(o.one_shot, o.total),
            BucketStats::pct(o.multi_syl_one_shot, o.multi_syl_total),
            o.p50_us,
            o.p95_us,
            o.p99_us,
        );
        mode_reports.push(report);
    }

    let fuzzy_summary = run_dialect_fuzzy_suite(&dict_path, &scheme);
    println!(
        "\n=== Dialect Fuzzy Recall Suite (T9Shuangpin, N={}) ===",
        fuzzy_summary.total
    );
    println!(
        "  Top-1: {:.2}% ({}/{})  Top-3: {:.2}% ({}/{})  Top-5: {:.2}% ({}/{})",
        BucketStats::pct(fuzzy_summary.top1, fuzzy_summary.total),
        fuzzy_summary.top1,
        fuzzy_summary.total,
        BucketStats::pct(fuzzy_summary.top3, fuzzy_summary.total),
        fuzzy_summary.top3,
        fuzzy_summary.total,
        BucketStats::pct(fuzzy_summary.top5, fuzzy_summary.total),
        fuzzy_summary.top5,
        fuzzy_summary.total,
    );

    let stress = run_stress_latency(&dict_path, &scheme);
    println!("\n=== Long-Input & Odd-Half-Code Latency Suite (T9Shuangpin) ===");
    for s in &stress {
        println!(
            "  {:<38} (n={:>3}) -> p50={:>7.1} us, p95={:>7.1} us, p99={:>7.1} us",
            s.label, s.samples, s.p50_us, s.p95_us, s.p99_us
        );
    }

    print_diagnostic_spot_checks(&dict_path);

    let full_report = BenchmarkReport {
        high_frequency,
        corpus_size: cases.len(),
        modes: mode_reports,
        dialect_fuzzy_t9_shuangpin: fuzzy_summary,
        stress_latency: stress,
    };

    if let Some(out_path) = json_out {
        write_json(&out_path, &full_report);
    }
}

fn write_json(path: &Path, report: &impl Serialize) {
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).expect("create json output parent dir");
    }
    let serialized = serde_json::to_string_pretty(report).expect("serialize JSON");
    fs::write(path, serialized).expect("write JSON report");
    println!("\nSaved JSON benchmark report to {}", path.display());
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn corpus_covers_five_dimensions_zero_initials_and_umlauts() {
        let (corpus_path, _) = default_paths();
        let cases = load_corpus(&corpus_path);
        assert!(
            cases.len() >= 500,
            "expected at least 500 evaluation sentences, got {}",
            cases.len()
        );
        for dim in DIMENSIONS {
            let count = cases.iter().filter(|c| c.dimension == dim).count();
            assert!(
                count >= 80,
                "dimension {dim} should have rich coverage, got {count}"
            );
        }
        let zero_umlaut_syls: HashSet<&str> = cases
            .iter()
            .filter(|c| c.dimension == "zero_initial_umlaut")
            .flat_map(|c| c.syllables.iter().map(|id| id.spelling()))
            .collect();
        for z in [
            "a", "ai", "an", "ang", "ao", "e", "ei", "en", "eng", "er", "o", "ou",
        ] {
            assert!(zero_umlaut_syls.contains(z), "missing zero-initial {z}");
        }
        for u in [
            "nü", "lü", "nüe", "lüe", "ju", "qu", "xu", "yu", "jue", "que", "xue", "yue",
        ] {
            assert!(zero_umlaut_syls.contains(u), "missing umlaut syllable {u}");
        }
    }
}
