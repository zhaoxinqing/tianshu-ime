use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs,
    path::{Path, PathBuf},
};

use migala_core::{
    dictionary::{quantize_log_probability, write_dict, DictEntry},
    syllables, SyllableId, MAX_SYLLABLES,
};

type BuildResult<T> = Result<T, Box<dyn Error>>;
type WordKey = (String, Vec<SyllableId>);

fn add_compounds(
    entries: &[DictEntry],
    index: &BTreeMap<WordKey, u32>,
    bigrams: &mut Vec<(u32, u32, u16)>,
) {
    let curated: BTreeSet<_> = bigrams.iter().map(|&(from, to, _)| (from, to)).collect();
    let mut choices = Vec::new();
    for phrase in entries {
        let ids = &phrase.syllables;
        if !(3..=8).contains(&ids.len()) || phrase.word.chars().count() != ids.len() {
            continue;
        }
        let mut best = None;
        for (slot, (offset, _)) in phrase.word.char_indices().enumerate().skip(1) {
            let (left, right) = phrase.word.split_at(offset);
            let Some(&from) = index.get(&(left.to_owned(), ids[..slot].to_vec())) else {
                continue;
            };
            let Some(&to) = index.get(&(right.to_owned(), ids[slot..].to_vec())) else {
                continue;
            };
            let support = entries[from as usize]
                .frequency
                .min(entries[to as usize].frequency);
            let both_words = slot > 1 && ids.len() - slot > 1;
            best = best.max(Some((both_words, support, from, to)));
        }
        if let Some((both_words, support, from, to)) = best {
            if from != to && !curated.contains(&(from, to)) {
                let quality = u32::from(phrase.frequency) * 3
                    + u32::from(support)
                    + if both_words { 2048 } else { 0 };
                choices.push((quality, from, to));
            }
        }
    }
    choices.sort_unstable_by(|left, right| right.cmp(left));
    let mut outgoing = BTreeMap::new();
    for (quality, from, to) in choices {
        if bigrams.len() >= 70_000 {
            break;
        }
        let count = outgoing.entry(from).or_insert(0);
        if *count >= 24 {
            continue;
        }
        *count += 1;
        let support = ((quality as f64 - 190_000.0) / 40_000.0).clamp(0.0, 1.0);
        bigrams.push((from, to, quantize_log_probability(0.08 + 0.04 * support)));
    }
    bigrams.sort_unstable();
}

fn main() -> BuildResult<()> {
    let mut args = std::env::args_os().skip(1);
    let mut options = BTreeMap::new();
    while let Some(arg) = args.next() {
        let flag = arg.to_str().ok_or("invalid option")?;
        if flag == "--help" {
            println!("dict-builder --chars FILE --words FILE [--bigrams FILE] [--coverage FILE] --output FILE");
            return Ok(());
        }
        if !matches!(
            flag,
            "--chars" | "--words" | "--bigrams" | "--coverage" | "--output"
        ) {
            return Err(format!("unknown option {flag}").into());
        }
        let path = args
            .next()
            .filter(|p| !p.to_string_lossy().starts_with("--"))
            .ok_or_else(|| format!("missing path for {flag}"))?;
        if options
            .insert(flag.to_owned(), PathBuf::from(path))
            .is_some()
        {
            return Err(format!("duplicate option {flag}").into());
        }
    }
    let required = |flag: &str| {
        options
            .get(flag)
            .ok_or_else(|| format!("required option {flag}"))
    };
    let chars = required("--chars")?;
    let words = required("--words")?;
    let output = required("--output")?;
    let mut source = BTreeMap::new();
    for (file, single) in [(chars, true), (words, false)] {
        rows(file, 3, |row| {
            let key = word_key(row[0], row[1])?;
            if single != (key.1.len() == 1) {
                return Err("entry in wrong character or word source".into());
            }
            let count = frequency(row[2])?;
            source
                .entry(key)
                .and_modify(|old: &mut u64| *old = (*old).max(count))
                .or_insert(count);
            Ok(())
        })?;
    }
    let count_total: f64 = source.values().map(|&count| count as f64).sum();
    let mut entries = Vec::with_capacity(source.len());
    let mut index = BTreeMap::new();
    let mut readings = BTreeSet::new();
    let mut chars = BTreeSet::new();
    for ((text, ids), count) in source {
        if ids.len() == 1 {
            readings.insert(ids[0]);
            chars.insert(text.chars().next().ok_or("empty character")?);
        }
        index.insert((text.clone(), ids.clone()), u32::try_from(entries.len())?);
        entries.push(DictEntry {
            word: text,
            syllables: ids,
            frequency: quantize_log_probability(count as f64 / count_total),
        });
    }
    let mut bigrams = Vec::new();
    if let Some(path) = options.get("--bigrams") {
        let mut counts = BTreeMap::new();
        let mut totals = BTreeMap::<_, f64>::new();
        rows(path, 5, |row| {
            let from = *index
                .get(&word_key(row[0], row[1])?)
                .ok_or("unknown bigram predecessor")?;
            let to = *index
                .get(&word_key(row[2], row[3])?)
                .ok_or("unknown bigram successor")?;
            let count = frequency(row[4])? as f64;
            if counts.insert((from, to), count).is_some() {
                return Err("duplicate bigram".into());
            }
            *totals.entry(from).or_default() += count;
            Ok(())
        })?;
        bigrams.extend(counts.into_iter().map(|((from, to), count)| {
            (
                from,
                to,
                quantize_log_probability(0.13 + 0.87 * count / totals[&from]),
            )
        }));
        add_compounds(&entries, &index, &mut bigrams);
    }
    let mut missing_chars = false;
    if let Some(path) = options.get("--coverage") {
        rows(path, 2, |row| {
            let required: BTreeSet<_> = row[1].chars().collect();
            let reachable = required.intersection(&chars).count();
            println!("{}: {reachable}/{}", row[0], required.len());
            missing_chars |= reachable != required.len();
            Ok(())
        })?;
    }
    println!(
        "entries={} unique_characters={} syllables={}/{} bigrams={}",
        entries.len(),
        chars.len(),
        readings
            .iter()
            .filter(|id| usize::from(id.raw()) < syllables().len())
            .count(),
        syllables().len(),
        bigrams.len()
    );
    println!("total readings including supplements={}", readings.len());
    let missing: Vec<_> = syllables()
        .iter()
        .filter(|spelling| !readings.contains(&SyllableId::parse(spelling).expect("inventory")))
        .collect();
    if !missing.is_empty() {
        eprintln!("missing syllables: {missing:?}");
    }
    if options.contains_key("--coverage") && (!missing.is_empty() || missing_chars) {
        return Err("dictionary coverage incomplete".into());
    }
    if let Some(parent) = output.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent)?;
    }
    write_dict(output, &entries, &bigrams)?;
    Ok(())
}

fn rows(
    path: &Path,
    width: usize,
    mut read: impl FnMut(&[&str]) -> BuildResult<()>,
) -> BuildResult<()> {
    for (index, line) in fs::read_to_string(path)?.lines().enumerate() {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let fields: Vec<_> = line.split('\t').collect();
        let result = if fields.len() == width {
            read(&fields)
        } else {
            Err(format!("expected {width} tab-separated fields").into())
        };
        result.map_err(|error| format!("{}:{}: {error}", path.display(), index + 1))?;
    }
    Ok(())
}

fn word_key(word: &str, pinyin: &str) -> BuildResult<WordKey> {
    let ids = pinyin
        .split_whitespace()
        .map(|s| SyllableId::parse(s).ok_or_else(|| format!("unknown syllable {s}")))
        .collect::<Result<Vec<_>, _>>()?;
    if ids.is_empty() || ids.len() > MAX_SYLLABLES || word.chars().count() != ids.len() {
        return Err("word and pinyin lengths differ or exceed the maximum".into());
    }
    Ok((word.to_owned(), ids))
}

fn frequency(text: &str) -> BuildResult<u64> {
    let count = text.parse()?;
    if count == 0 {
        return Err("frequency must be positive".into());
    }
    Ok(count)
}
