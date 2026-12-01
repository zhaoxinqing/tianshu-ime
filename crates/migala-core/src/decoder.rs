use std::{
    collections::{HashMap, HashSet},
    ops::Range,
};

use crate::{
    dictionary::{log_probability, StaticDictionary},
    session::CommittedSegment,
    user_dict::{now, pinyin_text},
    Candidate, CandidateKind, InputSession, PinyinCandidate, Result, ShuangpinScheme, SyllableId,
    UserDict, UserWord,
};

const BEAM: usize = 16;
const CANDIDATE_LIMIT: usize = 128;
const WORD_PENALTY: f32 = 2.0;
const BIGRAM_WEIGHT: f32 = 0.65;
const UNSEEN_BIGRAM: f32 = -5.0;

struct Edge<'a> {
    word: &'a str,
    ids: Vec<SyllableId>,
    static_id: Option<u32>,
    score: f32,
    pinned: bool,
}

#[derive(Clone, Copy, Default)]
struct Path {
    score: f32,
    previous_slot: usize,
    previous_path: usize,
    edge: usize,
    previous: PreviousWord,
}

#[derive(Clone, Copy, Default)]
enum PreviousWord {
    #[default]
    Start,
    Word(Option<u32>),
}

pub(crate) fn decode(
    session: &InputSession,
    scheme: &ShuangpinScheme,
    dictionary: &StaticDictionary,
    user: &UserDict,
) -> Result<(Vec<Candidate>, Vec<PinyinCandidate>)> {
    let size = session.digits.len().div_ceil(2);
    if size == 0 {
        return Ok((Vec::new(), Vec::new()));
    }
    let slots: Vec<_> = session
        .digits
        .chunks(2)
        .enumerate()
        .map(|(slot, pair)| {
            if let Some((_, id)) = session.locks.iter().find(|(index, _)| *index == slot) {
                return std::slice::from_ref(id);
            }
            session
                .pair(slot)
                .map_or_else(|| scheme.prefix(pair[0]), |pair| scheme.decode(pair))
        })
        .collect();
    let filter_slot = (0..session.digits.len() / 2)
        .find(|slot| !session.locks.iter().any(|(index, _)| index == slot));
    let previous = session
        .committed_segments
        .last()
        .map_or(PreviousWord::Start, |segment| {
            PreviousWord::Word(segment.last_static_id)
        });
    let mut user_rows = HashMap::new();
    if !user.is_empty()? {
        for id in slots.iter().copied().flatten() {
            if let std::collections::hash_map::Entry::Vacant(entry) = user_rows.entry(*id) {
                entry.insert(user.lookup_prefix_or_exact(id.spelling(), true)?);
            }
        }
    }
    let current_time = now();
    let mut lattice = Vec::with_capacity(size);
    for start in 0..size {
        let end = session
            .boundaries
            .iter()
            .copied()
            .find(|&end| end > start)
            .unwrap_or(size)
            .min(size);
        let allowed = &slots[start..end];
        let mut edges = Vec::new();
        static_edges(dictionary, allowed, 0, 0..dictionary.len(), &mut edges);
        let mut states = HashMap::new();
        for id in allowed[0] {
            for word in user_rows.get(id).into_iter().flatten() {
                let ids: Vec<_> = word
                    .pinyin
                    .split_whitespace()
                    .filter_map(SyllableId::parse)
                    .collect();
                if ids.len() <= allowed.len()
                    && ids
                        .iter()
                        .zip(allowed.iter())
                        .all(|(id, slot)| slot.contains(id))
                {
                    states.insert((word.word.as_str(), ids), word);
                }
            }
        }
        if !states.is_empty() {
            edges.retain_mut(|edge| {
                let Some(state): Option<&UserWord> = states.remove(&(edge.word, edge.ids.clone()))
                else {
                    return true;
                };
                edge.score += state.user_boost(current_time) * 2.0;
                edge.pinned = state.pinned;
                !state.blocked
            });
        }
        for ((word, ids), state) in states {
            if !state.blocked && (state.frequency > 0 || state.pinned) {
                edges.push(Edge {
                    word,
                    ids,
                    static_id: None,
                    score: -13.0 + state.user_boost(current_time) * 2.0,
                    pinned: state.pinned,
                });
            }
        }
        edges.sort_unstable_by(|a, b| {
            b.score
                .total_cmp(&a.score)
                .then_with(|| a.word.cmp(b.word))
                .then_with(|| a.ids.cmp(&b.ids))
        });
        lattice.push(edges);
    }
    let beams = viterbi(&lattice, dictionary, previous);
    let pinyin_candidates = filter_slot.map_or_else(Vec::new, |slot| {
        let mut ranked: Vec<_> = slots[slot]
            .iter()
            .map(|id| {
                let score = lattice[slot]
                    .iter()
                    .filter(|edge| edge.ids[0] == *id)
                    .map(|edge| {
                        let context = beams[slot]
                            .iter()
                            .map(|path| {
                                path.score - beams[slot][0].score
                                    + transition(dictionary, path.previous, edge.static_id)
                            })
                            .max_by(f32::total_cmp)
                            .unwrap_or(0.0);
                        edge.score + context
                    })
                    .max_by(f32::total_cmp);
                PinyinCandidate {
                    slot,
                    spelling: id.spelling(),
                    score,
                }
            })
            .collect();
        ranked.sort_by(|a, b| {
            b.score
                .unwrap_or(f32::NEG_INFINITY)
                .total_cmp(&a.score.unwrap_or(f32::NEG_INFINITY))
                .then(a.spelling.cmp(b.spelling))
        });
        ranked
    });
    let mut results = Vec::new();
    let mut seen = HashSet::new();
    let mut emit = |candidate: Candidate| {
        if results.len() < CANDIDATE_LIMIT
            && seen.insert((candidate.text.clone(), candidate.consumed_syllables))
        {
            results.push(candidate);
        }
    };
    let first = &lattice[0];
    let kind = if size == 1 {
        CandidateKind::Character
    } else {
        CandidateKind::Word
    };
    for edge in first
        .iter()
        .filter(|edge| edge.pinned && edge.ids.len() == size)
    {
        emit(candidate(edge, kind));
    }
    if size > 1 {
        for &path in &beams[size] {
            let whole = whole_sentence(&lattice, &beams, path, size);
            let blocked = user_rows
                .get(&whole.segment.syllables[0])
                .is_some_and(|rows| {
                    rows.iter().any(|row| {
                        row.blocked && row.word == whole.text && row.pinyin == whole.pinyin
                    })
                });
            if !blocked {
                emit(whole);
                break;
            }
        }
    }
    if size > 1 {
        for edge in first.iter().filter(|edge| edge.ids.len() == size).take(48) {
            emit(candidate(edge, kind));
        }
        // Keep room for single characters even on heavily overloaded codes.
        for edge in (2..size)
            .rev()
            .flat_map(|len| first.iter().filter(move |edge| edge.ids.len() == len))
            .take(48)
        {
            emit(candidate(edge, CandidateKind::Prefix));
        }
    }
    for edge in first.iter().filter(|edge| edge.ids.len() == 1).take(64) {
        emit(candidate(edge, CandidateKind::Character));
    }
    Ok((results, pinyin_candidates))
}

fn static_edges<'a>(
    dictionary: &'a StaticDictionary,
    slots: &[&[SyllableId]],
    depth: usize,
    range: Range<usize>,
    edges: &mut Vec<Edge<'a>>,
) {
    let Some((slot, rest)) = slots.split_first() else {
        return;
    };
    for &id in *slot {
        let next = dictionary.advance(range.clone(), depth, id);
        if next.is_empty() {
            continue;
        }
        let exact_end = dictionary.exact_end(next.clone(), depth + 1);
        for entry in dictionary.range(next.start..exact_end) {
            edges.push(Edge {
                word: entry.word,
                ids: entry.syllables().collect(),
                static_id: Some(entry.id),
                score: log_probability(entry.frequency),
                pinned: false,
            });
        }
        if exact_end < next.end {
            static_edges(dictionary, rest, depth + 1, exact_end..next.end, edges);
        }
    }
}

fn transition(dict: &StaticDictionary, from: PreviousWord, to: Option<u32>) -> f32 {
    match (from, to) {
        (PreviousWord::Word(Some(from)), Some(to)) => {
            BIGRAM_WEIGHT * dict.bigram(from, to).map_or(UNSEEN_BIGRAM, log_probability)
        }
        (PreviousWord::Word(_), _) => BIGRAM_WEIGHT * UNSEEN_BIGRAM,
        (PreviousWord::Start, _) => 0.0,
    }
}

fn viterbi(
    lattice: &[Vec<Edge<'_>>],
    dict: &StaticDictionary,
    context: PreviousWord,
) -> Vec<Vec<Path>> {
    let mut beams = vec![Vec::new(); lattice.len() + 1];
    beams[0].push(Path {
        previous: context,
        ..Path::default()
    });
    for (slot, edges) in lattice.iter().enumerate() {
        let (earlier, later) = beams.split_at_mut(slot + 1);
        for (index, edge) in edges.iter().enumerate() {
            let beam = &mut later[edge.ids.len() - 1];
            for (path_index, path) in earlier[slot].iter().enumerate() {
                let unigram_score = path.score + edge.score - WORD_PENALTY;
                if beam.len() == BEAM && unigram_score <= beam[BEAM - 1].score {
                    break;
                }
                let score = unigram_score + transition(dict, path.previous, edge.static_id);
                if beam.len() == BEAM && score <= beam[BEAM - 1].score {
                    continue;
                }
                let pos = beam.partition_point(|previous| previous.score >= score);
                if beam.len() == BEAM {
                    beam.pop();
                }
                beam.insert(
                    pos,
                    Path {
                        score,
                        previous_slot: slot,
                        previous_path: path_index,
                        edge: index,
                        previous: PreviousWord::Word(edge.static_id),
                    },
                );
            }
        }
    }
    beams
}

fn candidate(edge: &Edge<'_>, kind: CandidateKind) -> Candidate {
    Candidate {
        text: edge.word.to_owned(),
        pinyin: pinyin_text(edge.ids.iter().copied()),
        score: edge.score,
        kind,
        consumed_syllables: edge.ids.len(),
        pinned: edge.pinned,
        segment: CommittedSegment {
            text: String::new(),
            syllables: edge.ids.clone(),
            last_static_id: edge.static_id,
        },
    }
}

fn whole_sentence(
    lattice: &[Vec<Edge<'_>>],
    beams: &[Vec<Path>],
    final_path: Path,
    size: usize,
) -> Candidate {
    let mut path = final_path;
    let mut parts = Vec::new();
    loop {
        parts.push(&lattice[path.previous_slot][path.edge]);
        if path.previous_slot == 0 {
            break;
        }
        path = beams[path.previous_slot][path.previous_path];
    }
    if parts.len() == 1 {
        return candidate(parts[0], CandidateKind::Word);
    }
    let text: String = parts.iter().rev().map(|edge| edge.word).collect();
    let ids: Vec<_> = parts
        .iter()
        .rev()
        .flat_map(|edge| edge.ids.iter().copied())
        .collect();
    Candidate {
        text,
        pinyin: pinyin_text(ids.iter().copied()),
        score: final_path.score,
        kind: CandidateKind::WholeSentence,
        consumed_syllables: size,
        pinned: false,
        segment: CommittedSegment {
            text: String::new(),
            syllables: ids,
            last_static_id: parts[0].static_id,
        },
    }
}
