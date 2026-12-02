use std::{
    collections::{HashMap, HashSet},
    ops::Range,
};

use crate::{
    dictionary::{log_probability, StaticDictionary},
    full_pinyin::{build_qwerty_dag, build_t9_quanpin_dag, SyllableEdge},
    session::{CommittedSegment, InputMode},
    user_dict::{now, pinyin_text},
    Candidate, CandidateKind, InputSession, PinyinCandidate, Result, ShuangpinScheme, SyllableId,
    UserWord,
};

const BEAM: usize = 24;
const CANDIDATE_LIMIT: usize = 128;
const MAX_WHOLE_SENTENCES: usize = 6;
const MAX_WORD_DEPTH: usize = 8;
const MAX_EDGES_PER_SPAN: usize = 64;

// Calibrated so high-frequency 2-char sequences beat obscure 120k tail words (freq <= 10),
// while genuine multi-char words and bigram collocations remain strongly favored.
const WORD_PENALTY: f32 = 1.25;
const BIGRAM_WEIGHT: f32 = 0.55;
const UNSEEN_BIGRAM: f32 = -2.6;
const RARE_WORD_THRESHOLD: f32 = -13.2;
const RARE_WORD_SLOPE: f32 = 0.75;
const PREFIX_EDGE_PENALTY: f32 = 1.5;

pub(crate) type UserCache = HashMap<SyllableId, Vec<(UserWord, Vec<SyllableId>)>>;

struct Edge<'a> {
    word: &'a str,
    ids: Vec<SyllableId>,
    end: usize,
    static_id: Option<u32>,
    score: f32,
    pinned: bool,
}

#[derive(Clone, Copy, Default)]
struct Path {
    score: f32,
    previous_node: usize,
    previous_path: usize,
    edge: usize,
    previous: PreviousWord,
}

#[derive(Clone, Copy, Default)]
pub(crate) enum PreviousWord {
    #[default]
    Start,
    Word(Option<u32>),
}

fn calibrated_static_score(frequency: u16, syllable_len: usize) -> f32 {
    let raw = log_probability(frequency);
    if syllable_len >= 2 && raw < RARE_WORD_THRESHOLD {
        raw - (RARE_WORD_THRESHOLD - raw) * RARE_WORD_SLOPE
    } else {
        raw
    }
}

pub(crate) fn decode(
    session: &InputSession,
    scheme: &ShuangpinScheme,
    dictionary: &StaticDictionary,
    user_cache: &UserCache,
    last_committed_static_id: Option<u32>,
) -> Result<(Vec<Candidate>, Vec<PinyinCandidate>)> {
    let previous = session
        .committed_segments
        .last()
        .map(|segment| PreviousWord::Word(segment.last_static_id))
        .unwrap_or_else(|| {
            last_committed_static_id.map_or(PreviousWord::Start, |id| PreviousWord::Word(Some(id)))
        });
    match session.mode {
        InputMode::T9Shuangpin => {
            decode_shuangpin(session, scheme, dictionary, user_cache, previous)
        }
        InputMode::T9Quanpin => {
            let dag =
                build_t9_quanpin_dag(&session.digits, &session.boundaries, &session.span_locks);
            let filter_pos = session
                .span_locks
                .iter()
                .map(|&(_, end, _)| end)
                .max()
                .unwrap_or(0);
            decode_dag(&dag, dictionary, user_cache, previous, Some(filter_pos))
        }
        InputMode::QwertyQuanpin => {
            let dag = build_qwerty_dag(&session.letters, &session.boundaries, &session.span_locks);
            decode_dag(&dag, dictionary, user_cache, previous, None)
        }
    }
}

fn decode_shuangpin(
    session: &InputSession,
    scheme: &ShuangpinScheme,
    dictionary: &StaticDictionary,
    user_cache: &UserCache,
    previous: PreviousWord,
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
    let current_time = now();
    let mut lattice = Vec::with_capacity(size);
    for start in 0..size {
        let end_limit = session
            .boundaries
            .iter()
            .copied()
            .find(|&end| end > start)
            .unwrap_or(size)
            .min(size);
        let allowed = &slots[start..end_limit];
        let mut edges = Vec::new();
        static_shuangpin_edges(
            dictionary,
            allowed,
            start,
            0,
            0..dictionary.len(),
            &mut edges,
        );
        if !user_cache.is_empty() {
            let mut states = HashMap::new();
            for id in allowed[0] {
                for (word, ids) in user_cache.get(id).into_iter().flatten() {
                    if ids.len() <= allowed.len()
                        && ids
                            .iter()
                            .zip(allowed.iter())
                            .all(|(id, slot)| slot.contains(id))
                    {
                        states.insert((word.word.as_str(), ids.clone()), word);
                    }
                }
            }
            apply_user_states(
                &mut edges,
                states,
                start,
                |ids| start + ids.len(),
                current_time,
            );
        }
        sort_edges(&mut edges);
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
    let results = collect_candidates(&lattice, &beams, size, user_cache, |node_end| {
        (node_end * 2).min(session.digits.len())
    });
    Ok((results, pinyin_candidates))
}

fn decode_dag(
    dag: &[Vec<SyllableEdge>],
    dictionary: &StaticDictionary,
    user_cache: &UserCache,
    previous: PreviousWord,
    filter_pos: Option<usize>,
) -> Result<(Vec<Candidate>, Vec<PinyinCandidate>)> {
    let n = dag.len();
    if n == 0 {
        return Ok((Vec::new(), Vec::new()));
    }
    let current_time = now();
    let mut lattice: Vec<Vec<Edge<'_>>> = Vec::with_capacity(n);
    for start in 0..n {
        let mut edges = Vec::new();
        if !dag[start].is_empty() {
            static_dag_edges(
                dictionary,
                dag,
                start,
                0,
                0..dictionary.len(),
                0.0,
                &mut edges,
            );
            if !user_cache.is_empty() {
                let mut seen_first = HashSet::new();
                let mut states: HashMap<(&str, usize, Vec<SyllableId>), (&UserWord, f32)> =
                    HashMap::new();
                for &first_edge in &dag[start] {
                    if !seen_first.insert(first_edge.id) {
                        continue;
                    }
                    let Some(rows) = user_cache.get(&first_edge.id) else {
                        continue;
                    };
                    for (word, ids) in rows {
                        let mut matches = Vec::new();
                        match_user_path(dag, start, ids, 0.0, &mut matches);
                        for (end_pos, penalty) in matches {
                            let key = (word.word.as_str(), end_pos, ids.clone());
                            states
                                .entry(key)
                                .and_modify(|existing| {
                                    if penalty < existing.1 {
                                        existing.1 = penalty;
                                    }
                                })
                                .or_insert((word, penalty));
                        }
                    }
                }
                if !states.is_empty() {
                    edges.retain_mut(|edge| {
                        let Some((state, _)) =
                            states.remove(&(edge.word, edge.end, edge.ids.clone()))
                        else {
                            return true;
                        };
                        edge.score += state.user_boost(current_time) * 2.0;
                        edge.pinned = state.pinned;
                        !state.blocked
                    });
                    for ((word, end_pos, ids), (state, penalty)) in states {
                        if !state.blocked && (state.frequency > 0 || state.pinned) {
                            edges.push(Edge {
                                word,
                                ids,
                                end: end_pos,
                                static_id: None,
                                score: -13.0 + state.user_boost(current_time) * 2.0 - penalty,
                                pinned: state.pinned,
                            });
                        }
                    }
                }
            }
            dedup_and_trim_edges(&mut edges);
        }
        lattice.push(edges);
    }

    let beams = viterbi(&lattice, dictionary, previous);
    let pinyin_candidates = filter_pos
        .filter(|&pos| pos < n)
        .map_or_else(Vec::new, |pos| {
            rank_dag_pinyin(dag, &lattice, &beams, pos, n)
        });
    let results = collect_candidates(&lattice, &beams, n, user_cache, |node_end| node_end);
    Ok((results, pinyin_candidates))
}

fn match_user_path(
    dag: &[Vec<SyllableEdge>],
    pos: usize,
    remaining: &[SyllableId],
    penalty: f32,
    out: &mut Vec<(usize, f32)>,
) {
    let Some((&target, rest)) = remaining.split_first() else {
        out.push((pos, penalty));
        return;
    };
    if pos >= dag.len() {
        return;
    }
    for edge in &dag[pos] {
        if edge.id == target {
            let next_penalty = penalty + if edge.exact { 0.0 } else { PREFIX_EDGE_PENALTY };
            match_user_path(dag, edge.end, rest, next_penalty, out);
        }
    }
}

fn static_dag_edges<'a>(
    dictionary: &'a StaticDictionary,
    dag: &[Vec<SyllableEdge>],
    pos: usize,
    depth: usize,
    range: Range<usize>,
    penalty: f32,
    edges: &mut Vec<Edge<'a>>,
) {
    if pos >= dag.len() || depth >= MAX_WORD_DEPTH {
        return;
    }
    for edge in &dag[pos] {
        let next = dictionary.advance(range.clone(), depth, edge.id);
        if next.is_empty() {
            continue;
        }
        let next_penalty = penalty + if edge.exact { 0.0 } else { PREFIX_EDGE_PENALTY };
        let exact_end = dictionary.exact_end(next.clone(), depth + 1);
        let syl_len = depth + 1;
        // Limit per-syllable single-char explosion on broad prefix edges while keeping all exact top entries.
        let entry_cap = if edge.exact { 64 } else { 16 };
        for entry in dictionary.range(next.start..exact_end).take(entry_cap) {
            edges.push(Edge {
                word: entry.word,
                ids: entry.syllables().collect(),
                end: edge.end,
                static_id: Some(entry.id),
                score: calibrated_static_score(entry.frequency, syl_len) - next_penalty,
                pinned: false,
            });
        }
        if exact_end < next.end && edge.end < dag.len() {
            static_dag_edges(
                dictionary,
                dag,
                edge.end,
                depth + 1,
                exact_end..next.end,
                next_penalty,
                edges,
            );
        }
    }
}

fn static_shuangpin_edges<'a>(
    dictionary: &'a StaticDictionary,
    slots: &[&[SyllableId]],
    start_slot: usize,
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
        let syl_len = depth + 1;
        for entry in dictionary.range(next.start..exact_end) {
            edges.push(Edge {
                word: entry.word,
                ids: entry.syllables().collect(),
                end: start_slot + syl_len,
                static_id: Some(entry.id),
                score: calibrated_static_score(entry.frequency, syl_len),
                pinned: false,
            });
        }
        if exact_end < next.end {
            static_shuangpin_edges(
                dictionary,
                rest,
                start_slot,
                depth + 1,
                exact_end..next.end,
                edges,
            );
        }
    }
}

fn apply_user_states<'a>(
    edges: &mut Vec<Edge<'a>>,
    mut states: HashMap<(&'a str, Vec<SyllableId>), &'a UserWord>,
    _start: usize,
    end_of: impl Fn(&[SyllableId]) -> usize,
    current_time: i64,
) {
    if states.is_empty() {
        return;
    }
    edges.retain_mut(|edge| {
        let Some(state): Option<&UserWord> = states.remove(&(edge.word, edge.ids.clone())) else {
            return true;
        };
        edge.score += state.user_boost(current_time) * 2.0;
        edge.pinned = state.pinned;
        !state.blocked
    });
    for ((word, ids), state) in states {
        if !state.blocked && (state.frequency > 0 || state.pinned) {
            let end = end_of(&ids);
            edges.push(Edge {
                word,
                ids,
                end,
                static_id: None,
                score: -13.0 + state.user_boost(current_time) * 2.0,
                pinned: state.pinned,
            });
        }
    }
}

fn sort_edges(edges: &mut [Edge<'_>]) {
    edges.sort_unstable_by(|a, b| {
        b.score
            .total_cmp(&a.score)
            .then_with(|| a.word.cmp(b.word))
            .then_with(|| a.ids.cmp(&b.ids))
    });
}

fn dedup_and_trim_edges(edges: &mut Vec<Edge<'_>>) {
    sort_edges(edges);
    let mut seen = HashSet::new();
    let mut per_span: HashMap<usize, usize> = HashMap::new();
    edges.retain(|edge| {
        if !seen.insert((edge.word, edge.end)) {
            return false;
        }
        if edge.pinned {
            return true;
        }
        let count = per_span.entry(edge.end).or_insert(0);
        if *count < MAX_EDGES_PER_SPAN {
            *count += 1;
            true
        } else {
            false
        }
    });
}

fn rank_dag_pinyin(
    dag: &[Vec<SyllableEdge>],
    lattice: &[Vec<Edge<'_>>],
    beams: &[Vec<Path>],
    pos: usize,
    n: usize,
) -> Vec<PinyinCandidate> {
    // Prefer exact syllables at filter_pos; if none exist, fall back to prefix syllables.
    let has_exact = dag[pos].iter().any(|e| e.exact);
    let mut best_by_id: HashMap<SyllableId, Option<f32>> = HashMap::new();
    for edge in &dag[pos] {
        if has_exact && !edge.exact {
            continue;
        }
        best_by_id.entry(edge.id).or_insert(None);
    }

    // Score each candidate syllable using the best Viterbi path reaching n (if available),
    // boosted for longer exact coverage, falling back to local word edge scores.
    let mut backward = vec![f32::NEG_INFINITY; n + 1];
    backward[n] = 0.0;
    for node in (pos..n).rev() {
        let mut best = f32::NEG_INFINITY;
        for edge in &lattice[node] {
            let tail = backward[edge.end];
            if tail.is_finite() {
                let candidate_score = edge.score - WORD_PENALTY + tail;
                if candidate_score > best {
                    best = candidate_score;
                }
            }
        }
        backward[node] = best;
    }

    let prefix_base = beams[pos].first().map_or(0.0, |p| p.score);
    for edge in &lattice[pos] {
        let Some(first_id) = edge.ids.first().copied() else {
            continue;
        };
        let Some(slot_score) = best_by_id.get_mut(&first_id) else {
            continue;
        };
        let tail = backward[edge.end];
        let score = if tail.is_finite() {
            prefix_base + edge.score - WORD_PENALTY + tail
        } else {
            edge.score - 20.0
        };
        if slot_score.is_none_or(|current| score > current) {
            *slot_score = Some(score);
        }
    }

    let mut ranked: Vec<_> = best_by_id
        .into_iter()
        .map(|(id, score)| PinyinCandidate {
            slot: pos,
            spelling: id.spelling(),
            score,
        })
        .collect();
    ranked.sort_by(|a, b| {
        b.score
            .unwrap_or(f32::NEG_INFINITY)
            .total_cmp(&a.score.unwrap_or(f32::NEG_INFINITY))
            .then(a.spelling.cmp(b.spelling))
    });
    ranked
}

fn collect_candidates(
    lattice: &[Vec<Edge<'_>>],
    beams: &[Vec<Path>],
    target_node: usize,
    user_cache: &UserCache,
    consumed_units_of: impl Fn(usize) -> usize,
) -> Vec<Candidate> {
    let mut results = Vec::new();
    let mut seen = HashSet::new();
    let mut emit = |candidate: Candidate| -> bool {
        if results.len() < CANDIDATE_LIMIT
            && seen.insert((candidate.text.clone(), candidate.segment.consumed_units))
        {
            results.push(candidate);
            true
        } else {
            false
        }
    };

    let first = &lattice[0];
    let is_blocked = |word: &str, pinyin: &str, first_syl: Option<SyllableId>| {
        first_syl
            .and_then(|id| user_cache.get(&id))
            .is_some_and(|rows| {
                rows.iter()
                    .any(|(row, _)| row.blocked && row.word == word && row.pinyin == pinyin)
            })
    };

    // 1. Pinned full-span words.
    for edge in first
        .iter()
        .filter(|edge| edge.pinned && edge.end == target_node)
    {
        let kind = if edge.ids.len() == 1 {
            CandidateKind::Character
        } else {
            CandidateKind::Word
        };
        emit(candidate(edge, kind, consumed_units_of(edge.end)));
    }

    // 2. Top-K (up to 6) distinct WholeSentence / full-path beams from Viterbi.
    // Keep multiple full-span competitors even when beam #1 is a single dictionary word so
    // both users and the Stage-2 neural reranker can choose between words and compound paths.
    let mut emitted_sentences = 0usize;
    for &path in &beams[target_node] {
        let whole = whole_sentence(lattice, beams, path, consumed_units_of(target_node));
        if is_blocked(
            &whole.text,
            &whole.pinyin,
            whole.segment.syllables.first().copied(),
        ) {
            continue;
        }
        let is_single_char = whole.consumed_syllables <= 1;
        if emit(whole) {
            emitted_sentences += 1;
            if emitted_sentences >= MAX_WHOLE_SENTENCES
                || (is_single_char && emitted_sentences >= 1)
            {
                break;
            }
        }
    }

    // 3. Direct full-span words (if multi-syllable or multi-unit).
    for edge in first
        .iter()
        .filter(|edge| edge.end == target_node && edge.ids.len() >= 2)
        .take(48)
    {
        emit(candidate(
            edge,
            CandidateKind::Word,
            consumed_units_of(edge.end),
        ));
    }

    // 4. Partial prefix multi-char words (longest span first).
    let mut prefix_words: Vec<_> = first
        .iter()
        .filter(|edge| edge.end < target_node && edge.ids.len() >= 2)
        .collect();
    prefix_words.sort_unstable_by(|a, b| {
        b.end
            .cmp(&a.end)
            .then_with(|| b.score.total_cmp(&a.score))
            .then_with(|| a.word.cmp(b.word))
    });
    for edge in prefix_words.into_iter().take(48) {
        emit(candidate(
            edge,
            CandidateKind::Prefix,
            consumed_units_of(edge.end),
        ));
    }

    // 5. Single-syllable characters (full-span first, then partial prefix).
    let mut chars: Vec<_> = first.iter().filter(|edge| edge.ids.len() == 1).collect();
    chars.sort_unstable_by(|a, b| {
        (b.end == target_node)
            .cmp(&(a.end == target_node))
            .then_with(|| b.end.cmp(&a.end))
            .then_with(|| b.score.total_cmp(&a.score))
            .then_with(|| a.word.cmp(b.word))
    });
    for edge in chars.into_iter().take(64) {
        emit(candidate(
            edge,
            CandidateKind::Character,
            consumed_units_of(edge.end),
        ));
    }

    results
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
    for (node, edges) in lattice.iter().enumerate() {
        let (earlier, later) = beams.split_at_mut(node + 1);
        if earlier[node].is_empty() {
            continue;
        }
        for (index, edge) in edges.iter().enumerate() {
            if edge.end <= node || edge.end > lattice.len() {
                continue;
            }
            let beam = &mut later[edge.end - node - 1];
            for (path_index, path) in earlier[node].iter().enumerate() {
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
                        previous_node: node,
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

fn candidate(edge: &Edge<'_>, kind: CandidateKind, consumed_units: usize) -> Candidate {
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
            consumed_units,
        },
    }
}

fn whole_sentence(
    lattice: &[Vec<Edge<'_>>],
    beams: &[Vec<Path>],
    final_path: Path,
    consumed_units: usize,
) -> Candidate {
    let mut path = final_path;
    let mut parts = Vec::new();
    loop {
        parts.push(&lattice[path.previous_node][path.edge]);
        if path.previous_node == 0 {
            break;
        }
        path = beams[path.previous_node][path.previous_path];
    }
    if parts.len() == 1 {
        let kind = if parts[0].ids.len() == 1 {
            CandidateKind::Character
        } else {
            CandidateKind::Word
        };
        return candidate(parts[0], kind, consumed_units);
    }
    let text: String = parts.iter().rev().map(|edge| edge.word).collect();
    let ids: Vec<_> = parts
        .iter()
        .rev()
        .flat_map(|edge| edge.ids.iter().copied())
        .collect();
    let consumed_syllables = ids.len();
    Candidate {
        text,
        pinyin: pinyin_text(ids.iter().copied()),
        score: final_path.score,
        kind: CandidateKind::WholeSentence,
        consumed_syllables,
        pinned: false,
        segment: CommittedSegment {
            text: String::new(),
            syllables: ids,
            last_static_id: parts[0].static_id,
            consumed_units,
        },
    }
}
