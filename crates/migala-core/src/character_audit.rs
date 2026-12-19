//! Exhaustive offline audit. An independently expanded (mode, syllable, code) TSV
//! can also be supplied when comparing old engines with the same reference.
use super::*;
use std::{
    collections::BTreeMap,
    io::{BufWriter, Write},
    path::Path,
};

fn mode(number: i32) -> InputMode {
    match number {
        0 => InputMode::T9Shuangpin,
        1 => InputMode::T9Quanpin,
        2 => InputMode::QwertyQuanpin,
        12 => InputMode::FourteenQuanpin,
        _ => InputMode::QwertyShuangpin(crate::QwertyScheme::try_from(number).unwrap()),
    }
}

#[test]
#[ignore = "requires independent AUDIT_CODES TSV and AUDIT_OUTPUT path"]
fn all_character_codes() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let path = root.join("dicts/sys_dict.bin");
    let dict = unsafe { StaticDictionary::open(path).unwrap() };
    let mut engine = MigalaEngine::new(
        crate::ShuangpinSchemeLoader::builtin().unwrap(),
        dict,
        UserDict::in_memory().unwrap(),
    );
    let mut cases = BTreeMap::new();
    let codes = std::fs::read_to_string(std::env::var("AUDIT_CODES").unwrap()).unwrap();
    // The independent spelling list also defines live incomplete endings.
    // Only standard full-pinyin syllables are indexed for prefix completion.
    let mut completions = BTreeMap::new();
    for line in codes.lines() {
        let mut row = line.split_whitespace();
        let number: i32 = row.next().unwrap().parse().unwrap();
        let spelling = row.next().unwrap();
        let code = row.next().unwrap();
        if matches!(number, 1 | 2 | 12) && crate::syllables().contains(&spelling) {
            for end in 1..code.len() {
                completions
                    .entry((number, &code[..end]))
                    .or_insert_with(std::collections::BTreeSet::new)
                    .insert(spelling);
            }
        }
        cases
            .entry((number, code))
            .or_insert_with(Vec::new)
            .push(spelling);
    }
    assert_eq!(
        cases
            .keys()
            .map(|(m, _)| *m)
            .collect::<std::collections::HashSet<_>>()
            .len(),
        16
    );
    let mut output =
        BufWriter::new(std::fs::File::create(std::env::var("AUDIT_OUTPUT").unwrap()).unwrap());
    let mut commits = 0;
    let mut missing = 0;
    for ((number, code), syllables) in cases {
        engine.set_mode(mode(number));
        let mut exact_texts = std::collections::HashSet::new();
        let mut ambiguous_text = std::collections::HashSet::new();
        for py in &syllables {
            for entry in engine.dictionary.exact(&[SyllableId::parse(py).unwrap()]) {
                if !exact_texts.insert(entry.word.to_owned()) {
                    ambiguous_text.insert(entry.word.to_owned());
                }
            }
        }
        let mut ambiguous_prefix = ambiguous_text.clone();
        if let Some(readings) = completions.get(&(number, code)) {
            for py in readings {
                if syllables.contains(py) {
                    continue;
                }
                for entry in engine.dictionary.exact(&[SyllableId::parse(py).unwrap()]) {
                    if !exact_texts.insert(entry.word.to_owned()) {
                        ambiguous_prefix.insert(entry.word.to_owned());
                    }
                }
            }
        }
        for locked in std::iter::once("").chain(syllables.iter().copied()) {
            engine.clear();
            engine.clear_context();
            for c in code.chars() {
                engine.input_key_deferred(c).unwrap();
            }
            let controls: Vec<_> = engine
                .pinyin
                .iter()
                .filter(|p| p.slot == 0)
                .map(|p| p.spelling)
                .collect();
            let valid = engine.session.total_units() == code.len()
                && (locked.is_empty()
                    || (controls.contains(&locked) && engine.lock_syllable(0, locked).is_ok()));
            let session = engine.session.clone();
            write!(
                output,
                "{number}\t{code}\t{locked}\t{}\t{}\t{}\t",
                u8::from(valid),
                engine.candidates.len(),
                controls.join(",")
            )
            .unwrap();
            let mut found = std::collections::HashSet::new();
            let mut texts = std::collections::HashSet::new();
            if valid {
                let candidates = std::mem::take(&mut engine.candidates);
                for (i, item) in candidates.iter().enumerate() {
                    if item.kind != CandidateKind::Character
                        || item.segment.consumed_units != code.len()
                        || item.text.chars().count() != 1
                        || item.corrected
                    {
                        continue;
                    }
                    let expected = item.text.clone();
                    let py = item.pinyin.clone();
                    write!(output, "{}:{}:{},", i + 1, expected, py).unwrap();
                    if syllables.contains(&py.as_str()) {
                        texts.insert(expected.clone());
                    }
                    found.insert((expected.clone(), py.clone()));
                    // Select each original native record in isolation. Restoring just
                    // its session avoids quadratic copies of the entire list.
                    engine.session = session.clone();
                    engine.clear_context();
                    let ambiguous = locked.is_empty()
                        && if syllables.contains(&py.as_str()) {
                            ambiguous_text.contains(&expected)
                        } else {
                            ambiguous_prefix.contains(&expected)
                        };
                    engine.candidates.push(item.clone());
                    engine.select_candidate_deferred(0).unwrap();
                    assert_eq!(engine.committed.as_ref(), Some(&expected));
                    assert_eq!(
                        engine.deferred_reading.as_ref(),
                        (!ambiguous).then_some(&py),
                        "{number} {code} {locked} {expected} {py}"
                    );
                    assert_eq!(engine.session.total_units(), 0);
                    commits += 1;
                }
            }
            writeln!(output).unwrap();
            for &py in &syllables {
                if !locked.is_empty() && locked != py {
                    continue;
                }
                if let Some(id) = SyllableId::parse(py) {
                    assert!(valid && controls.contains(&py), "{number} {code} {py}");
                    assert!(engine.dictionary.exact(&[id]).next().is_some(), "{py}");
                    for e in engine.dictionary.exact(&[id]) {
                        let present = if locked.is_empty() {
                            texts.contains(e.word)
                        } else {
                            found.contains(&(e.word.to_owned(), py.to_owned()))
                        };
                        if !present {
                            missing += 1;
                        }
                    }
                } else {
                    panic!("unrecognized reading {py}");
                }
            }
        }
    }
    println!("verified commits={commits}, missing={missing}");
    output.flush().unwrap();
    assert_eq!(missing, 0);
}

/// Verify the first exact span in longer input, including every alternate
/// spelling and every tap/slide combination supplied by the external fixture.
#[test]
#[ignore = "requires independent AUDIT_CODES TSV"]
fn all_character_prefixes() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let dict = unsafe { StaticDictionary::open(path).unwrap() };
    let mut engine = MigalaEngine::new(
        crate::ShuangpinSchemeLoader::builtin().unwrap(),
        dict,
        UserDict::in_memory().unwrap(),
    );
    let codes = std::fs::read_to_string(std::env::var("AUDIT_CODES").unwrap()).unwrap();
    let mut cases = BTreeMap::new();
    let mut primary = BTreeMap::new();
    for line in codes.lines() {
        let mut row = line.split_whitespace();
        let number: i32 = row.next().unwrap().parse().unwrap();
        let py = row.next().unwrap();
        let code = row.next().unwrap();
        primary.entry((number, py)).or_insert(code);
        cases
            .entry((number, code))
            .or_insert_with(Vec::new)
            .push(py);
    }
    let mut pairs = 0;
    let mut compositions = 0;
    let mut queries = 0;
    for ((number, code), readings) in cases {
        engine.set_mode(mode(number));
        let suffix = primary[&(number, "wo")];
        let prefix = primary[&(number, "ni")];
        for lock in std::iter::once("").chain(readings.iter().copied()) {
            engine.clear();
            engine.clear_context();
            for key in code.chars() {
                engine.input_key_deferred(key).unwrap();
            }
            if !lock.is_empty() {
                engine.lock_syllable(0, lock).unwrap();
            }
            for key in suffix.chars() {
                engine.input_key_deferred(key).unwrap();
            }
            assert_eq!(engine.session.total_units(), code.len() + suffix.len());
            let seen: std::collections::HashSet<_> = engine
                .candidates
                .iter()
                .filter(|c| {
                    !c.corrected
                        && c.kind == CandidateKind::Character
                        && c.segment.consumed_units == code.len()
                        && if lock.is_empty() {
                            readings.contains(&c.pinyin.as_str())
                        } else {
                            lock == c.pinyin
                        }
                })
                .map(|c| c.text.as_str())
                .collect();
            for &py in &readings {
                if !lock.is_empty() && lock != py {
                    continue;
                }
                for entry in engine.dictionary.exact(&[SyllableId::parse(py).unwrap()]) {
                    assert!(
                        seen.contains(entry.word),
                        "mode={number} {code}+{suffix} lock={lock} {py} {}",
                        entry.word
                    );
                    pairs += 1;
                }
            }
            queries += 1;
        }
        for py in readings {
            let id = SyllableId::parse(py).unwrap();
            if !id.is_supplement() && code == primary[&(number, py)] {
                continue;
            }
            let word = engine
                .dictionary
                .exact(&[id])
                .next()
                .unwrap()
                .word
                .to_string();
            for (head, tail) in [("", suffix), (prefix, suffix), (prefix, "")] {
                engine.clear();
                engine.clear_context();
                for key in head.chars().chain(code.chars()).chain(tail.chars()) {
                    engine.input_key_deferred(key).unwrap();
                }
                let mut phrase = String::new();
                let mut expected = Vec::new();
                for (keys, text, reading, rest) in [
                    (head, "你", "ni", format!("{code}{tail}")),
                    (code, word.as_str(), py, tail.to_owned()),
                    (tail, "我", "wo", String::new()),
                ] {
                    if keys.is_empty() {
                        continue;
                    }
                    engine.lock_syllable(0, reading).unwrap();
                    let index = engine
                        .candidates
                        .iter()
                        .position(|item| {
                            item.text == text
                                && !item.corrected
                                && item.pinyin == reading
                                && item.segment.consumed_units == keys.len()
                        })
                        .unwrap_or_else(|| {
                            panic!("{number} {head}+{code}+{tail} {text} {reading}")
                        });
                    engine.select_candidate_deferred(index).unwrap();
                    assert_eq!(engine.committed.as_deref(), Some(text));
                    assert_eq!(engine.snapshot().preedit, rest);
                    phrase.push_str(text);
                    expected.push(reading);
                }
                assert_eq!(engine.completed.as_ref(), Some(&phrase));
                assert_eq!(engine.deferred_reading, Some(expected.join(" ")));
                compositions += 1;
            }
        }
    }
    println!(
        "verified prefix queries={queries}, pairs={pairs}, segmented compositions={compositions}"
    );
}
