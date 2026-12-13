use migala_core::{
    dictionary::StaticDictionary, Candidate, ContextualReranker, InputMode, MigalaEngine, NeuralLm,
    ShuangpinSchemeLoader, UserDict,
};
use std::path::Path;
use std::time::Instant;

fn make_cand(text: &str, score: f32) -> Candidate {
    let mut c = Candidate::extension(text.into());
    c.score = score;
    c.consumed_syllables = text.chars().count();
    c
}

fn write_synthetic_mglm(dir: &Path, corrupt_crc: bool) {
    let vocab_size: u32 = 8;
    let n_ctx: u32 = 16;
    let n_embd: u32 = 16;
    let n_head: u32 = 4;
    let n_layer: u32 = 1;
    let n_inner: u32 = 32;
    let cls_id: u32 = 0;
    let unk_id: u32 = 1;
    let ln_eps: f32 = 1e-5;

    let vocab = "[CLS]\n[UNK]\n今\n天\n挂\n号\n刮\n豪\n";
    std::fs::write(dir.join("vocab.txt"), vocab).unwrap();

    let mut payload = Vec::<u8>::new();
    let push_f32s = |buf: &mut Vec<u8>, vals: &[f32]| {
        for &v in vals {
            buf.extend_from_slice(&v.to_le_bytes());
        }
    };
    let push_i8s = |buf: &mut Vec<u8>, vals: &[i8]| {
        for &v in vals {
            buf.push(v as u8);
        }
    };

    // wte scales + i8 weights
    push_f32s(&mut payload, &vec![0.05f32; vocab_size as usize]);
    let mut wte = vec![0i8; (vocab_size * n_embd) as usize];
    for r in 0..vocab_size as usize {
        for c in 0..n_embd as usize {
            wte[r * n_embd as usize + c] = (((r * 7 + c * 3) % 21) as i8) - 10;
        }
    }
    push_i8s(&mut payload, &wte);

    // wpe f32
    push_f32s(&mut payload, &vec![0.01f32; (n_ctx * n_embd) as usize]);

    // 1 transformer block
    for _ in 0..n_layer {
        // ln_1 w, b
        push_f32s(&mut payload, &vec![1.0f32; n_embd as usize]);
        push_f32s(&mut payload, &vec![0.0f32; n_embd as usize]);
        // c_attn: [3*n_embd, n_embd]
        push_f32s(&mut payload, &vec![0.0f32; (3 * n_embd) as usize]);
        push_f32s(&mut payload, &vec![0.02f32; (3 * n_embd) as usize]);
        push_i8s(&mut payload, &vec![2i8; (3 * n_embd * n_embd) as usize]);
        // c_proj: [n_embd, n_embd]
        push_f32s(&mut payload, &vec![0.0f32; n_embd as usize]);
        push_f32s(&mut payload, &vec![0.02f32; n_embd as usize]);
        push_i8s(&mut payload, &vec![1i8; (n_embd * n_embd) as usize]);
        // ln_2 w, b
        push_f32s(&mut payload, &vec![1.0f32; n_embd as usize]);
        push_f32s(&mut payload, &vec![0.0f32; n_embd as usize]);
        // mlp.c_fc: [n_inner, n_embd]
        push_f32s(&mut payload, &vec![0.0f32; n_inner as usize]);
        push_f32s(&mut payload, &vec![0.02f32; n_inner as usize]);
        push_i8s(&mut payload, &vec![1i8; (n_inner * n_embd) as usize]);
        // mlp.c_proj: [n_embd, n_inner]
        push_f32s(&mut payload, &vec![0.0f32; n_embd as usize]);
        push_f32s(&mut payload, &vec![0.02f32; n_embd as usize]);
        push_i8s(&mut payload, &vec![1i8; (n_embd * n_inner) as usize]);
    }
    // ln_f w, b
    push_f32s(&mut payload, &vec![1.0f32; n_embd as usize]);
    push_f32s(&mut payload, &vec![0.0f32; n_embd as usize]);

    let mut header = [0u8; 64];
    header[..8].copy_from_slice(b"MGLMLM1\0");
    header[8..12].copy_from_slice(&1u32.to_le_bytes());
    header[12..16].copy_from_slice(&vocab_size.to_le_bytes());
    header[16..20].copy_from_slice(&n_ctx.to_le_bytes());
    header[20..24].copy_from_slice(&n_embd.to_le_bytes());
    header[24..28].copy_from_slice(&n_head.to_le_bytes());
    header[28..32].copy_from_slice(&n_layer.to_le_bytes());
    header[32..36].copy_from_slice(&n_inner.to_le_bytes());
    header[36..40].copy_from_slice(&cls_id.to_le_bytes());
    header[40..44].copy_from_slice(&unk_id.to_le_bytes());
    header[44..48].copy_from_slice(&ln_eps.to_bits().to_le_bytes());

    let mut hasher = crc32fast::Hasher::new();
    hasher.update(&header);
    hasher.update(&payload);
    let mut crc = hasher.finalize();
    if corrupt_crc {
        crc ^= 0xDEAD_BEEF;
    }
    header[48..52].copy_from_slice(&crc.to_le_bytes());

    let mut file_bytes = Vec::with_capacity(64 + payload.len());
    file_bytes.extend_from_slice(&header);
    file_bytes.extend_from_slice(&payload);
    std::fs::write(dir.join("model.int8.mglm"), file_bytes).unwrap();
}

fn check_context_reuse(dir: &Path) {
    let open = || unsafe { NeuralLm::open(dir) }.expect("valid model");
    let warm = open();
    let candidates = ["挂", "挂号", "挂豪", "刮豪", "🧪", ""];
    let seeds = ["的", "挂号", "刮豪"];
    let rolling = "今天去医院报告正在整理请确认是否到了预约时间再通知其他同事";
    let rolled = format!("{rolling}号");
    let scenarios = [
        ("报告正在整理", "报告"),
        ("报告正在整理", ""),
        ("今天挂号", "今"),
        ("今天挂号", "今天刮豪"),
        ("今天🧪挂号", "今天🧪"),
        (rolling, rolled.as_str()),
        (&rolled, rolling),
        ("今天挂号", "今天挂号"),
    ];
    let assert_scores = |actual: Vec<f32>, expected: &[f32]| {
        assert_eq!(actual.len(), expected.len());
        for (a, b) in actual.iter().zip(expected) {
            assert!((a - b).abs() <= 1e-5, "warm {a}, fresh {b}");
        }
        let ranking = |scores: &[f32]| {
            let mut order: Vec<_> = (0..scores.len()).collect();
            order.sort_by(|&a, &b| scores[b].total_cmp(&scores[a]));
            order
        };
        assert_eq!(ranking(&actual), ranking(expected));
    };
    for (previous, target) in scenarios {
        let expected = open().score_candidates(target, &candidates);
        warm.score_candidates(previous, &candidates);
        assert_scores(warm.score_candidates(target, &candidates), &expected);

        let expected = open().predict_next(target, &seeds, 6);
        warm.predict_next(previous, &seeds, 6);
        assert_eq!(warm.predict_next(target, &seeds, 6), expected, "{target:?}");
    }

    let barrier = std::sync::Barrier::new(4);
    std::thread::scope(|scope| {
        let warm = &warm;
        let barrier = &barrier;
        for target in ["今天挂号", "今天", "报告", "这碗牛肉"] {
            let expected_scores = open().score_candidates(target, &candidates);
            let expected_predictions = open().predict_next(target, &seeds, 6);
            scope.spawn(move || {
                barrier.wait();
                for _ in 0..8 {
                    assert_scores(warm.score_candidates(target, &candidates), &expected_scores);
                    assert_eq!(warm.predict_next(target, &seeds, 6), expected_predictions);
                }
            });
        }
    });
}

#[test]
fn synthetic_context_reuse_matches_fresh_model() {
    let dir = tempfile::tempdir().unwrap();
    write_synthetic_mglm(dir.path(), false);
    check_context_reuse(dir.path());
    let model = unsafe { NeuralLm::open(dir.path()) }.unwrap();
    let phrases = [
        "今天挂号",
        "今天挂豪",
        "今天",
        "今天刮豪",
        "今天挂号",
        "今",
        "今天挂号今天挂号今天挂号今天挂号",
    ];
    for (word, score) in phrases.iter().zip(model.score_candidates("今天", &phrases)) {
        let separate = model.score_candidates("今天", &[word]);
        assert!((score - separate[0]).abs() < 1e-5);
    }
}

#[test]
fn confidence_and_personal_context_protect_the_first_choice() {
    use migala_core::neural_lm::rank_in_context;
    let rows = [
        ("回忆", "hui yi", 0.0, false, -2.1),
        ("会议", "hui yi", 0.0, false, -2.0),
    ];
    assert_eq!(rank_in_context(&rows, 1.6, "参加下午的")[0].0, 0);
    let personal = [
        ("回忆", "hui yi", 2.0, false, -2.0),
        ("会议", "hui yi", 0.0, true, -2.0),
    ];
    assert_eq!(rank_in_context(&personal, 1.6, "会议室安排会议")[0].0, 1);
    assert_eq!(rank_in_context(&personal, 1.6, "会议。新的")[0].0, 0);
    let clear = [
        ("回忆", "hui yi", 0.0, true, -7.0),
        ("会议", "hui yi", 0.0, false, -0.1),
    ];
    assert_eq!(rank_in_context(&clear, 1.6, "参加下午的")[0].0, 1);
}

#[test]
fn synthetic_mglm_loads_scores_and_rejects_corrupt_crc() {
    let dir = std::env::temp_dir().join(format!("migala-mglm-synth-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    write_synthetic_mglm(&dir, true);
    let bad = unsafe { NeuralLm::open(&dir) };
    assert!(bad.is_err(), "corrupt CRC must be rejected");

    write_synthetic_mglm(&dir, false);
    let lm = unsafe { NeuralLm::open(&dir) }.expect("valid synthetic mglm should open");
    lm.self_test().expect("self_test should succeed");

    let s1 = lm.score_candidates("今天", &["挂号", "刮豪"]);
    let s2 = lm.score_candidates("今天", &["挂号", "刮豪"]);
    assert_eq!(s1.len(), 2);
    assert!(
        (s1[0] - s2[0]).abs() < 1e-5,
        "KV cached repeat must be deterministic"
    );
    assert!((s1[1] - s2[1]).abs() < 1e-5);

    let mut cands = vec![make_cand("刮豪", 1.0), make_cand("挂号", 1.0)];
    lm.rerank("今天", &mut cands);
    assert!(cands.iter().all(|c| c.score.is_finite()));

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
#[ignore = "requires the verified Tianshu model ZIP; run the model validation job"]
fn real_chinese_int8_reranker_semantic_disambiguation_and_latency() {
    let default_zip =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../releases/tianshu-qwen3-distil-q4.zip");
    let zip_path = std::env::var_os("MIGALA_RERANKER_ZIP")
        .map(std::path::PathBuf::from)
        .unwrap_or(default_zip);
    assert!(
        zip_path.is_file(),
        "missing required model: {}",
        zip_path.display()
    );

    let extract_dir = std::env::temp_dir().join(format!("migala-real-mglm-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&extract_dir);
    std::fs::create_dir_all(&extract_dir).unwrap();

    let status = std::process::Command::new("unzip")
        .args([
            "-oq",
            zip_path.to_str().unwrap(),
            "-d",
            extract_dir.to_str().unwrap(),
        ])
        .status()
        .expect("unzip should be available");
    assert!(status.success(), "unzip failed");

    let lm = unsafe { NeuralLm::open(&extract_dir) }.expect("real INT8 MGLM must open cleanly");
    lm.self_test().expect("real model self_test must pass");

    // 1. Hospital context: "挂号" must decisively beat homophones
    let hosp_cands = ["挂好", "刮豪", "挂号", "寡好", "褂号", "呱号"];
    let hosp_scores = lm.score_candidates("今天去医院", &hosp_cands);
    eprintln!("Context '今天去医院':");
    for (c, s) in hosp_cands.iter().zip(hosp_scores.iter()) {
        eprintln!("  {c}: {s:.4}");
    }
    let best_hosp = hosp_cands
        .iter()
        .zip(hosp_scores.iter())
        .max_by(|a, b| a.1.total_cmp(b.1))
        .unwrap()
        .0;
    assert_eq!(
        *best_hosp, "挂号",
        "expected '挂号' to win in hospital context"
    );

    // 2. Afternoon meeting context: "会议" must decisively beat "回忆" and homophones
    let meet_cands = ["回忆", "会议", "汇意", "回译", "慧意", "晦意"];
    let meet_scores = lm.score_candidates("参加下午的", &meet_cands);
    eprintln!("Context '参加下午的':");
    for (c, s) in meet_cands.iter().zip(meet_scores.iter()) {
        eprintln!("  {c}: {s:.4}");
    }
    let best_meet = meet_cands
        .iter()
        .zip(meet_scores.iter())
        .max_by(|a, b| a.1.total_cmp(b.1))
        .unwrap()
        .0;
    assert_eq!(
        *best_meet, "会议",
        "expected '会议' to win in meeting context"
    );

    // 3. Migala3 T9 Shuangpin heterophone collision disambiguation (`8146` -> 中国/通过/收获; `4654` -> 回家/回答/国家)
    let code_8146 = ["通过", "中国", "收获"];
    let scores_8146 = lm.score_candidates("我非常热爱", &code_8146);
    assert!(
        scores_8146[1] > scores_8146[0] && scores_8146[1] > scores_8146[2],
        "expected 中国 to beat 通过/收获 in '我非常热爱' context: {scores_8146:?}"
    );
    let code_4654 = ["回答", "回家", "国家"];
    let scores_4654 = lm.score_candidates("太晚了早点", &code_4654);
    assert!(
        scores_4654[1] > scores_4654[0] && scores_4654[1] > scores_4654[2],
        "expected 回家 to beat 回答/国家 in '太晚了早点' context: {scores_4654:?}"
    );

    // 4. Verify ContextualReranker promotes "挂号" to #1 even when Stage-1 slightly preferred "挂好"
    let mut stage1 = vec![
        make_cand("挂好", 12.2),
        make_cand("挂号", 11.8),
        make_cand("刮豪", 10.0),
    ];
    lm.rerank("今天去医院", &mut stage1);
    assert_eq!(stage1[0].text, "挂号");

    // 5. AI-enhanced Next-Word Prediction (`predict_next`): generative + contextual reranking
    let (ai_preds, _promoted) =
        lm.predict_next("今天去医院", &["的", "了", "挂号", "看病", "检查"], 6);
    eprintln!("AI predict_next('今天去医院'): {ai_preds:?}");
    assert!(!ai_preds.iter().any(|word| word == "挂"));
    let mut sentences = vec![
        make_cand("参加下午的回忆", 0.1),
        make_cand("参加下午的会议", 0.0),
    ];
    lm.rerank("", &mut sentences);
    assert_eq!(sentences[0].text, "参加下午的会议");
    let mut deep = [
        "挂好", "刮豪", "褂号", "寡好", "瓜号", "挂豪", "瓜好", "寡号", "呱号", "刮好", "刮号",
        "挂号",
    ]
    .into_iter()
    .map(|word| make_cand(word, 0.0))
    .collect::<Vec<_>>();
    let started = Instant::now();
    lm.rerank("今天去医院", &mut deep);
    eprintln!(
        "12-way hospital disambiguation {:?}: {}",
        started.elapsed(),
        deep[0].text
    );
    assert_eq!(deep[0].text, "挂号");
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let dictionary = unsafe { StaticDictionary::open(path) }.unwrap();
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        dictionary,
        UserDict::in_memory().unwrap(),
    );
    for (mode, context, keys, expected) in [
        (InputMode::T9Shuangpin, "太晚了早点", "4654", "回家"),
        (InputMode::T9Shuangpin, "参加下午的", "4694", "会议"),
        (
            InputMode::QwertyQuanpin,
            "",
            "canjiaxiawudehuiyi",
            "参加下午的会议",
        ),
        (InputMode::QwertyQuanpin, "今天去医院", "guahao", "挂号"),
    ] {
        engine.clear();
        engine.set_mode(mode);
        engine.set_context(context);
        for key in keys.chars() {
            engine.input_key_deferred(key).unwrap();
        }
        let snapshot = engine.snapshot();
        let mut pool = snapshot
            .ranking_slots
            .iter()
            .map(|&index| snapshot.candidates[index].clone())
            .collect::<Vec<_>>();
        if mode == InputMode::T9Shuangpin {
            assert_eq!(pool.len(), 24);
        }
        let start = Instant::now();
        lm.rerank_candidates(context, &mut pool);
        eprintln!(
            "{keys}: {} candidates, {} -> {} in {:?}",
            pool.len(),
            snapshot.candidates[0].text,
            pool[0].text,
            start.elapsed()
        );
        assert_eq!(pool[0].text, expected);
        let chosen = snapshot
            .candidates
            .iter()
            .position(|item| item.text == expected)
            .unwrap();
        engine.select_candidate_deferred(chosen).unwrap();
        assert_eq!(engine.snapshot().committed_text, Some(expected));
    }
    assert!(
        ai_preds.iter().take(3).any(|w| w == "挂号" || w == "看病"),
        "AI predict_next should promote contextually coherent hospital continuations to top-3: {ai_preds:?}"
    );

    // 6. Latency benchmark: 6 competing candidates (cached context & uncached context)
    let _ = lm.score_candidates("今天去医院", &hosp_cands);
    let t0 = Instant::now();
    let _ = lm.score_candidates("今天去医院", &hosp_cands);
    let cached_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t1 = Instant::now();
    let _ = lm.score_candidates("明天上午要去公司参加重要", &meet_cands);
    let fresh_ms = t1.elapsed().as_secs_f64() * 1000.0;

    eprintln!("Latency (6 candidates): cached_context={cached_ms:.2} ms, fresh_12char_context={fresh_ms:.2} ms");
    assert!(
        cached_ms < 25.0,
        "cached-context 6-candidate rerank took {cached_ms:.2} ms (target < 25 ms)"
    );

    check_context_reuse(&extract_dir);
    let _ = std::fs::remove_dir_all(&extract_dir);
}
