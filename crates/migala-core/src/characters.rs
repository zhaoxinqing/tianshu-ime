use std::{
    collections::{HashMap, HashSet},
    sync::LazyLock,
};

use crate::{
    acronym::LexiconAux,
    decoder::UserCache,
    dictionary::{log_probability, StaticDictionary},
    session::CommittedSegment,
    user_dict::now,
    Candidate, CandidateKind, SyllableId,
};

// Grade only the listed readings. A rare historical reading of a grade-one
// character should not outrank the common reading of a less frequent character.
fn grade_bonus(ch: char, id: SyllableId) -> f32 {
    static GRADES: LazyLock<HashMap<(char, SyllableId), u8>> = LazyLock::new(|| {
        include_str!("../../../shared-assets/dict_src/standard_readings.tsv")
            .lines()
            .map(|row| {
                let mut fields = row.split('\t');
                let ch = fields.next().unwrap().chars().next().unwrap();
                let id = SyllableId::parse(fields.next().unwrap()).unwrap();
                ((ch, id), fields.next().unwrap().parse().unwrap())
            })
            .collect()
    });
    match GRADES.get(&(ch, id)) {
        Some(1) => 1.65,
        Some(2) => 1.58,
        Some(3) => 1.45,
        _ => 0.0,
    }
}

struct Choice<'a> {
    word: &'a str,
    id: SyllableId,
    static_id: Option<u32>,
    score: f32,
    rank: f32,
    pinned: bool,
    learned: bool,
}

impl Choice<'_> {
    fn into_candidate(self, units: usize) -> Candidate {
        Candidate {
            text: self.word.to_owned(),
            pinyin: self.id.spelling().to_owned(),
            kind: CandidateKind::Character,
            score: self.score,
            pinned: self.pinned,
            corrected: false,
            user_boosted: self.learned,
            consumed_syllables: 1,
            segment: CommittedSegment {
                text: String::new(),
                syllables: vec![self.id],
                last_static_id: self.static_id,
                consumed_units: units,
            },
        }
    }
}

/// The sentence beam and abbreviation budget are deliberately bounded. Recover
/// complete, uncorrected single-syllable ranges separately from the mmap, using
/// one small record per reading until display order and text dedup are settled.
#[allow(clippy::too_many_arguments)]
pub(crate) fn complete_characters<'a>(
    results: &mut Vec<Candidate>,
    exact: &[SyllableId],
    units: usize,
    total: usize,
    dictionary: &'a StaticDictionary,
    aux: &LexiconAux,
    users: &'a UserCache,
    context: &str,
) {
    let mut choices = Vec::new();
    let time = now();
    // Do not allow a suppressed character to reappear under another reading
    // on the same code. Explicit locks and exact aliases narrow this set.
    if !users.is_empty() {
        results.retain(|item| {
            item.segment.consumed_units != units
                || item.kind != CandidateKind::Character
                || !users.blocked_for_code(&item.text, exact)
        });
    }
    if units < total {
        append_prefixes(results, exact, units, dictionary, users, time);
        return;
    }
    let tail: Vec<_> = context
        .char_indices()
        .rev()
        .take_while(|&(_, ch)| crate::predict::is_cjk_ideograph(ch))
        .take(7)
        .map(|(offset, _)| offset)
        .collect();
    let mut phrase = String::with_capacity(32);
    for &id in exact {
        let mut states = HashMap::new();
        if let Some(rows) = users.groups.get(&id) {
            for row in rows.iter().take_while(|row| row.1.len() == 1) {
                states.insert(row.0.word.as_str(), &row.0);
            }
        }
        let mut add = |word: &'a str,
                       static_id: Option<u32>,
                       mut score: f32,
                       state: Option<&crate::UserWord>| {
            let Some(ch) = word.chars().next() else {
                return;
            };
            if ch.len_utf8() != word.len() || users.blocked_for_code(word, exact) {
                return;
            }
            let pinned = state.is_some_and(|s| s.pinned);
            let learned = pinned || state.is_some_and(|s| s.frequency > 0);
            let base = score;
            if let Some(state) = state {
                score += state.user_boost(time) * 2.0;
            }
            let grade = grade_bonus(ch, id);
            let mut rank = score + grade;
            if grade > 0.0 {
                // Contrast independent suffix support with standalone frequency.
                // Bound the gain for rare characters and discount repeated contexts.
                let support = aux.suffix_diversity(ch, id);
                if support > 0 {
                    let relative = 0.5 * f32::from(support).ln() - base.max(-13.0);
                    rank += (8.0 * (relative - 13.95)).clamp(0.0, 2.85);
                }
            }
            for (length, &offset) in tail.iter().enumerate().rev() {
                phrase.clear();
                phrase.push_str(&context[offset..]);
                phrase.push(ch);
                let Some(entry) = aux
                    .word_id(dictionary, &phrase)
                    .and_then(|i| dictionary.entry(i as usize))
                else {
                    continue;
                };
                if entry.syllables().last() != Some(id) || users.blocked_text(&phrase) {
                    continue;
                }
                let conditional = log_probability(entry.frequency)
                    + 7.0
                    + 2.0 * length as f32
                    + state.map_or(0.0, |s| s.user_boost(time) * 2.0);
                if conditional > score {
                    rank = rank.max(conditional + grade);
                    score = conditional;
                }
                break;
            }
            choices.push(Choice {
                word,
                id,
                static_id,
                score,
                rank,
                pinned,
                learned,
            });
        };
        for entry in dictionary.exact(&[id]) {
            add(
                entry.word,
                Some(entry.id),
                log_probability(entry.frequency),
                states.remove(entry.word),
            );
        }
        for (word, state) in states {
            if state.active() {
                add(word, None, -13.0, Some(state));
            }
        }
    }
    if choices.is_empty() {
        return;
    }
    let order = |a: &Choice<'_>, b: &Choice<'_>| {
        b.pinned
            .cmp(&a.pinned)
            .then_with(|| b.rank.total_cmp(&a.rank))
            .then_with(|| a.word.cmp(b.word))
            .then(a.id.cmp(&b.id))
    };
    // A legacy reading may carry the entire frequency of a homograph. Keep
    // that position, but display its standard reading when one exists. A
    // selected or pinned personal reading always takes precedence.
    if exact.len() > 1 {
        let mut preferred = HashMap::new();
        for choice in &choices {
            if grade_bonus(choice.word.chars().next().unwrap(), choice.id) > 0.0 {
                preferred
                    .entry(choice.word)
                    .or_insert((choice.id, choice.static_id));
            }
        }
        for choice in &mut choices {
            if !choice.learned && grade_bonus(choice.word.chars().next().unwrap(), choice.id) == 0.0
            {
                if let Some(&preferred) = preferred.get(choice.word) {
                    (choice.id, choice.static_id) = preferred;
                }
            }
        }
    }
    choices.sort_unstable_by(order);
    let mut seen = HashSet::with_capacity(choices.len());
    choices.retain(|c| seen.insert(c.word));
    if exact.len() > 1 {
        // A modest diversity discount leaves frequent alternatives of a
        // common reading competitive with rarer readings on a crowded key.
        // Do not penalize pins or personal selections.
        let head = choices.len().min(64);
        let mut counts = HashMap::<SyllableId, usize>::new();
        for c in &mut choices[..head] {
            let count = counts.entry(c.id).or_default();
            if !c.pinned && !c.learned {
                c.rank -= (*count as f32).ln_1p() * 0.22;
            }
            *count += 1;
        }
        choices[..head].sort_unstable_by(order);
    }
    // Replace only the slots already occupied by these characters. English,
    // phrase, prefix and abbreviated matches keep their original positions.
    // Preserve initial-only suggestions for ambiguous m/n while giving standalone
    // interjections a reachable slot alongside the ordinary initials.
    if exact.iter().all(|id| id.is_supplement()) {
        results.retain(|item| {
            item.segment.consumed_units != units || !seen.contains(item.text.as_str())
        });
        // Compete with high-confidence initials and acronyms using the same
        // log score, allowing a bounded preference for an exact reading.
        let best = results.first().map_or(f32::NEG_INFINITY, |c| c.score);
        let cutoff = (choices[0].rank + 3.0).max(best - 2.0);
        let first = results
            .iter()
            .take_while(|item| item.pinned || (!choices[0].pinned && item.score > cutoff))
            .count();
        results.splice(
            first..first,
            choices.into_iter().map(|c| c.into_candidate(units)),
        );
        return;
    }
    let mut remaining = choices.into_iter();
    let mut replaced = HashSet::new();
    results.retain_mut(|item| {
        if item.segment.consumed_units != units || !seen.contains(item.text.as_str()) {
            return true;
        }
        if !replaced.insert(std::mem::take(&mut item.text)) {
            return false;
        }
        *item = remaining
            .next()
            .expect("one choice per distinct text")
            .into_candidate(units);
        true
    });
    results.extend(remaining.map(|choice| choice.into_candidate(units)));
}

// The bounded sentence beam remains responsible for ordering its own results.
// Fill only omitted exact prefixes, keyed by text and actual consumption span.
fn append_prefixes<'a>(
    results: &mut Vec<Candidate>,
    ids: &[SyllableId],
    units: usize,
    dictionary: &'a StaticDictionary,
    users: &'a UserCache,
    time: i64,
) {
    // A competing reading may already occupy the same text/span in the
    // sentence beam. Resolve pins before deduplication and keep full phrases
    // in place. Include deep pins outside the beam as well.
    let mut pins = Vec::new();
    for &id in ids {
        for row in users
            .groups
            .get(&id)
            .into_iter()
            .flatten()
            .take_while(|row| row.1.len() == 1)
        {
            let state = &row.0;
            if !state.pinned
                || state.word.chars().count() != 1
                || users.blocked_for_code(&state.word, ids)
            {
                continue;
            }
            let entry = dictionary.exact(&[id]).find(|e| e.word == state.word);
            let score = entry.map_or(-13.0, |e| log_probability(e.frequency))
                + state.user_boost(time) * 2.0;
            pins.push(Choice {
                word: &state.word,
                id,
                static_id: entry.map(|e| e.id),
                score,
                rank: score,
                pinned: true,
                learned: true,
            });
        }
    }
    if !pins.is_empty() {
        pins.sort_unstable_by(|a, b| {
            b.score
                .total_cmp(&a.score)
                .then(a.word.cmp(b.word))
                .then(a.id.cmp(&b.id))
        });
        let mut pinned = HashSet::new();
        pins.retain(|pin| pinned.insert(pin.word));
        let pos = results
            .iter()
            .position(|item| {
                item.kind == CandidateKind::Character && item.segment.consumed_units == units
            })
            .unwrap_or(results.len());
        results.retain(|item| {
            item.kind != CandidateKind::Character
                || item.segment.consumed_units != units
                || !pinned.contains(item.text.as_str())
        });
        results.splice(
            pos..pos,
            pins.into_iter().map(|pin| pin.into_candidate(units)),
        );
    }
    let mut seen: HashSet<&str> = results
        .iter()
        .filter(|c| {
            c.segment.consumed_units == units
                && !c.corrected
                && c.segment
                    .syllables
                    .first()
                    .is_some_and(|id| ids.contains(id))
        })
        .map(|c| c.text.as_str())
        .collect();
    let mut missing = Vec::new();
    for &id in ids {
        let states = users
            .groups
            .get(&id)
            .into_iter()
            .flatten()
            .take_while(|r| r.1.len() == 1);
        let mut personal = HashMap::new();
        for row in states {
            if row.0.active() {
                personal.insert(row.0.word.as_str(), &row.0);
            }
        }
        let mut add = |word: &'a str,
                       static_id: Option<u32>,
                       score: f32,
                       state: Option<&crate::UserWord>| {
            if word.chars().count() != 1 || users.blocked_for_code(word, ids) || !seen.insert(word)
            {
                return;
            }
            let score = score + state.map_or(0.0, |s| s.user_boost(time) * 2.0);
            missing.push(Choice {
                word,
                id,
                static_id,
                score,
                rank: score,
                pinned: state.is_some_and(|s| s.pinned),
                learned: state.is_some(),
            });
        };
        for entry in dictionary.exact(&[id]) {
            add(
                entry.word,
                Some(entry.id),
                log_probability(entry.frequency),
                personal.remove(entry.word),
            );
        }
        for (word, state) in personal {
            add(word, None, -13.0, Some(state));
        }
    }
    missing.sort_unstable_by(|a, b| {
        b.pinned
            .cmp(&a.pinned)
            .then_with(|| b.score.total_cmp(&a.score))
            .then(a.word.cmp(b.word))
    });
    results.extend(missing.into_iter().map(|item| item.into_candidate(units)));
}
