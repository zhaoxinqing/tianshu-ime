//! cargo run --release --locked -p migala-core --example daily -- 100000 hot 3
//! q/t/f = full QWERTY/T9/14, x/s = Xiaohe/Migala3, abbr/mix = QWERTY.
use migala_core::{
    dictionary::StaticDictionary, syllables, InputMode, MigalaEngine, QwertyScheme,
    ShuangpinSchemeLoader, UserDict,
};
use std::{collections::BTreeMap, fmt::Write, path::Path, time::Instant};

#[derive(Default)]
struct Stats {
    top1: usize,
    top5: usize,
    hits: usize,
    steps: usize,
    times: Vec<f64>,
    max_json: usize,
    max_candidates: usize,
}

fn main() {
    let mut args = std::env::args().skip(1);
    let count: usize = args.next().unwrap().parse().unwrap();
    let distribution = args.next().unwrap();
    let repeats: usize = args.next().unwrap().parse().unwrap();
    assert!(repeats > 0);
    let inventory = syllables();
    let firsts = match distribution.as_str() {
        "hot" => &["ni", "xie", "ming", "zai", "mei"][..],
        "spread" => inventory,
        _ => panic!("use hot or spread"),
    };
    let mut rows = String::from("# migala-userdict\t2\n");
    let mut seed = 7u32;
    for i in 0..count {
        let mut next = || {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            inventory[seed as usize % inventory.len()]
        };
        writeln!(
            rows,
            "词{i}\t{} {} {} {}\t1\t0\t0\t0",
            firsts[i % firsts.len()],
            next(),
            next(),
            next()
        )
        .unwrap();
    }
    let mut user = UserDict::in_memory().unwrap();
    user.import_tsv(&rows).unwrap();
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(path).unwrap() },
        user,
    );
    let mut stats = BTreeMap::<_, Stats>::new();
    for pass in 0..=repeats {
        for line in include_str!("../tests/data/daily.tsv").lines() {
            let mut fields = line.split('\t');
            let tag = fields.next().unwrap();
            let keys = fields.next().unwrap();
            let target = fields.next().unwrap();
            let mode = match tag {
                "q" | "abbr" | "mix" => InputMode::QwertyQuanpin,
                "t" => InputMode::T9Quanpin,
                "s" => InputMode::T9Shuangpin,
                "x" => InputMode::QwertyShuangpin(QwertyScheme::try_from(3).unwrap()),
                "f" => InputMode::FourteenQuanpin,
                _ => panic!(),
            };
            engine.clear();
            engine.clear_context();
            engine.set_mode(mode);
            let s = stats.entry(tag).or_default();
            for key in keys.chars() {
                let start = Instant::now();
                engine.input_key_deferred(key).unwrap();
                if pass > 0 {
                    s.times.push(start.elapsed().as_secs_f64() * 1e3);
                } else {
                    let snap = engine.snapshot();
                    s.max_json = s.max_json.max(serde_json::to_vec(&snap).unwrap().len());
                    s.max_candidates = s.max_candidates.max(snap.candidates.len());
                }
            }
            if pass == 1 {
                if let Some(rank) = engine
                    .snapshot()
                    .candidates
                    .iter()
                    .position(|c| c.text == target)
                {
                    engine.select_candidate_deferred(rank).unwrap();
                    let snap = engine.snapshot();
                    if snap.committed_text == Some(target) && snap.preedit.is_empty() {
                        s.hits += 1;
                        s.top1 += usize::from(rank == 0);
                        s.top5 += usize::from(rank < 5);
                        // Keys + candidate tap + expand for ranks outside the first five.
                        s.steps += keys.len() + 1 + usize::from(rank >= 5);
                    }
                }
            }
        }
    }
    for (tag, s) in stats {
        println!("{distribution} {count} {tag} top1={} top5={} hit={} steps={} keys={} mean_ms={:.4} worst_ms={:.4} json_max={} candidates_max={}",s.top1,s.top5,s.hits,s.steps,s.times.len(),s.times.iter().sum::<f64>() / s.times.len() as f64,s.times.iter().copied().fold(0.0,f64::max),s.max_json,s.max_candidates);
    }
}
