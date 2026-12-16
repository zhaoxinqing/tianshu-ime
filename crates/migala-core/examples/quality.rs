//! cargo run --release --locked -p migala-core --example quality -- daily train holdout words
//! TSV: dataset, layout/category, keys, target, rank (0 = miss), steps, first five.
use migala_core::{
    dictionary::StaticDictionary, InputMode, MigalaEngine, QwertyScheme, ShuangpinSchemeLoader,
    SyllableId, UserDict,
};
use std::{collections::HashMap, path::Path};

fn measure(
    engine: &mut MigalaEngine,
    dataset: &str,
    tag: &str,
    keys: &str,
    target: &str,
    syllables: Option<usize>,
) {
    engine.clear();
    engine.clear_context();
    for key in keys.chars() {
        engine.input_key_deferred(key).unwrap();
    }
    let snap = engine.snapshot();
    let first = snap
        .candidates
        .iter()
        .take(5)
        .map(|c| c.text.as_str())
        .collect::<Vec<_>>()
        .join("|");
    let mut rank = 0;
    let mut steps = 0;
    if let Some(index) = snap.candidates.iter().position(|c| {
        c.text == target && syllables.is_none_or(|count| c.consumed_syllables == count)
    }) {
        engine.select_candidate_deferred(index).unwrap();
        let selected = engine.snapshot();
        if selected.committed_text == Some(target) && selected.preedit.is_empty() {
            rank = index + 1;
            steps = keys.len() + 1 + usize::from(rank > 5);
        }
    }
    println!("{dataset}\t{tag}\t{keys}\t{target}\t{rank}\t{steps}\t{first}");
}

fn mode(tag: &str) -> InputMode {
    match tag {
        "t" => InputMode::T9Quanpin,
        "s" => InputMode::T9Shuangpin,
        "x" => InputMode::QwertyShuangpin(QwertyScheme::try_from(3).unwrap()),
        "f" => InputMode::FourteenQuanpin,
        "h" => InputMode::QwertyShuangpin(QwertyScheme::try_from(13).unwrap()),
        _ => InputMode::QwertyQuanpin,
    }
}

fn word_bench(engine: &mut MigalaEngine) {
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let words = include_str!("../../accuracy-bench/data/wordfreq-zh.tsv");
    let mut codes = HashMap::new();
    let profile = QwertyScheme::try_from(3).unwrap();
    for a in 'a'..='z' {
        for b in 'a'..='z' {
            let code = format!("{a}{b}");
            for &id in profile.decode(&code) {
                codes.entry(id).or_insert_with(|| code.clone());
            }
        }
    }
    let grouped = |key: char| {
        let pairs = "qwertyuiopasdfghjkl;zxcvbnm";
        pairs.as_bytes()[pairs.find(key).unwrap() & !1].to_ascii_uppercase() as char
    };
    let digit = |key: char| {
        let groups = ["abc", "def", "ghi", "jkl", "mno", "pqrs", "tuv", "wxyz"];
        char::from(b'2' + groups.iter().position(|g| g.contains(key)).unwrap() as u8)
    };
    for tag in ["q", "x", "s", "h", "f", "t"] {
        engine.set_mode(mode(tag));
        for line in words.lines() {
            let mut fields = line.split('\t');
            let target = fields.next().unwrap();
            let reading = fields.next().unwrap();
            let mut keys = String::new();
            for spelling in reading.split_whitespace() {
                let Some(id) = SyllableId::parse(spelling) else {
                    keys.clear();
                    break;
                };
                let full = id.spelling().replace('ü', "v");
                match tag {
                    "q" => keys.push_str(&full),
                    "f" => keys.extend(full.chars().map(grouped)),
                    "t" => keys.extend(full.chars().map(digit)),
                    "s" => keys.extend(scheme.encode(id).digits().map(|d| char::from(b'0' + d))),
                    "h" => keys.extend(codes[&id].chars().map(grouped)),
                    "x" => keys.push_str(&codes[&id]),
                    _ => unreachable!(),
                }
            }
            measure(
                engine,
                "words",
                tag,
                &keys,
                target,
                Some(reading.split_whitespace().count()),
            );
        }
    }
}

fn main() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(root.join("shared-assets/dicts/sys_dict.bin")).unwrap() },
        UserDict::in_memory().unwrap(),
    );
    for dataset in std::env::args().skip(1) {
        let data = match dataset.as_str() {
            "words" => {
                word_bench(&mut engine);
                continue;
            }
            "daily" => include_str!("../tests/data/daily.tsv"),
            "train" | "holdout" => include_str!("../tests/data/extended.tsv"),
            _ => panic!("expected daily, train, holdout or words"),
        };
        for line in data.lines() {
            let mut fields = line.split('\t');
            let tag = fields.next().unwrap();
            let keys = fields.next().unwrap();
            let target = fields.next().unwrap();
            if fields.next().is_some_and(|split| split != dataset) {
                continue;
            }
            engine.set_mode(mode(tag));
            measure(&mut engine, &dataset, tag, keys, target, None);
        }
    }
}
