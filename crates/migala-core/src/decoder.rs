use std::{
    collections::{HashMap, HashSet},
    ops::Range,
};

use crate::{
    acronym::LexiconAux,
    dictionary::{log_probability, StaticDictionary},
    english,
    full_pinyin::{build_qwerty_dag, build_t9_quanpin_dag, char_to_t9, SyllableEdge},
    fuzzy::FuzzyConfig,
    session::{CommittedSegment, InputMode},
    user_dict::{now, pinyin_text},
    Candidate, CandidateKind, InputSession, PinyinCandidate, Result, ShuangpinScheme, SyllableId,
    UserWord,
};

const BEAM: usize = 32;
const MAX_TRANSITIONS_PER_PREDECESSOR: usize = 3;
const CANDIDATE_LIMIT: usize = 320;
const MAX_WHOLE_SENTENCES: usize = 8;
const MAX_WORD_DEPTH: usize = 8;
const MAX_EDGES_PER_SPAN: usize = 64;
const MAX_SINGLE_CHAR_EDGES: usize = 256;
const HETEROPHONE_DIVERSITY_WINDOW: f32 = 2.65;
const MAX_DISTINCT_PINYINS: usize = 3; // Up to 3 distinct readings guaranteed in Pass 1

// Calibrated so high-frequency 2-char sequences beat obscure 120k tail words (freq <= 10),
// while genuine multi-char words and bigram collocations remain strongly favored.
const WORD_PENALTY: f32 = 1.25;
const BIGRAM_WEIGHT: f32 = 0.55;
const UNSEEN_BIGRAM: f32 = -2.6;
const SEEN_BIGRAM_FLOOR: f32 = UNSEEN_BIGRAM + 0.6;
const LONG_WORD_ISOLATED_CHAR_PENALTY: f32 = 2.8;
const RARE_WORD_THRESHOLD: f32 = -14.6;
const RARE_WORD_SLOPE: f32 = 0.75;
const PREFIX_EDGE_PENALTY: f32 = 2.2;
const COMPETING_SINGLE_PREFIX_PENALTY: f32 = 6.5;
const TYPO_EDGE_PENALTY: f32 = 2.35;

pub(crate) type UserCache = HashMap<SyllableId, Vec<(UserWord, Vec<SyllableId>)>>;

struct Edge<'a> {
    word: &'a str,
    ids: Vec<SyllableId>,
    end: usize,
    static_id: Option<u32>,
    score: f32,
    pinned: bool,
    corrected: bool,
    user_boosted: bool,
}

#[derive(Clone, Copy, Default)]
struct Path {
    score: f32,
    previous_node: usize,
    previous_path: usize,
    edge: usize,
    previous: PreviousWord,
    last_len: u8,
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
    aux: &LexiconAux,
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
            let default_pos = session
                .span_locks
                .iter()
                .map(|&(_, end, _)| end)
                .max()
                .unwrap_or(0);
            let filter_pos = session
                .focus_slot
                .or(Some(default_pos))
                .filter(|&p| p < dag.len())
                .or_else(|| session.span_locks.last().map(|&(start, _, _)| start));
            let (mut results, pinyin) = decode_dag(
                &dag,
                dictionary,
                user_cache,
                previous,
                session.fuzzy,
                filter_pos,
                None,
            )?;
            if session.span_locks.is_empty() && session.boundaries.is_empty() {
                inject_t9_super_jianpin(&session.digits, dictionary, aux, user_cache, &mut results);
            }
            inject_t9_english(&session.digits, false, &mut results);
            Ok((results, pinyin))
        }
        InputMode::QwertyQuanpin => {
            let dag = build_qwerty_dag(&session.letters, &session.boundaries, &session.span_locks);
            let default_pos = session
                .span_locks
                .iter()
                .map(|&(_, end, _)| end)
                .max()
                .unwrap_or(0);
            let filter_pos = session
                .focus_slot
                .or(Some(default_pos))
                .filter(|&p| p < dag.len())
                .or_else(|| session.span_locks.last().map(|&(start, _, _)| start));
            let (mut results, pinyin) = decode_dag(
                &dag,
                dictionary,
                user_cache,
                previous,
                session.fuzzy,
                filter_pos,
                Some((&session.letters, &session.boundaries, &session.span_locks)),
            )?;
            if session.span_locks.is_empty() && session.boundaries.is_empty() {
                inject_qwerty_super_jianpin(
                    &session.letters,
                    dictionary,
                    aux,
                    user_cache,
                    &mut results,
                );
            }
            inject_qwerty_english(&session.letters, &session.raw_letters, &mut results);
            Ok((results, pinyin))
        }
    }
}

fn expand_slot_syllables(base: &[SyllableId], fuzzy: FuzzyConfig) -> Vec<(SyllableId, f32)> {
    if fuzzy.is_empty() {
        return base.iter().map(|&id| (id, 0.0)).collect();
    }
    let mut map: HashMap<SyllableId, f32> = HashMap::with_capacity(base.len() * 2);
    let mut order: Vec<SyllableId> = Vec::with_capacity(base.len() * 2);
    for &id in base {
        for (fid, pen) in fuzzy.expand_with_penalty(id, FuzzyConfig::SHUANGPIN_PENALTY) {
            if let Some(existing) = map.get_mut(&fid) {
                if pen < *existing {
                    *existing = pen;
                }
            } else {
                map.insert(fid, pen);
                order.push(fid);
            }
        }
    }
    order.into_iter().map(|id| (id, map[&id])).collect()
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
    let slots: Vec<Vec<(SyllableId, f32)>> = session
        .digits
        .chunks(2)
        .enumerate()
        .map(|(slot, pair)| {
            if let Some(&(_, id)) = session.locks.iter().find(|(index, _)| *index == slot) {
                return vec![(id, 0.0)];
            }
            let base = session
                .pair(slot)
                .map_or_else(|| scheme.prefix(pair[0]), |pair| scheme.decode(pair));
            expand_slot_syllables(base, session.fuzzy)
        })
        .collect();

    let completed = session.digits.len() / 2;
    // Never return None when completed >= 1: even when all slots are locked, keep the
    // focused or last completed slot active so the left pinyin column never disappears
    // and the user can always re-select/change a locked syllable!
    let filter_slot = session
        .focus_slot
        .filter(|&s| s < completed)
        .or_else(|| {
            (0..completed).find(|slot| !session.locks.iter().any(|(index, _)| index == slot))
        })
        .or_else(|| completed.checked_sub(1));

    let current_time = now();
    let has_odd_tail = session.digits.len() % 2 == 1;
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
            0.0,
            0..dictionary.len(),
            size == 1,
            has_odd_tail && end_limit == size,
            &mut edges,
        );
        if !user_cache.is_empty() {
            let mut states = HashMap::new();
            for &(id, _) in &allowed[0] {
                for (word, ids) in user_cache.get(&id).into_iter().flatten() {
                    if ids.len() > allowed.len() {
                        continue;
                    }
                    let penalty = ids.iter().zip(allowed).try_fold(0.0, |sum, (wid, slot)| {
                        slot.iter()
                            .find(|(sid, _)| sid == wid)
                            .map(|(_, penalty)| sum + penalty)
                    });
                    if let Some(penalty) = penalty {
                        states.insert(
                            (word.word.as_str(), start + ids.len(), ids.clone()),
                            (word, penalty, false),
                        );
                    }
                }
            }
            apply_user_states(&mut edges, states, dictionary, current_time);
        }
        let is_odd_tail_node = has_odd_tail && start + 1 == size;
        dedup_and_trim_shuangpin_edges(&mut edges, start == 0, size == 1, is_odd_tail_node);
        lattice.push(edges);
    }
    let beams = viterbi(&lattice, dictionary, previous, true);
    let pinyin_candidates = filter_slot.map_or_else(Vec::new, |slot| {
        let locked_id = session
            .locks
            .iter()
            .find(|(idx, _)| *idx == slot)
            .map(|&(_, id)| id);
        // Always enumerate ALL valid syllables for `slot` (even if locked) so user can re-pick!
        let all_for_slot = session
            .pair(slot)
            .map(|p| expand_slot_syllables(scheme.decode(p), session.fuzzy))
            .unwrap_or_else(|| slots[slot].clone());
        let mut ranked: Vec<_> = all_for_slot
            .iter()
            .map(|&(id, fuz_pen)| {
                let mut score = lattice[slot]
                    .iter()
                    .filter(|edge| edge.ids.first() == Some(&id))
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
                if score.is_none() {
                    // Fallback character unigram check when `slot` was locked to a different syllable
                    let r = dictionary.advance(0..dictionary.len(), 0, id);
                    let exact_end = dictionary.exact_end(r.clone(), 1);
                    score = dictionary
                        .range(r.start..exact_end)
                        .next()
                        .map(|e| calibrated_static_score(e.frequency, 1) - fuz_pen);
                }
                if locked_id == Some(id) {
                    score = Some(score.unwrap_or(0.0) + 1000.0);
                }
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
    let mut results = collect_candidates(&lattice, &beams, size, user_cache, |node_end| {
        (node_end * 2).min(session.digits.len())
    });
    promote_shuangpin_per_char_selection(session, dictionary, user_cache, size, &mut results);
    inject_t9_english(&session.digits, true, &mut results);
    Ok((results, pinyin_candidates))
}

/// Keep complete candidates first by default, but surface partial selections immediately when
/// the first syllable is locked. Editing a later syllable still offers in-place substitutions.
fn promote_shuangpin_per_char_selection(
    session: &InputSession,
    dictionary: &StaticDictionary,
    user_cache: &UserCache,
    size: usize,
    results: &mut Vec<Candidate>,
) {
    if size < 2 || results.is_empty() {
        return;
    }
    let total_units = session.digits.len();
    let completed = total_units / 2;

    // Part A: If user actively focused or locked a non-zero completed slot `k > 0` on a 3+ syllable
    // phrase (or an OOV 2-char name with < 3 real dictionary words), generate in-place single-char
    // substitutions AFTER real dictionary words so real 2-char words (`知识/只是/指示/直视`) are never
    // displaced by synthetic character splices (`知是/知时`)!
    let real_dict_words = results
        .iter()
        .filter(|c| c.segment.consumed_units == total_units && c.kind == CandidateKind::Word)
        .count();
    let edited_later_slot = session
        .last_edited_slot
        .or(session.focus_slot)
        .filter(|&k| k > 0 && k < completed);
    if let Some(target_k) = edited_later_slot.filter(|_| size >= 3 || real_dict_words < 3) {
        if let Some(base) = results
            .iter()
            .find(|c| {
                c.segment.consumed_units == total_units
                    && c.segment.syllables.len() == size
                    && c.text.chars().count() == size
            })
            .cloned()
        {
            let target_syl = session
                .locks
                .iter()
                .find(|&&(idx, _)| idx == target_k)
                .map(|&(_, id)| id)
                .unwrap_or(base.segment.syllables[target_k]);
            let base_chars: Vec<char> = base.text.chars().collect();
            let r = dictionary.advance(0..dictionary.len(), 0, target_syl);
            let exact_end = dictionary.exact_end(r.clone(), 1);
            let mut variants: Vec<Candidate> = Vec::new();
            for entry in dictionary.range(r.start..exact_end).take(8) {
                let mut entry_chars = entry.word.chars();
                let (Some(rep_ch), None) = (entry_chars.next(), entry_chars.next()) else {
                    continue;
                };
                if rep_ch == base_chars[target_k] {
                    continue;
                }
                let py_single = target_syl.spelling();
                if is_user_blocked(user_cache, target_syl, entry.word, py_single) {
                    continue;
                }
                let mut new_chars = base_chars.clone();
                new_chars[target_k] = rep_ch;
                let new_text: String = new_chars.into_iter().collect();
                let mut new_syls = base.segment.syllables.clone();
                new_syls[target_k] = target_syl;
                let new_py = pinyin_text(new_syls.iter().copied());
                variants.push(Candidate {
                    text: new_text,
                    pinyin: new_py,
                    score: base.score - 0.5,
                    kind: CandidateKind::WholeSentence,
                    consumed_syllables: size,
                    pinned: false,
                    corrected: false,
                    user_boosted: false,
                    segment: CommittedSegment {
                        text: String::new(),
                        syllables: new_syls,
                        last_static_id: None,
                        consumed_units: total_units,
                    },
                });
                if variants.len() >= 4 {
                    break;
                }
            }
            let insert_base = real_dict_words.clamp(1, 3);
            let mut inserted = 0usize;
            for var in variants {
                if results.iter().any(|c| c.text == var.text) {
                    continue;
                }
                let pos = (insert_base + inserted).min(results.len());
                results.insert(pos, var);
                inserted += 1;
            }
        }
    }

    // Part B: Surface prefix words & 1st-syllable single characters right behind the top full-span
    // candidates so progressive selection is always reachable without burying real 2-char words!
    let slot0_explicit = session.last_edited_slot == Some(0)
        || (session.locks.len() == 1 && session.locks[0].0 == 0);
    if size < 2 {
        return;
    }

    let keep_full = if edited_later_slot.is_some() {
        if size == 2 {
            8
        } else {
            5
        }
    } else if slot0_explicit {
        2
    } else {
        8
    };
    let mut head: Vec<Candidate> = Vec::with_capacity(results.len());
    let mut deferred_full: Vec<Candidate> = Vec::new();
    let mut prefixes: Vec<Candidate> = Vec::new();
    let mut singles: Vec<Candidate> = Vec::new();
    let mut others: Vec<Candidate> = Vec::new();

    for cand in results.drain(..) {
        if cand.pinned && head.len() < 4 {
            head.push(cand);
        } else if cand.segment.consumed_units == total_units {
            if head.len() < keep_full {
                head.push(cand);
            } else {
                deferred_full.push(cand);
            }
        } else if cand.kind == CandidateKind::Prefix {
            prefixes.push(cand);
        } else if cand.kind == CandidateKind::Character {
            singles.push(cand);
        } else {
            others.push(cand);
        }
    }

    results.extend(head);
    if slot0_explicit {
        // User explicitly locked/focused ONLY syllable 0 -> put top 4 single chars + top 2 prefixes next!
        let take_singles = singles.len().min(4);
        results.extend(singles.drain(..take_singles));
        let take_prefixes = prefixes.len().min(2);
        results.extend(prefixes.drain(..take_prefixes));
    } else if size == 2 {
        // Two syllables: promote three first-character choices after the full-span head.
        let take_singles = singles.len().min(3);
        results.extend(singles.drain(..take_singles));
    } else {
        // Longer input: promote two prefix phrases and three first-character choices.
        let take_prefixes = prefixes.len().min(2);
        results.extend(prefixes.drain(..take_prefixes));
        let take_singles = singles.len().min(3);
        results.extend(singles.drain(..take_singles));
    }
    // Keep remaining full-span candidates, prefixes, and characters accessible in expanded grid
    results.extend(deferred_full);
    results.extend(prefixes);
    results.extend(singles);
    results.extend(others);
}

#[allow(clippy::type_complexity)]
fn decode_dag(
    dag: &[Vec<SyllableEdge>],
    dictionary: &StaticDictionary,
    user_cache: &UserCache,
    previous: PreviousWord,
    fuzzy: FuzzyConfig,
    filter_pos: Option<usize>,
    qwerty_mixed: Option<(&str, &[usize], &[(usize, usize, SyllableId)])>,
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
                fuzzy,
                start,
                0,
                0..dictionary.len(),
                0.0,
                false,
                &mut edges,
            );
            if !user_cache.is_empty() {
                let mut seen_first = HashSet::new();
                let mut states = MatchedUserStates::new();
                for &first_edge in &dag[start] {
                    for (fid, fuz_pen) in fuzzy.expand(first_edge.id) {
                        if !seen_first.insert(fid) {
                            continue;
                        }
                        let Some(rows) = user_cache.get(&fid) else {
                            continue;
                        };
                        for (word, ids) in rows {
                            let mut matches = Vec::new();
                            match_user_path(
                                dag,
                                fuzzy,
                                start,
                                ids,
                                fuz_pen,
                                first_edge.corrected,
                                &mut matches,
                            );
                            for (end_pos, penalty, corr) in matches {
                                let key = (word.word.as_str(), end_pos, ids.clone());
                                states
                                    .entry(key)
                                    .and_modify(|existing| {
                                        if penalty < existing.1 {
                                            existing.1 = penalty;
                                            existing.2 = corr;
                                        }
                                    })
                                    .or_insert((word, penalty, corr));
                            }
                        }
                    }
                }
                apply_user_states(&mut edges, states, dictionary, current_time);
            }
        }
        // Inline English edges for seamless Chinese+English mixed sentences (e.g. `lianjiewifi` -> `连接WiFi`)
        if let Some((letters, boundaries, span_locks)) = qwerty_mixed {
            let locked_here = span_locks
                .iter()
                .any(|&(ls, le, _)| start >= ls && start < le);
            if !locked_here {
                for (len, eng) in english::inline_matches(&letters[start..], start == 0) {
                    let end = start + len;
                    let crosses_boundary = boundaries.iter().any(|&b| b > start && b < end);
                    let crosses_lock = span_locks.iter().any(|&(ls, _, _)| ls > start && ls < end);
                    if !crosses_boundary && !crosses_lock {
                        edges.push(Edge {
                            word: eng.display,
                            ids: Vec::new(),
                            end,
                            static_id: None,
                            score: eng.score,
                            pinned: false,
                            corrected: false,
                            user_boosted: false,
                        });
                    }
                }
            }
        }
        if !edges.is_empty() {
            dedup_and_trim_edges(&mut edges, start == 0);
        }
        lattice.push(edges);
    }

    let beams = viterbi(&lattice, dictionary, previous, false);
    let pinyin_candidates = filter_pos
        .filter(|&pos| pos < n)
        .map_or_else(Vec::new, |pos| {
            rank_dag_pinyin(dag, &lattice, &beams, pos, n)
        });
    let mut results = collect_candidates(&lattice, &beams, n, user_cache, |node_end| node_end);
    promote_dag_per_char_selection(&mut results, n);
    Ok((results, pinyin_candidates))
}

/// Ensures multi-syllable `T9Quanpin` and `QwertyQuanpin` compositions always surface prefix phrases
/// and 1st-syllable single characters right after the top 4 full-span candidates so progressive
/// character-by-character selection (`分段选词`) never requires scrolling past 50+ full sentences.
fn promote_dag_per_char_selection(results: &mut Vec<Candidate>, total_units: usize) {
    if total_units < 2 || results.len() <= 6 {
        return;
    }
    let has_exact_full_single = results.iter().take(4).any(|c| {
        c.segment.consumed_units == total_units
            && c.consumed_syllables == 1
            && c.kind == CandidateKind::Character
            && !c.corrected
    });
    if has_exact_full_single {
        return;
    }

    let keep_full = 4usize;
    let mut head: Vec<Candidate> = Vec::with_capacity(results.len());
    let mut deferred_full: Vec<Candidate> = Vec::new();
    let mut prefixes: Vec<Candidate> = Vec::new();
    let mut singles: Vec<Candidate> = Vec::new();
    let mut others: Vec<Candidate> = Vec::new();

    for cand in results.drain(..) {
        if cand.pinned && head.len() < 5 {
            head.push(cand);
        } else if cand.segment.consumed_units == total_units {
            if head.len() < keep_full {
                head.push(cand);
            } else {
                deferred_full.push(cand);
            }
        } else if cand.kind == CandidateKind::Prefix {
            prefixes.push(cand);
        } else if cand.kind == CandidateKind::Character {
            singles.push(cand);
        } else {
            others.push(cand);
        }
    }

    results.extend(head);
    let take_prefixes = prefixes.len().min(2);
    results.extend(prefixes.drain(..take_prefixes));
    let take_singles = singles.len().min(4);
    results.extend(singles.drain(..take_singles));
    results.extend(deferred_full);
    results.extend(prefixes);
    results.extend(singles);
    results.extend(others);
}

fn inject_t9_english(digits: &[u8], shuangpin: bool, results: &mut Vec<Candidate>) {
    if shuangpin && digits.len() < 4 {
        return;
    }
    let matches = english::t9_matches(digits);
    if matches.is_empty() {
        return;
    }
    let total = digits.len();
    let full_span = results
        .iter()
        .take_while(|c| c.segment.consumed_units == total)
        .count();
    let insert_at = if shuangpin {
        full_span.clamp(5, 8).min(results.len())
    } else {
        full_span.min(3)
    };
    for (offset, eng) in matches.into_iter().enumerate() {
        if results
            .iter()
            .any(|c| c.text.eq_ignore_ascii_case(eng.display))
        {
            continue;
        }
        let cand = Candidate {
            text: eng.display.to_owned(),
            pinyin: eng.lower.to_owned(),
            score: eng.score,
            kind: CandidateKind::Word,
            consumed_syllables: total.div_ceil(2).max(1),
            pinned: false,
            corrected: false,
            user_boosted: false,
            segment: CommittedSegment {
                text: String::new(),
                syllables: Vec::new(),
                last_static_id: None,
                consumed_units: total,
            },
        };
        let pos = (insert_at + offset).min(results.len());
        results.insert(pos, cand);
    }
}

fn is_user_blocked(user_cache: &UserCache, first: SyllableId, word: &str, pinyin: &str) -> bool {
    user_cache.get(&first).is_some_and(|rows| {
        rows.iter()
            .any(|(uw, _)| uw.blocked && uw.word == word && uw.pinyin == pinyin)
    })
}

fn inject_qwerty_super_jianpin(
    letters: &str,
    dictionary: &StaticDictionary,
    aux: &LexiconAux,
    user_cache: &UserCache,
    results: &mut Vec<Candidate>,
) {
    let total = letters.len();
    if !(2..=12).contains(&total) {
        return;
    }

    let mut extras: Vec<Candidate> = Vec::new();

    // 1. UserDict personal multi-syllable acronym matches
    if !user_cache.is_empty() {
        for rows in user_cache.values() {
            for (uw, ids) in rows {
                if uw.blocked || (uw.frequency == 0 && !uw.pinned) || ids.len() < 2 {
                    continue;
                }
                if ids.len() == total
                    && ids
                        .iter()
                        .zip(letters.as_bytes().iter())
                        .all(|(sid, &ch)| sid.spelling().as_bytes().first() == Some(&ch))
                {
                    extras.push(Candidate {
                        text: uw.word.clone(),
                        pinyin: uw.pinyin.clone(),
                        score: -6.5 + uw.user_boost(now()),
                        kind: CandidateKind::Word,
                        consumed_syllables: ids.len(),
                        pinned: uw.pinned,
                        corrected: false,
                        user_boosted: true,
                        segment: CommittedSegment {
                            text: String::new(),
                            syllables: ids.clone(),
                            last_static_id: None,
                            consumed_units: total,
                        },
                    });
                }
            }
        }
    }

    // 2. StaticDictionary O(1) Super Jianpin index (`aq` -> 安全, `da` -> 答案, `ylsf` -> 一路顺风)
    for &id in aux.qwerty_ids(letters) {
        let Some(entry) = dictionary.entry(id as usize) else {
            continue;
        };
        let syls: Vec<SyllableId> = entry.syllables().collect();
        let Some(&first_syl) = syls.first() else {
            continue;
        };
        let py = pinyin_text(syls.iter().copied());
        if is_user_blocked(user_cache, first_syl, entry.word, &py) {
            continue;
        }
        extras.push(Candidate {
            text: entry.word.to_owned(),
            pinyin: py,
            score: calibrated_static_score(entry.frequency, syls.len()) - 1.2,
            kind: CandidateKind::Word,
            consumed_syllables: syls.len(),
            pinned: false,
            corrected: false,
            user_boosted: false,
            segment: CommittedSegment {
                text: String::new(),
                syllables: syls,
                last_static_id: Some(entry.id),
                consumed_units: total,
            },
        });
    }

    if extras.is_empty() {
        return;
    }

    // Keep genuine exact full-pinyin head:
    // - 2-letter syllable (e.g. `da` -> `#1 大, #2 打`, then `#3 答案`)
    // - 3+ letter exact single syllable (e.g. `shi`, `shan`, `zhang` -> preserve top 6 single chars!)
    let exact_single_front = results
        .iter()
        .take_while(|c| {
            c.segment.consumed_units == total
                && !c.corrected
                && c.consumed_syllables == 1
                && c.kind == CandidateKind::Character
        })
        .count();
    let exact_front = results
        .iter()
        .take_while(|c| {
            c.segment.consumed_units == total && !c.corrected && c.consumed_syllables < total
        })
        .count();
    let (insert_base, max_inject) = if exact_single_front > 0 {
        if total <= 2 {
            (exact_single_front.min(2), 2usize)
        } else {
            (exact_single_front.min(6), 3usize)
        }
    } else {
        (exact_front.min(2), 4usize)
    };

    let mut inserted = 0usize;
    for cand in extras {
        let target_pos = insert_base + inserted;
        if let Some(existing_idx) = results.iter().position(|existing| {
            existing.text == cand.text && existing.segment.consumed_units == total
        }) {
            if existing_idx <= target_pos {
                inserted += 1;
                if inserted >= max_inject {
                    break;
                }
                continue;
            }
            results.remove(existing_idx);
        }
        let pos = target_pos.min(results.len());
        results.insert(pos, cand);
        inserted += 1;
        if inserted >= max_inject {
            break;
        }
    }
}

fn inject_t9_super_jianpin(
    digits: &[u8],
    dictionary: &StaticDictionary,
    aux: &LexiconAux,
    user_cache: &UserCache,
    results: &mut Vec<Candidate>,
) {
    let total = digits.len();
    if !(2..=12).contains(&total) || digits.iter().any(|&d| !(2..=9).contains(&d)) {
        return;
    }

    let mut extras: Vec<Candidate> = Vec::new();

    // 1. UserDict multi-syllable T9 acronym matches
    if !user_cache.is_empty() {
        for rows in user_cache.values() {
            for (uw, ids) in rows {
                if uw.blocked
                    || (uw.frequency == 0 && !uw.pinned)
                    || ids.len() != total
                    || total < 2
                {
                    continue;
                }
                if ids
                    .iter()
                    .zip(digits.iter())
                    .all(|(sid, &d)| sid.spelling().chars().next().and_then(char_to_t9) == Some(d))
                {
                    extras.push(Candidate {
                        text: uw.word.clone(),
                        pinyin: uw.pinyin.clone(),
                        score: -6.5 + uw.user_boost(now()),
                        kind: CandidateKind::Word,
                        consumed_syllables: ids.len(),
                        pinned: uw.pinned,
                        corrected: false,
                        user_boosted: true,
                        segment: CommittedSegment {
                            text: String::new(),
                            syllables: ids.clone(),
                            last_static_id: None,
                            consumed_units: total,
                        },
                    });
                }
            }
        }
    }

    // 2. StaticDictionary O(1) T9 Super Jianpin index (`9573` -> 一路顺风, `2497` -> 不好意思, `7496` -> 人工智能)
    for &id in aux.t9_ids(digits) {
        let Some(entry) = dictionary.entry(id as usize) else {
            continue;
        };
        let syls: Vec<SyllableId> = entry.syllables().collect();
        let Some(&first_syl) = syls.first() else {
            continue;
        };
        let py = pinyin_text(syls.iter().copied());
        if is_user_blocked(user_cache, first_syl, entry.word, &py) {
            continue;
        }
        extras.push(Candidate {
            text: entry.word.to_owned(),
            pinyin: py,
            score: calibrated_static_score(entry.frequency, syls.len()) - 1.2,
            kind: CandidateKind::Word,
            consumed_syllables: syls.len(),
            pinned: false,
            corrected: false,
            user_boosted: false,
            segment: CommittedSegment {
                text: String::new(),
                syllables: syls,
                last_static_id: Some(entry.id),
                consumed_units: total,
            },
        });
    }

    if extras.is_empty() {
        return;
    }

    // Preserve genuine single-syllable & lexical full-pinyin matches:
    // - 3+ digit exact single syllable (e.g. `744` shi, `94664` zhong, `4664` gong) keeps top 6 single chars first!
    // - Pure multi-syllable T9 acronym (e.g. `9573` 一路顺风, `2497` 不好意思, `7777` 实事求是) lands at #1..#2!
    let exact_single_front = results
        .iter()
        .take_while(|c| {
            c.segment.consumed_units == total
                && !c.corrected
                && c.consumed_syllables == 1
                && c.kind == CandidateKind::Character
        })
        .count();
    let (insert_base, max_inject) = if exact_single_front > 0 {
        if total <= 2 {
            (exact_single_front.min(3), 3usize)
        } else {
            (exact_single_front.min(6), 3usize)
        }
    } else {
        let exact_lexical_front = results
            .iter()
            .take_while(|c| {
                c.segment.consumed_units == total
                    && c.consumed_syllables.saturating_mul(2) <= total
                    && matches!(c.kind, CandidateKind::Character | CandidateKind::Word)
            })
            .count()
            .min(2);
        (exact_lexical_front, 5usize)
    };

    let mut inserted = 0usize;
    for cand in extras {
        let target_pos = insert_base + inserted;
        if let Some(existing_idx) = results.iter().position(|existing| {
            existing.text == cand.text && existing.segment.consumed_units == total
        }) {
            if existing_idx <= target_pos {
                inserted += 1;
                if inserted >= max_inject {
                    break;
                }
                continue;
            }
            results.remove(existing_idx);
        }
        let pos = target_pos.min(results.len());
        results.insert(pos, cand);
        inserted += 1;
        if inserted >= max_inject {
            break;
        }
    }
}

fn inject_qwerty_english(letters: &str, raw_letters: &str, results: &mut Vec<Candidate>) {
    if letters.is_empty() {
        return;
    }
    let total = letters.len();
    let has_upper = raw_letters.chars().any(|c| c.is_ascii_uppercase());

    // 1. If user explicitly used uppercase (e.g. "iPhone", "WiFi", "Orca"), place exact raw_letters at #1!
    if has_upper && !results.iter().any(|c| c.text == raw_letters) {
        let cand = Candidate {
            text: raw_letters.to_owned(),
            pinyin: letters.to_owned(),
            score: -2.0,
            kind: CandidateKind::Word,
            consumed_syllables: 1,
            pinned: false,
            corrected: false,
            user_boosted: false,
            segment: CommittedSegment {
                text: String::new(),
                syllables: Vec::new(),
                last_static_id: None,
                consumed_units: total,
            },
        };
        results.insert(0, cand);
    }

    // 2. Prefix completions for common English words (e.g. `iph` -> `iPhone`, `and` -> `Android`)
    let completions = english::prefix_completions(letters);
    let full_span_end = results
        .iter()
        .take_while(|c| c.segment.consumed_units == total)
        .count()
        .min(4);
    for (idx, eng) in completions.into_iter().enumerate() {
        if results
            .iter()
            .any(|c| c.text.eq_ignore_ascii_case(eng.display))
        {
            continue;
        }
        // Prefix completion commits the full English word while consuming all typed letters.
        let cand = Candidate {
            text: eng.display.to_owned(),
            pinyin: eng.lower.to_owned(),
            score: eng.score - 1.5,
            kind: CandidateKind::Word,
            consumed_syllables: 1,
            pinned: false,
            corrected: false,
            user_boosted: false,
            segment: CommittedSegment {
                text: String::new(),
                syllables: Vec::new(),
                last_static_id: None,
                consumed_units: total,
            },
        };
        let pos = (full_span_end + idx).min(results.len());
        results.insert(pos, cand);
    }

    // 3. Always offer raw ASCII pass-through (if >= 2 letters and not already present) so any English word
    //    can be committed in 1 tap without switching keyboards!
    if raw_letters.len() >= 2 && !results.iter().any(|c| c.text == raw_letters) {
        let pos = results
            .iter()
            .take_while(|c| c.segment.consumed_units == total)
            .count()
            .min(5)
            .min(results.len());
        results.insert(
            pos,
            Candidate {
                text: raw_letters.to_owned(),
                pinyin: letters.to_owned(),
                score: -16.0,
                kind: CandidateKind::Extension,
                consumed_syllables: 1,
                pinned: false,
                corrected: false,
                user_boosted: false,
                segment: CommittedSegment {
                    text: String::new(),
                    syllables: Vec::new(),
                    last_static_id: None,
                    consumed_units: total,
                },
            },
        );
    }
}

fn match_user_path(
    dag: &[Vec<SyllableEdge>],
    fuzzy: FuzzyConfig,
    pos: usize,
    remaining: &[SyllableId],
    penalty: f32,
    corrected: bool,
    out: &mut Vec<(usize, f32, bool)>,
) {
    let Some((&target, rest)) = remaining.split_first() else {
        out.push((pos, penalty, corrected));
        return;
    };
    if pos >= dag.len() {
        return;
    }
    for edge in &dag[pos] {
        for (fid, fuz_pen) in fuzzy.expand(edge.id) {
            if fid == target {
                let edge_pen = if edge.corrected {
                    TYPO_EDGE_PENALTY
                } else if edge.exact {
                    0.0
                } else {
                    PREFIX_EDGE_PENALTY
                };
                match_user_path(
                    dag,
                    fuzzy,
                    edge.end,
                    rest,
                    penalty + edge_pen + fuz_pen,
                    corrected || edge.corrected,
                    out,
                );
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn static_dag_edges<'a>(
    dictionary: &'a StaticDictionary,
    dag: &[Vec<SyllableEdge>],
    fuzzy: FuzzyConfig,
    pos: usize,
    depth: usize,
    range: Range<usize>,
    penalty: f32,
    corrected: bool,
    edges: &mut Vec<Edge<'a>>,
) {
    if pos >= dag.len() || depth >= MAX_WORD_DEPTH {
        return;
    }
    let has_exact_full_span = pos == 0
        && dag[0]
            .iter()
            .any(|e| e.end == dag.len() && e.exact && !e.corrected);
    for edge in &dag[pos] {
        let base_edge_pen = if edge.corrected {
            TYPO_EDGE_PENALTY
        } else if edge.exact {
            0.0
        } else if pos == 0 && edge.end == dag.len() && has_exact_full_span {
            COMPETING_SINGLE_PREFIX_PENALTY
        } else {
            PREFIX_EDGE_PENALTY
        };
        let next_corr = corrected || edge.corrected;
        for (fid, fuz_pen) in fuzzy.expand(edge.id) {
            let next = dictionary.advance(range.clone(), depth, fid);
            if next.is_empty() {
                continue;
            }
            let next_penalty = penalty + base_edge_pen + fuz_pen;
            let exact_end = dictionary.exact_end(next.clone(), depth + 1);
            let syl_len = depth + 1;
            let entry_cap =
                if pos == 0 && depth == 0 && edge.exact && !edge.corrected && fuz_pen == 0.0 {
                    MAX_SINGLE_CHAR_EDGES
                } else if edge.exact && !edge.corrected && fuz_pen == 0.0 {
                    64
                } else {
                    16
                };
            for entry in dictionary.range(next.start..exact_end).take(entry_cap) {
                edges.push(Edge {
                    word: entry.word,
                    ids: entry.syllables().collect(),
                    end: edge.end,
                    static_id: Some(entry.id),
                    score: calibrated_static_score(entry.frequency, syl_len) - next_penalty,
                    pinned: false,
                    corrected: next_corr,
                    user_boosted: false,
                });
            }
            if exact_end < next.end && edge.end < dag.len() {
                static_dag_edges(
                    dictionary,
                    dag,
                    fuzzy,
                    edge.end,
                    depth + 1,
                    exact_end..next.end,
                    next_penalty,
                    next_corr,
                    edges,
                );
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn static_shuangpin_edges<'a>(
    dictionary: &'a StaticDictionary,
    slots: &[Vec<(SyllableId, f32)>],
    start_slot: usize,
    depth: usize,
    penalty: f32,
    range: Range<usize>,
    single_syllable_input: bool,
    has_odd_tail_in_span: bool,
    edges: &mut Vec<Edge<'a>>,
) {
    if depth >= MAX_WORD_DEPTH {
        return;
    }
    let Some((slot, rest)) = slots.split_first() else {
        return;
    };
    let reaches_odd_tail = has_odd_tail_in_span && rest.is_empty();
    for &(id, fuz_pen) in slot {
        let next = dictionary.advance(range.clone(), depth, id);
        if next.is_empty() {
            continue;
        }
        let next_pen = penalty + fuz_pen;
        let exact_end = dictionary.exact_end(next.clone(), depth + 1);
        let syl_len = depth + 1;
        let entry_cap = if depth == 0 {
            if start_slot == 0 && single_syllable_input && fuz_pen == 0.0 {
                MAX_SINGLE_CHAR_EDGES
            } else if start_slot == 0 {
                if fuz_pen == 0.0 {
                    64
                } else {
                    16
                }
            } else if reaches_odd_tail {
                if fuz_pen == 0.0 {
                    4
                } else {
                    2
                }
            } else if fuz_pen == 0.0 {
                16
            } else {
                6
            }
        } else if reaches_odd_tail {
            if fuz_pen == 0.0 {
                16
            } else {
                6
            }
        } else if fuz_pen == 0.0 {
            48
        } else {
            12
        };
        for entry in dictionary.range(next.start..exact_end).take(entry_cap) {
            edges.push(Edge {
                word: entry.word,
                ids: entry.syllables().collect(),
                end: start_slot + syl_len,
                static_id: Some(entry.id),
                score: calibrated_static_score(entry.frequency, syl_len) - next_pen,
                pinned: false,
                corrected: false,
                user_boosted: false,
            });
        }
        if exact_end < next.end {
            static_shuangpin_edges(
                dictionary,
                rest,
                start_slot,
                depth + 1,
                next_pen,
                exact_end..next.end,
                single_syllable_input,
                has_odd_tail_in_span,
                edges,
            );
        }
    }
}

type MatchedUserStates<'a> = HashMap<(&'a str, usize, Vec<SyllableId>), (&'a UserWord, f32, bool)>;

fn apply_user_states<'a>(
    edges: &mut Vec<Edge<'a>>,
    mut states: MatchedUserStates<'a>,
    dictionary: &StaticDictionary,
    current_time: i64,
) {
    if states.is_empty() {
        return;
    }
    // Keep the calibration sample independent of user boosts, blocked words, and insert order.
    let mut static_buckets = HashMap::<(usize, usize), Vec<f32>>::new();
    for edge in edges.iter() {
        static_buckets
            .entry((edge.end, edge.ids.len()))
            .or_default()
            .push(edge.score);
    }
    edges.retain_mut(|edge| {
        let Some((state, _, _)) = states.remove(&(edge.word, edge.end, edge.ids.clone())) else {
            return true;
        };
        edge.score += state.mandarin_score_bonus(current_time, f32::INFINITY);
        edge.pinned = state.pinned;
        edge.user_boosted = state.frequency > 0 || state.pinned;
        !state.blocked
    });
    let mut priors = HashMap::new();
    for ((word, end, ids), (state, penalty, corrected)) in states {
        if state.blocked || (state.frequency == 0 && !state.pinned) {
            continue;
        }
        let len = ids.len();
        let bonus = state.mandarin_score_bonus(current_time, f32::INFINITY);
        // A matching static word can be absent from the lattice due to per-reading caps.
        // Keep its real prior and ID instead of treating it as a newly composed phrase.
        let (static_id, score) =
            if let Some(entry) = dictionary.exact(&ids).find(|entry| entry.word == word) {
                (
                    Some(entry.id),
                    calibrated_static_score(entry.frequency, len) + bonus,
                )
            } else {
                let prior = priors.entry((end, len)).or_insert_with(|| {
                    static_buckets.get_mut(&(end, len)).map(|sample| {
                        sample.sort_unstable_by(f32::total_cmp);
                        // Lower quartile of static edges in the same input span and syllable count.
                        // Sparse buckets still leave headroom below the strongest word.
                        sample[(sample.len() - 1) / 4].min(sample[sample.len() - 1] - 2.0)
                    })
                });
                let base = prior.unwrap_or_else(|| {
                    // No same-length static edges: back off to the static per-character path,
                    // accounting for its word boundaries rather than using a length-blind constant.
                    ids.iter()
                        .map(|id| {
                            dictionary
                                .exact(&[*id])
                                .next()
                                .map_or(RARE_WORD_THRESHOLD, |entry| {
                                    calibrated_static_score(entry.frequency, 1)
                                })
                        })
                        .sum::<f32>()
                        - (len - 1) as f32 * (WORD_PENALTY - BIGRAM_WEIGHT * UNSEEN_BIGRAM)
                        - 2.0
                });
                // A singleton bucket or character-path fallback starts 2 points below
                // its reference. Keep at least 0.5 points of headroom even after a
                // correction; the usual two-syllable cap would put it 1 point above.
                let sparse_phrase = len == 2
                    && static_buckets
                        .get(&(end, len))
                        .is_none_or(|sample| sample.len() <= 1);
                // Long free-form compositions must not become high-scoring dictionary edges.
                // Explicit pins are emitted separately and do not depend on this score.
                let max_bonus = if len >= 3 || sparse_phrase { 1.5 } else { 3.0 };
                (
                    None,
                    base + state.mandarin_score_bonus(current_time, max_bonus)
                        - 0.6 * len.saturating_sub(3) as f32,
                )
            };
        edges.push(Edge {
            word,
            ids,
            end,
            static_id,
            score: score - penalty,
            pinned: state.pinned,
            corrected,
            user_boosted: true,
        });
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

fn dedup_and_trim_shuangpin_edges(
    edges: &mut Vec<Edge<'_>>,
    is_start_node: bool,
    is_single_syllable_input: bool,
    is_odd_tail_node: bool,
) {
    if edges.is_empty() {
        return;
    }
    sort_edges(edges);
    let mut seen: HashSet<(&str, usize)> = HashSet::with_capacity(edges.len().min(256));
    let mut per_span: HashMap<usize, usize> = HashMap::new();
    let mut per_syl: HashMap<(usize, SyllableId), usize> = HashMap::new();
    let mut start_singles = 0usize;

    edges.retain(|edge| {
        if !seen.insert((edge.word, edge.end)) {
            return false;
        }
        if edge.pinned || edge.user_boosted {
            return true;
        }
        if is_start_node && is_single_syllable_input {
            if start_singles < MAX_SINGLE_CHAR_EDGES {
                start_singles += 1;
                return true;
            }
            return false;
        }
        let first_syl = edge.ids.first().copied();
        if is_start_node && edge.ids.len() == 1 {
            let syl_cnt = first_syl.map(|s| per_syl.entry((edge.end, s)).or_insert(0));
            if let Some(sc) = syl_cnt {
                if *sc < 4 && start_singles < 128 {
                    *sc += 1;
                    start_singles += 1;
                    return true;
                }
            }
            if start_singles < 96 {
                start_singles += 1;
                return true;
            }
            return false;
        }
        if is_odd_tail_node {
            let span_cnt = per_span.entry(edge.end).or_insert(0);
            if let Some(s) = first_syl {
                let sc = per_syl.entry((edge.end, s)).or_insert(0);
                if *sc < 1 && *span_cnt < 48 {
                    *sc += 1;
                    *span_cnt += 1;
                    return true;
                }
            }
            if *span_cnt < 64 {
                *span_cnt += 1;
                return true;
            }
            return false;
        }

        let span_cnt = per_span.entry(edge.end).or_insert(0);
        if let Some(s) = first_syl {
            let sc = per_syl.entry((edge.end, s)).or_insert(0);
            if *sc < 4 && *span_cnt < 96 {
                *sc += 1;
                *span_cnt += 1;
                return true;
            }
        }
        if *span_cnt < MAX_EDGES_PER_SPAN {
            *span_cnt += 1;
            true
        } else {
            false
        }
    });
}

fn dedup_and_trim_edges(edges: &mut Vec<Edge<'_>>, is_start_node: bool) {
    sort_edges(edges);
    let mut seen = HashSet::new();
    let mut per_span: HashMap<(usize, bool), usize> = HashMap::new();
    edges.retain(|edge| {
        if !seen.insert((edge.word, edge.end)) {
            return false;
        }
        if edge.pinned {
            return true;
        }
        let is_single_start = is_start_node && edge.ids.len() == 1 && !edge.corrected;
        let cap = if is_single_start {
            MAX_SINGLE_CHAR_EDGES
        } else {
            MAX_EDGES_PER_SPAN
        };
        let count = per_span.entry((edge.end, is_single_start)).or_insert(0);
        if *count < cap {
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
    // Prefer exact non-typo syllables at filter_pos; fall back to any outgoing syllable.
    let has_exact = dag[pos].iter().any(|e| e.exact && !e.corrected);
    let mut best_by_id: HashMap<SyllableId, Option<f32>> = HashMap::new();
    for edge in &dag[pos] {
        if has_exact && (!edge.exact || edge.corrected) {
            continue;
        }
        best_by_id.entry(edge.id).or_insert(None);
    }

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

    // 1b. If the entire input matches exact single-syllable characters (e.g. `zhang`, `shan`, `shi`,
    // `94664` zhong, `744` shi), surface the top 8 full-span single characters BEFORE multi-syllable
    // jianpin splits (`zhan+g` 战国, `sha+n` 杀你, `yin+ni` 印尼) so single-character selection is immediate!
    let full_span_chars: Vec<&Edge<'_>> = first
        .iter()
        .filter(|edge| {
            edge.end == target_node && edge.ids.len() == 1 && !edge.corrected && !edge.pinned
        })
        .collect();
    if !full_span_chars.is_empty() {
        for edge in full_span_chars.iter().take(8) {
            if !is_blocked(edge.word, edge.ids[0].spelling(), Some(edge.ids[0])) {
                emit(candidate(
                    edge,
                    CandidateKind::Character,
                    consumed_units_of(edge.end),
                ));
            }
        }
    }

    // 2. Migala3 Pinyin-Diverse Full-Span Pool (up to 8 candidates):
    // Gather top Viterbi full paths + direct full-span words, then ensure diverse pinyin
    // interpretations enter the front pool so heterophone T9 collisions (e.g. `8146`:
    // `zhong guo` / `tong guo` / `shou huo`) are never crowded out by a single pinyin!
    let mut full_pool: Vec<Candidate> = Vec::new();
    let mut pool_texts: HashSet<String> = HashSet::new();
    for &path in &beams[target_node] {
        let whole = whole_sentence(lattice, beams, path, consumed_units_of(target_node));
        if is_blocked(
            &whole.text,
            &whole.pinyin,
            whole.segment.syllables.first().copied(),
        ) {
            continue;
        }
        let is_single_char = whole.consumed_syllables <= 1 && whole.text.chars().count() <= 1;
        if pool_texts.insert(whole.text.clone()) {
            full_pool.push(whole);
            if is_single_char || full_pool.len() >= BEAM {
                break;
            }
        }
    }
    for edge in first
        .iter()
        .filter(|edge| edge.end == target_node && edge.ids.len() >= 2 && !edge.pinned)
        .take(24)
    {
        if pool_texts.insert(edge.word.to_owned()) {
            full_pool.push(candidate(
                edge,
                CandidateKind::Word,
                consumed_units_of(edge.end),
            ));
        }
    }

    let max_whole = if !full_span_chars.is_empty() {
        3usize
    } else {
        MAX_WHOLE_SENTENCES
    };
    if !full_pool.is_empty() {
        let best_score = full_pool[0].score;
        let mut chosen = vec![false; full_pool.len()];
        let mut seen_pinyins: HashSet<String> = HashSet::new();

        // Always keep #1 first
        chosen[0] = true;
        seen_pinyins.insert(full_pool[0].pinyin.clone());
        emit(full_pool[0].clone());
        let mut count = 1usize;

        // First pass: guarantee up to 3 additional plausible heterophone readings (4 total with #1)
        // within HETEROPHONE_DIVERSITY_WINDOW of #1 without letting obscure heterophones jump ahead.
        for (idx, item) in full_pool.iter().enumerate().skip(1) {
            if count >= max_whole || seen_pinyins.len() >= MAX_DISTINCT_PINYINS {
                break;
            }
            if item.score >= best_score - HETEROPHONE_DIVERSITY_WINDOW
                && seen_pinyins.insert(item.pinyin.clone())
            {
                chosen[idx] = true;
                if emit(item.clone()) {
                    count += 1;
                }
            }
        }
        // Second pass: fill remaining slots in score/beam order
        for (idx, item) in full_pool.iter().enumerate().skip(1) {
            if count >= max_whole {
                break;
            }
            if !chosen[idx] {
                chosen[idx] = true;
                if emit(item.clone()) {
                    count += 1;
                }
            }
        }
    }

    // If single-syllable input, emit remaining exact full-span characters BEFORE 48 tail jianpin words!
    if !full_span_chars.is_empty() {
        for edge in full_span_chars.iter().skip(8).take(MAX_SINGLE_CHAR_EDGES) {
            if !is_blocked(edge.word, edge.ids[0].spelling(), Some(edge.ids[0])) {
                emit(candidate(
                    edge,
                    CandidateKind::Character,
                    consumed_units_of(edge.end),
                ));
            }
        }
    }

    // 3. Remaining direct full-span words.
    for edge in first
        .iter()
        .filter(|edge| edge.end == target_node && (edge.ids.len() >= 2 || edge.ids.is_empty()))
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
    for edge in chars.into_iter().take(MAX_SINGLE_CHAR_EDGES) {
        if !is_blocked(edge.word, edge.ids[0].spelling(), Some(edge.ids[0])) {
            emit(candidate(
                edge,
                CandidateKind::Character,
                consumed_units_of(edge.end),
            ));
        }
    }

    results
}

fn is_grammatical_tail_char(word: &str) -> bool {
    matches!(
        word,
        "的" | "了"
            | "吗"
            | "呢"
            | "吧"
            | "啊"
            | "呀"
            | "啦"
            | "呗"
            | "嘛"
            | "着"
            | "过"
            | "们"
            | "儿"
            | "里"
            | "上"
            | "下"
            | "中"
            | "内"
            | "外"
            | "前"
            | "后"
    )
}

fn transition_with_flag(
    dict: &StaticDictionary,
    from: PreviousWord,
    to: Option<u32>,
) -> (f32, bool) {
    match (from, to) {
        (PreviousWord::Word(Some(from)), Some(to)) => match dict.bigram(from, to) {
            Some(w) => (
                BIGRAM_WEIGHT * log_probability(w).max(SEEN_BIGRAM_FLOOR),
                true,
            ),
            None => (BIGRAM_WEIGHT * UNSEEN_BIGRAM, false),
        },
        (PreviousWord::Word(_), _) => (BIGRAM_WEIGHT * UNSEEN_BIGRAM, false),
        (PreviousWord::Start, _) => (0.0, false),
    }
}

fn transition(dict: &StaticDictionary, from: PreviousWord, to: Option<u32>) -> f32 {
    transition_with_flag(dict, from, to).0
}

fn viterbi(
    lattice: &[Vec<Edge<'_>>],
    dict: &StaticDictionary,
    context: PreviousWord,
    shuangpin_diversity: bool,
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
            let edge_len = edge.ids.len().max(1);
            let edge_len_u8 = edge_len.min(u8::MAX as usize) as u8;
            let is_sentence_end = edge.end == lattice.len();
            let beam = &mut later[edge.end - node - 1];
            for (path_index, path) in earlier[node].iter().enumerate() {
                let unigram_score = path.score + edge.score - WORD_PENALTY;
                if beam.len() == BEAM && unigram_score <= beam[BEAM - 1].score {
                    break;
                }
                let (trans_score, matched_bigram) =
                    transition_with_flag(dict, path.previous, edge.static_id);
                let isolated_tail_pen = if shuangpin_diversity
                    && node > 0
                    && is_sentence_end
                    && path.last_len >= 3
                    && edge_len == 1
                    && !matched_bigram
                    && !edge.pinned
                    && !edge.user_boosted
                    && !is_grammatical_tail_char(edge.word)
                {
                    LONG_WORD_ISOLATED_CHAR_PENALTY
                } else {
                    0.0
                };
                let score = unigram_score + trans_score - isolated_tail_pen;
                if beam.len() == BEAM && score <= beam[BEAM - 1].score {
                    continue;
                }
                if shuangpin_diversity && node > 0 {
                    let mut pred_count = 0usize;
                    let mut worst_pred_idx = 0usize;
                    for (bi, existing) in beam.iter().enumerate() {
                        if existing.previous_node == node && existing.previous_path == path_index {
                            pred_count += 1;
                            worst_pred_idx = bi;
                        }
                    }
                    if pred_count >= MAX_TRANSITIONS_PER_PREDECESSOR {
                        if score <= beam[worst_pred_idx].score {
                            continue;
                        }
                        beam.remove(worst_pred_idx);
                    }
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
                        last_len: edge_len_u8,
                    },
                );
            }
        }
    }
    beams
}

fn candidate(edge: &Edge<'_>, kind: CandidateKind, consumed_units: usize) -> Candidate {
    let consumed_syllables = if edge.ids.is_empty() {
        1
    } else {
        edge.ids.len()
    };
    let pinyin = if edge.ids.is_empty() {
        edge.word.to_ascii_lowercase()
    } else {
        pinyin_text(edge.ids.iter().copied())
    };
    Candidate {
        text: edge.word.to_owned(),
        pinyin,
        score: edge.score,
        kind,
        consumed_syllables,
        pinned: edge.pinned,
        corrected: edge.corrected,
        user_boosted: edge.user_boosted,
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
        let mut cand = candidate(parts[0], kind, consumed_units);
        cand.score = final_path.score + WORD_PENALTY;
        return cand;
    }
    let text: String = parts.iter().rev().map(|edge| edge.word).collect();
    let ids: Vec<_> = parts
        .iter()
        .rev()
        .flat_map(|edge| edge.ids.iter().copied())
        .collect();
    let pinyin = parts
        .iter()
        .rev()
        .map(|edge| {
            if edge.ids.is_empty() {
                edge.word.to_ascii_lowercase()
            } else {
                pinyin_text(edge.ids.iter().copied())
            }
        })
        .collect::<Vec<_>>()
        .join(" ");
    let consumed_syllables = parts
        .iter()
        .map(|edge| edge.ids.len().max(1))
        .sum::<usize>();
    let corrected = parts.iter().any(|edge| edge.corrected);
    let user_boosted = parts.iter().all(|edge| edge.user_boosted);
    Candidate {
        text,
        pinyin,
        score: final_path.score,
        kind: CandidateKind::WholeSentence,
        consumed_syllables,
        pinned: false,
        corrected,
        user_boosted,
        segment: CommittedSegment {
            text: String::new(),
            syllables: ids,
            last_static_id: parts[0].static_id,
            consumed_units,
        },
    }
}
