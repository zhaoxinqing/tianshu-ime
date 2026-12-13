use migala_core::{
    dictionary::StaticDictionary, InputMode, MigalaEngine, QwertyScheme, ShuangpinSchemeLoader,
    SyllableId, UserDict,
};
use std::{collections::HashMap, path::Path, time::Instant};

fn main() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let data =
        std::fs::read_to_string(root.join("crates/accuracy-bench/data/wordfreq-zh.tsv")).unwrap();
    let dict =
        unsafe { StaticDictionary::open(root.join("shared-assets/dicts/sys_dict.bin")).unwrap() };
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        dict,
        UserDict::in_memory().unwrap(),
    );
    for mode in [
        InputMode::T9Shuangpin,
        InputMode::QwertyShuangpin(QwertyScheme::try_from(3).unwrap()),
    ] {
        engine.set_mode(mode);
        let mut codes = HashMap::new();
        if let InputMode::QwertyShuangpin(profile) = mode {
            for first in 'a'..='z' {
                for second in 'a'..='z' {
                    let code = format!("{first}{second}");
                    for id in profile.decode(&code) {
                        codes.entry(*id).or_insert_with(|| code.clone());
                    }
                }
            }
        }
        let mut ranks = Vec::new();
        let mut times = Vec::new();
        for line in data.lines() {
            let mut row = line.split('\t');
            let target = row.next().unwrap();
            let ids = row
                .next()
                .unwrap()
                .split_whitespace()
                .map(SyllableId::parse)
                .collect::<Option<Vec<_>>>();
            let Some(ids) = ids else {
                ranks.push(usize::MAX);
                continue;
            };
            engine.clear();
            engine.clear_context();
            for id in &ids {
                let code: String = if mode == InputMode::T9Shuangpin {
                    scheme
                        .encode(*id)
                        .digits()
                        .map(|digit| char::from(b'0' + digit))
                        .into_iter()
                        .collect()
                } else {
                    codes[id].clone()
                };
                for key in code.chars() {
                    let start = Instant::now();
                    engine.input_key_deferred(key).unwrap();
                    times.push(start.elapsed().as_micros());
                }
            }
            let rank = engine
                .snapshot()
                .candidates
                .iter()
                .position(|item| item.text == target && item.consumed_syllables == ids.len())
                .map_or(usize::MAX, |pos| pos + 1);
            ranks.push(rank);
            if target == "会议" {
                println!("{mode:?} 会议 rank={rank}");
            }
        }
        times.sort_unstable();
        assert_eq!(ranks.len(), 5000);
        let hits = [1, 3, 5, 10].map(|limit| ranks.iter().filter(|&&rank| rank <= limit).count());
        println!(
            "{mode:?} n={} top1/3/5/10={hits:?} p95={}us",
            ranks.len(),
            times[times.len() * 95 / 100]
        );
    }
}
