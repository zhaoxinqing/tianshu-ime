use std::{
    collections::{HashMap, HashSet},
    ops::Range,
};

use crate::{
    acronym::LexiconAux,
    dictionary::{log_probability, StaticDictionary},
    english,
    full_pinyin::SyllableEdge,
    fuzzy::FuzzyConfig,
    session::{CommittedSegment, InputMode},
    typing_lm::{Tail, MAX_GAIN},
    user_dict::{now, pinyin_text, UserRow},
    Candidate, CandidateKind, InputSession, PinyinCandidate, Result, ShuangpinScheme, SyllableId,
    UserWord,
};

const BEAM: usize = 24;
const CANDIDATE_LIMIT: usize = 320;
const MAX_WHOLE_SENTENCES: usize = 12;
const MAX_WORD_DEPTH: usize = 8;
const MAX_EDGES_PER_SPAN: usize = 64;
const MAX_SINGLE_CHAR_EDGES: usize = 256;

// Calibrated so high-frequency 2-char sequences beat obscure 120k tail words (freq <= 10),
// while genuine multi-char words and bigram collocations remain strongly favored.
const WORD_PENALTY: f32 = 1.25;
const MIN_EDITOR_GAIN: f32 = 1.25;
const BIGRAM_WEIGHT: f32 = 0.55;
const UNSEEN_BIGRAM: f32 = -2.6;
const RARE_WORD_THRESHOLD: f32 = -14.6;
const RARE_WORD_SLOPE: f32 = 0.75;
const PREFIX_EDGE_PENALTY: f32 = 2.2;
const COMPETING_SINGLE_PREFIX_PENALTY: f32 = 6.5;
const TYPO_EDGE_PENALTY: f32 = 2.35;

pub(crate) type UserCache = crate::user_dict::GroupedUserWords;

struct Edge<'a> {
    word: &'a str,
    ids: Vec<SyllableId>,
    end: usize,
    static_id: Option<u32>,
    score: f32,
    personal_bonus: f32,
    pinned: bool,
    corrected: bool,
    user_boosted: bool,
    exact: bool,
    mixed_suffix: bool,
}

impl Edge<'_> {
    fn apply_history(&mut self, state: &UserWord, current_time: i64) {
        self.personal_bonus = state.user_boost(current_time) * 2.0;
        self.score += self.personal_bonus;
        self.pinned = state.pinned;
        self.user_boosted = state.frequency > 0 || state.pinned;
    }

    fn path_score(&self, start: usize, total: usize) -> f32 {
        // Only a direct match earns the full bonus. In a split path each
        // learned part can offset at most its own word penalty.
        if (start == 0 && self.end == total) || self.personal_bonus <= WORD_PENALTY {
            self.score
        } else {
            self.score - self.personal_bonus + WORD_PENALTY
        }
    }
}

#[derive(Clone, Copy, Default)]
struct Path {
    score: f32,
    previous_node: usize,
    previous_path: usize,
    edge: usize,
    previous: History,
}

#[derive(Clone, Copy, Default)]
struct History {
    word: PreviousWord,
    tail: Tail,
}

impl History {
    fn apply_context(self, edges: &mut [Edge<'_>]) {
        for edge in edges {
            if edge.exact && edge.ids.len() >= 2 {
                // A confirmed word keeps the same transition as an unsplit
                // path. A raw editor fragment needs stronger evidence.
                let gain = self.tail.gain(edge.word);
                if matches!(self.word, PreviousWord::Word(_)) || gain >= MIN_EDITOR_GAIN {
                    edge.score += gain;
                }
            }
        }
    }
}

#[derive(Clone, Copy, Default)]
enum PreviousWord {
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
    context: &str,
) -> Result<(Vec<Candidate>, Vec<PinyinCandidate>)> {
    let previous = session
        .committed_segments
        .last()
        .map(|segment| PreviousWord::Word(segment.last_static_id))
        .unwrap_or_else(|| {
            last_committed_static_id.map_or(PreviousWord::Start, |id| PreviousWord::Word(Some(id)))
        });
    let previous = History {
        word: previous,
        tail: Tail::from_text(context),
    };
    let total = session.total_units();
    let mut spans = Vec::new();
    let (mut results, readings) = match session.mode {
        InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => {
            if session.total_units() >= 2 {
                let first = match session.locks.first() {
                    Some((0, id)) => std::slice::from_ref(id),
                    _ => session.shuangpin_options(scheme, 0),
                };
                spans.push((2, first.to_vec()));
            }
            decode_shuangpin(session, scheme, dictionary, user_cache, previous)
        }
        InputMode::T9Quanpin => {
            let dag = session.quanpin_dag();
            spans = first_readings(&dag);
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
            inject_t9_english(&session.digits, &mut results);
            Ok((results, pinyin))
        }
        InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
            let fourteen = session.mode == InputMode::FourteenQuanpin;
            let dag = session.quanpin_dag();
            spans = first_readings(&dag);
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
                (!fourteen).then_some((&session.letters, &session.boundaries, &session.span_locks)),
            )?;
            if !fourteen {
                let unrestricted = session.span_locks.is_empty() && session.boundaries.is_empty();
                if unrestricted {
                    inject_qwerty_super_jianpin(
                        &session.letters,
                        dictionary,
                        aux,
                        user_cache,
                        &mut results,
                    );
                }
                inject_qwerty_english(&session.letters, &session.raw_letters, &mut results);
                if unrestricted && session.letters.len() >= 3 {
                    promote_alternate_initial(
                        &session.letters,
                        dictionary,
                        aux,
                        user_cache,
                        &mut results,
                    );
                }
            }
            Ok((results, pinyin))
        }
    }?;
    // Match the leading syllable independently of how much input follows.
    // Complete the full span first, then append missing shorter prefix choices.
    for (units, ids) in spans.into_iter().rev() {
        crate::characters::complete_characters(
            &mut results,
            &ids,
            units,
            total,
            dictionary,
            aux,
            user_cache,
            context,
        );
    }
    Ok((results, readings))
}

fn first_readings(dag: &[Vec<SyllableEdge>]) -> Vec<(usize, Vec<SyllableId>)> {
    let mut spans: Vec<(usize, Vec<SyllableId>)> = Vec::new();
    for edge in dag
        .first()
        .into_iter()
        .flatten()
        .filter(|e| e.exact && !e.corrected)
    {
        if let Some((_, ids)) = spans.iter_mut().find(|(end, _)| *end == edge.end) {
            ids.push(edge.id);
        } else {
            spans.push((edge.end, vec![edge.id]));
        }
    }
    spans
}

pub(crate) fn expand_slot_syllables(
    base: &[SyllableId],
    fuzzy: FuzzyConfig,
) -> Vec<(SyllableId, f32)> {
    if fuzzy.is_empty() {
        return base.iter().map(|&id| (id, 0.0)).collect();
    }
    let mut map: HashMap<SyllableId, f32> = HashMap::with_capacity(base.len() * 2);
    let mut order: Vec<SyllableId> = Vec::with_capacity(base.len() * 2);
    for &id in base {
        for (fid, pen) in fuzzy.expand(id) {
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
    previous: History,
) -> Result<(Vec<Candidate>, Vec<PinyinCandidate>)> {
    let size = session.total_units().div_ceil(2);
    if size == 0 {
        return Ok((Vec::new(), Vec::new()));
    }
    let slots: Vec<Vec<(SyllableId, f32)>> = (0..size)
        .map(|slot| {
            if let Some(&(_, id)) = session.locks.iter().find(|(index, _)| *index == slot) {
                return vec![(id, 0.0)];
            }
            session.shuangpin_readings(scheme, slot)
        })
        .collect();

    let completed = session.total_units() / 2;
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
            &mut edges,
        );
        if !user_cache.is_empty() {
            let mut states = HashMap::new();
            for &(id, _) in &allowed[0] {
                if let Some(rows) = user_cache.groups.get(&id) {
                    visit_slots(rows, allowed, 1, &mut |row| {
                        states.insert((row.0.word.as_str(), row.1.clone()), &row.0);
                    });
                }
            }
            apply_user_states(
                &mut edges,
                states,
                start,
                |ids| start + ids.len(),
                current_time,
            );
            if allowed[0].len() > 1 {
                let ids = session.shuangpin_options(scheme, start);
                edges.retain(|edge| {
                    edge.ids.len() > 1 || !user_cache.blocked_for_code(edge.word, ids)
                });
            }
        }
        if start == 0 {
            previous.apply_context(&mut edges);
        }
        sort_edges(&mut edges);
        lattice.push(edges);
    }
    let beams = viterbi(&lattice, dictionary, previous, Search::All(None));
    let pinyin_candidates = filter_slot.map_or_else(Vec::new, |slot| {
        let locked_id = session
            .locks
            .iter()
            .find(|(idx, _)| *idx == slot)
            .map(|&(_, id)| id);
        // Always enumerate ALL valid syllables for `slot` (even if locked) so user can re-pick!
        let all_for_slot = session.shuangpin_readings(scheme, slot);
        // Reduce each edge once. Iterating the lattice once per reading is
        // quadratic for a custom key that groups most of the inventory.
        let mut best = HashMap::<SyllableId, f32>::new();
        for edge in &lattice[slot] {
            let Some(&id) = edge.ids.first() else {
                continue;
            };
            let context = beams[slot]
                .iter()
                .map(|path| {
                    path.score - beams[slot][0].score
                        + transition(dictionary, path.previous.word, edge.static_id)
                })
                .max_by(f32::total_cmp)
                .unwrap_or(0.0);
            let score = edge.score + context;
            best.entry(id)
                .and_modify(|value| *value = value.max(score))
                .or_insert(score);
        }
        let mut ranked: Vec<_> = all_for_slot
            .iter()
            .map(|&(id, fuz_pen)| {
                let mut score = best.get(&id).copied();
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
    let mut results = collect_candidates(&lattice, &beams, dictionary, user_cache, |node_end| {
        (node_end * 2).min(session.total_units())
    });
    promote_shuangpin_per_char_selection(session, dictionary, user_cache, size, &mut results);
    if session.mode == InputMode::T9Shuangpin {
        inject_t9_english(&session.digits, &mut results);
    }
    Ok((results, pinyin_candidates))
}

/// Multi-syllable Shuangpin UX enhancement:
/// 1) Prevents 8 whole-sentence combinations from crowding out prefix words & single characters:
///    when `size >= 3` (or when `slot == 0` is locked/focused), keeps only the top 2 whole-sentence
///    guesses at `#1..#2` and immediately surfaces 2-char prefixes + 1st-syllable single chars at `#3+`
///    so progressive character-by-character selection is always visible without scrolling!
/// 2) When the user focuses or locks a non-zero syllable capsule `target_k > 0` (e.g. fixing the 2nd or
///    3rd character of a multi-char name/phrase), synthesizes in-place single-character substitution
///    full-sentence candidates right at `#2..#6` (e.g. `张伟人` -> `张伟仁 / 张伟任 / 张伟忍`)!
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
    let total_units = session.total_units();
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
                if user_cache.blocked(entry.word, py_single) {
                    continue;
                }
                let mut new_chars = base_chars.clone();
                new_chars[target_k] = rep_ch;
                let new_text: String = new_chars.into_iter().collect();
                let mut new_syls = base.segment.syllables.clone();
                new_syls[target_k] = target_syl;
                let new_py = pinyin_text(new_syls.iter().copied());
                if user_cache.blocked(&new_text, &new_py) {
                    continue;
                }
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
            8usize
        } else {
            4usize
        }
    } else if size == 2 && !slot0_explicit {
        5usize
    } else if slot0_explicit {
        2usize
    } else {
        3usize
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
        if let Some(first) = results.first().and_then(|item| item.text.chars().next()) {
            if let Some(index) = singles
                .iter()
                .position(|item| item.text.starts_with(first) && !item.pinned)
            {
                if !singles[..index]
                    .iter()
                    .any(|item| item.pinned || item.user_boosted)
                {
                    singles[..=index].rotate_right(1);
                }
            }
        }
        let take_singles = singles.len().min(3);
        results.extend(singles.drain(..take_singles));
    } else {
        // Multi-char input (3+ syllables) -> put top 2 prefix phrases + top 3 single chars right at #4..#8!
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
    previous: History,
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
                let mut states: HashMap<(&str, usize, Vec<SyllableId>), (&UserWord, f32, bool)> =
                    HashMap::new();
                let mut first_costs = HashMap::new();
                for edge in &dag[start] {
                    for (fid, fuz_pen) in edge.readings(fuzzy) {
                        let Some(rows) = user_cache.groups.get(&fid) else {
                            continue;
                        };
                        // Preserve the original first-match cost even if another spelling
                        // of the same first syllable reaches a different end position.
                        let (initial, corrected) =
                            *first_costs.entry(fid).or_insert((fuz_pen, edge.corrected));
                        visit_dag(
                            dag,
                            fuzzy,
                            edge,
                            rows,
                            1,
                            initial,
                            corrected,
                            fuz_pen,
                            &mut |row, end_pos, penalty, corr| {
                                #[cfg(test)]
                                USER_ROWS.with(|count| count.set(count.get() + 1));
                                let (word, ids) = row.as_ref();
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
                            },
                        );
                    }
                }
                if !states.is_empty() {
                    edges.retain_mut(|edge| {
                        // Multiple splits can produce the same word/reading/span.
                        // Consuming the first matching state must not revive a blocked duplicate.
                        if user_cache.blocked_reading(edge.word, &edge.ids) {
                            return false;
                        }
                        let Some((state, _, _)) =
                            states.remove(&(edge.word, edge.end, edge.ids.clone()))
                        else {
                            return true;
                        };
                        edge.apply_history(state, current_time);
                        !state.blocked
                    });
                    for ((word, end_pos, ids), (state, penalty, corr)) in states {
                        if state.active() {
                            let personal_bonus = state.user_boost(current_time) * 2.0;
                            edges.push(Edge {
                                word,
                                ids,
                                end: end_pos,
                                static_id: None,
                                score: -13.0 + personal_bonus - penalty,
                                personal_bonus,
                                pinned: state.pinned,
                                corrected: corr,
                                user_boosted: true,
                                exact: false,
                                mixed_suffix: false,
                            });
                        }
                    }
                }
                // Short, mixed readings have no complete-character pass. Do
                // not revive a blocked character under another completion.
                if start == 0 && user_cache.has_blocks() && !edges.is_empty() {
                    let mut blocked = HashSet::new();
                    for edge in &dag[start] {
                        for (id, _) in edge.readings(fuzzy) {
                            if let Some(rows) = user_cache.groups.get(&id) {
                                for row in rows.iter().take_while(|r| r.1.len() == 1) {
                                    if row.0.blocked {
                                        blocked.insert((row.0.word.as_str(), edge.end));
                                    }
                                }
                            }
                        }
                    }
                    edges.retain(|e| e.ids.len() != 1 || !blocked.contains(&(e.word, e.end)));
                }
            }
        }
        // Inline English edges for seamless Chinese+English mixed sentences (e.g. `lianjiewifi` -> `连接WiFi`)
        if let Some((letters, boundaries, span_locks)) = qwerty_mixed {
            let locked_here = span_locks
                .iter()
                .any(|&(ls, le, _)| start >= ls && start < le);
            if !locked_here {
                let suffix = &letters[start..];
                if let Some((display, score)) = english::mixed_suffix(suffix) {
                    if start > 0
                        && !boundaries.iter().any(|&b| b > start)
                        && !span_locks.iter().any(|&(s, _, _)| s > start)
                    {
                        edges.push(Edge {
                            word: display,
                            ids: Vec::new(),
                            end: n,
                            static_id: None,
                            score,
                            personal_bonus: 0.0,
                            pinned: false,
                            corrected: false,
                            user_boosted: false,
                            exact: false,
                            mixed_suffix: true,
                        });
                    }
                }
                for (len, entry) in english::inline_matches(suffix, start == 0) {
                    let end = start + len;
                    let crosses_boundary = boundaries.iter().any(|&b| b > start && b < end);
                    let crosses_lock = span_locks.iter().any(|&(ls, _, _)| ls > start && ls < end);
                    if !crosses_boundary && !crosses_lock {
                        edges.push(Edge {
                            word: entry.display,
                            ids: Vec::new(),
                            end,
                            static_id: None,
                            score: entry.score,
                            personal_bonus: 0.0,
                            pinned: false,
                            corrected: false,
                            user_boosted: false,
                            exact: false,
                            mixed_suffix: false,
                        });
                    }
                }
            }
        }
        if !edges.is_empty() {
            if start == 0 {
                previous.apply_context(&mut edges);
            }
            dedup_and_trim_edges(&mut edges, start == 0);
        }
        lattice.push(edges);
    }

    let beams = viterbi(
        &lattice,
        dictionary,
        previous,
        Search::All(qwerty_mixed.map(|(letters, _, _)| letters)),
    );
    let pinyin_candidates = filter_pos
        .filter(|&pos| pos < n)
        .map_or_else(Vec::new, |pos| {
            rank_dag_pinyin(dag, &lattice, &beams, pos, n)
        });
    let mut results = collect_candidates(&lattice, &beams, dictionary, user_cache, |node_end| {
        node_end
    });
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

fn inject_t9_english(digits: &[u8], results: &mut Vec<Candidate>) {
    let matches = english::t9_matches(digits);
    if matches.is_empty() {
        return;
    }
    let total = digits.len();
    // Insert right after top full-span Mandarin words (or at index 1..4)
    let insert_at = results
        .iter()
        .take_while(|c| c.segment.consumed_units == total)
        .count()
        .min(3);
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

fn initial_candidate(
    dictionary: &StaticDictionary,
    user_cache: &UserCache,
    id: u32,
    total: usize,
) -> Option<Candidate> {
    let entry = dictionary.entry(id as usize)?;
    let syls: Vec<SyllableId> = entry.syllables().collect();
    if syls.is_empty() {
        return None;
    }
    let py = pinyin_text(syls.iter().copied());
    if user_cache.blocked(entry.word, &py) {
        return None;
    }
    Some(Candidate {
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
    })
}

// Prefer a strong one-letter-per-syllable interpretation to raw ASCII.
// Keep the other Chinese candidates in order and the literal still selectable.
fn promote_alternate_initial(
    letters: &str,
    dictionary: &StaticDictionary,
    aux: &LexiconAux,
    user_cache: &UserCache,
    results: &mut Vec<Candidate>,
) {
    let Some(id) = aux.alternate_initial(letters) else {
        return;
    };
    let Some(raw) = results
        .iter()
        .take(8)
        .position(|c| c.kind == CandidateKind::Extension && c.text == letters)
    else {
        return;
    };
    if raw < 4 || results[4].user_boosted || results[4].pinned {
        return;
    }
    let Some(mut alternate) = initial_candidate(dictionary, user_cache, id, letters.len()) else {
        return;
    };
    if let Some(index) = results
        .iter()
        .position(|c| c.text == alternate.text && c.segment.consumed_units == letters.len())
    {
        if index < 5 {
            return;
        }
        alternate = results.remove(index);
    }
    let literal = results.remove(raw);
    results.insert(4.min(results.len()), alternate);
    results.insert(8.min(results.len()), literal);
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
    if let Some(rows) =
        crate::acronym::pack_qwerty_acronym(letters).and_then(|key| user_cache.qwerty.get(&key))
    {
        for row in rows {
            let (uw, ids) = row.as_ref();
            if !uw.active() {
                continue;
            }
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

    // 2. StaticDictionary O(1) Super Jianpin index (`aq` -> 安全, `da` -> 答案, `ylsf` -> 一路顺风)
    for &id in aux.qwerty_ids(letters) {
        if let Some(cand) = initial_candidate(dictionary, user_cache, id, total) {
            extras.push(cand);
        }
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
    if let Some(rows) =
        crate::acronym::pack_t9_acronym(digits).and_then(|key| user_cache.t9.get(&key))
    {
        for row in rows {
            let (uw, ids) = row.as_ref();
            if !uw.active() {
                continue;
            }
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

    // 2. StaticDictionary O(1) T9 Super Jianpin index (`9573` -> 一路顺风, `2497` -> 不好意思, `7496` -> 人工智能)
    for &id in aux.t9_ids(digits) {
        let Some(entry) = dictionary.entry(id as usize) else {
            continue;
        };
        let syls: Vec<SyllableId> = entry.syllables().collect();
        if syls.is_empty() {
            continue;
        }
        let py = pinyin_text(syls.iter().copied());
        if user_cache.blocked(entry.word, &py) {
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
        // A literal competes with initial abbreviations and Chinese phrases.
        // Preserve the usual pass-through position, allowing strong, full-span
        // character readings to stay ahead up to the decoder's head budget.
        let pos = results
            .iter()
            .take_while(|c| c.segment.consumed_units == total)
            .take(8)
            .enumerate()
            .take_while(|(i, c)| *i < 5 || c.kind == CandidateKind::Character && c.score > -16.0)
            .count();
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

// Each slice is sorted by the entire reading. Exact matches precede extensions.
fn narrow(rows: &[UserRow], depth: usize, id: SyllableId) -> &[UserRow] {
    let start = rows.partition_point(|r| r.1[depth] < id);
    let tail = &rows[start..];
    &tail[..tail.partition_point(|r| r.1[depth] == id)]
}
fn visit_slots<'a>(
    rows: &'a [UserRow],
    slots: &[Vec<(SyllableId, f32)>],
    depth: usize,
    emit: &mut impl FnMut(&'a UserRow),
) {
    let count = rows.partition_point(|r| r.1.len() == depth);
    for row in &rows[..count] {
        emit(row);
    }
    if count == rows.len() || depth == slots.len() {
        return;
    }
    for &(id, _) in &slots[depth] {
        let next = narrow(&rows[count..], depth, id);
        if !next.is_empty() {
            visit_slots(next, slots, depth + 1, emit);
        }
    }
}
#[allow(clippy::too_many_arguments)]
fn visit_dag<'a>(
    dag: &[Vec<SyllableEdge>],
    fuzzy: FuzzyConfig,
    edge: &SyllableEdge,
    rows: &'a [UserRow],
    depth: usize,
    penalty: f32,
    corrected: bool,
    fuz_pen: f32,
    emit: &mut impl FnMut(&'a UserRow, usize, f32, bool),
) {
    let edge_pen = if edge.corrected {
        TYPO_EDGE_PENALTY
    } else if edge.exact {
        0.0
    } else {
        PREFIX_EDGE_PENALTY
    };
    let penalty = penalty + edge_pen + fuz_pen;
    let corrected = corrected || edge.corrected;
    let count = rows.partition_point(|r| r.1.len() == depth);
    for row in &rows[..count] {
        emit(row, edge.end, penalty, corrected);
    }
    if count == rows.len() || edge.end >= dag.len() {
        return;
    }
    for candidate in &dag[edge.end] {
        for (fid, cost) in candidate.readings(fuzzy) {
            let next = narrow(&rows[count..], depth, fid);
            if !next.is_empty() {
                visit_dag(
                    dag,
                    fuzzy,
                    candidate,
                    next,
                    depth + 1,
                    penalty,
                    corrected,
                    cost,
                    emit,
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
            .any(|e| e.end == dag.len() && e.exact && !e.corrected && !e.id.is_supplement());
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
        for (fid, fuz_pen) in edge.readings(fuzzy) {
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
                    personal_bonus: 0.0,
                    pinned: false,
                    corrected: next_corr,
                    user_boosted: false,
                    exact: next_penalty == 0.0,
                    mixed_suffix: false,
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

fn static_shuangpin_edges<'a>(
    dictionary: &'a StaticDictionary,
    slots: &[Vec<(SyllableId, f32)>],
    start_slot: usize,
    depth: usize,
    penalty: f32,
    range: Range<usize>,
    edges: &mut Vec<Edge<'a>>,
) {
    let Some((slot, rest)) = slots.split_first() else {
        return;
    };
    for &(id, fuz_pen) in slot {
        let next = dictionary.advance(range.clone(), depth, id);
        if next.is_empty() {
            continue;
        }
        let next_pen = penalty + fuz_pen;
        let exact_end = dictionary.exact_end(next.clone(), depth + 1);
        let syl_len = depth + 1;
        for entry in dictionary.range(next.start..exact_end) {
            edges.push(Edge {
                word: entry.word,
                ids: entry.syllables().collect(),
                end: start_slot + syl_len,
                static_id: Some(entry.id),
                score: calibrated_static_score(entry.frequency, syl_len) - next_pen,
                personal_bonus: 0.0,
                pinned: false,
                corrected: false,
                user_boosted: false,
                exact: next_pen == 0.0,
                mixed_suffix: false,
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
        edge.apply_history(state, current_time);
        !state.blocked
    });
    for ((word, ids), state) in states {
        if state.active() {
            let end = end_of(&ids);
            let personal_bonus = state.user_boost(current_time) * 2.0;
            edges.push(Edge {
                word,
                ids,
                end,
                static_id: None,
                score: -13.0 + personal_bonus,
                personal_bonus,
                pinned: state.pinned,
                corrected: false,
                user_boosted: true,
                exact: false,
                mixed_suffix: false,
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
    let has_exact = dag[pos]
        .iter()
        .any(|e| e.exact && !e.corrected && !e.id.is_supplement());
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
    dictionary: &StaticDictionary,
    user_cache: &UserCache,
    consumed_units_of: impl Fn(usize) -> usize,
) -> Vec<Candidate> {
    let target_node = lattice.len();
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
        first_syl.is_some() && user_cache.blocked(word, pinyin)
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
    // Low-frequency fallback readings should not crowd a much more likely
    // exact phrase out of the head. They remain available below the phrases.
    let best_phrase = first
        .iter()
        .find(|edge| edge.end == target_node && edge.ids.len() >= 2 && !edge.corrected)
        .map_or(f32::NEG_INFINITY, |edge| edge.score);
    let leading_chars = full_span_chars
        .iter()
        .take(8)
        .take_while(|edge| {
            edge.user_boosted || edge.score >= best_phrase - COMPETING_SINGLE_PREFIX_PENALTY
        })
        .count();
    let leading_chars = leading_chars.max(1);
    if !full_span_chars.is_empty() {
        for edge in full_span_chars.iter().take(leading_chars) {
            if !is_blocked(edge.word, edge.ids[0].spelling(), Some(edge.ids[0])) {
                emit(candidate(
                    edge,
                    CandidateKind::Character,
                    consumed_units_of(edge.end),
                ));
            }
        }
    }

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
    } else if target_node == 2 {
        8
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

        let diversity_window = if target_node == 2 { 1.5 } else { 6.5 };
        for (idx, item) in full_pool.iter().enumerate().skip(1) {
            if count >= max_whole || seen_pinyins.len() >= 4 {
                break;
            }
            if item.score >= best_score - diversity_window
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
        if full_span_chars.is_empty() {
            for (idx, item) in full_pool.iter().enumerate().skip(1) {
                if !chosen[idx]
                    && item.kind == CandidateKind::WholeSentence
                    && item.consumed_syllables >= 3
                    && item.score >= best_score - 8.0
                    && seen_pinyins.insert(item.pinyin.clone())
                {
                    emit(item.clone());
                }
            }
        }
    }

    // If single-syllable input, emit remaining exact full-span characters BEFORE 48 tail jianpin words!
    if !full_span_chars.is_empty() {
        for edge in full_span_chars
            .iter()
            .skip(leading_chars)
            .take(MAX_SINGLE_CHAR_EDGES)
        {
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

    // Keep combinations of learned parts selectable even if a common word
    // pushes them out of the main beam. Use the same context and score cap.
    if target_node > 1
        && !user_cache.is_empty()
        && first
            .iter()
            .any(|edge| edge.end < target_node && edge.user_boosted)
    {
        let paths = viterbi(
            lattice,
            dictionary,
            beams[0][0].previous,
            Search::LearnedParts,
        );
        for &path in &paths[target_node] {
            let item = whole_sentence(lattice, &paths, path, consumed_units_of(target_node));
            if !user_cache.blocked(&item.text, &item.pinyin) {
                emit(item);
            }
        }
    }
    // Keep alternate segmentations from the beam selectable without taking
    // slots away from direct words, prefix choices or learned combinations.
    for item in full_pool {
        if item.kind == CandidateKind::WholeSentence && item.consumed_syllables >= 2 {
            emit(item);
        }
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

// Validate the actual path, including every word before the suffix. A
// different path to the same node may use initials, a typo or inline English.
fn fully_spelled_prefix(
    lattice: &[Vec<Edge<'_>>],
    beams: &[Vec<Path>],
    mut path: Path,
    letters: &str,
) -> bool {
    loop {
        let edge = &lattice[path.previous_node][path.edge];
        if edge.corrected || edge.ids.is_empty() {
            return false;
        }
        let mut spelling = &letters[path.previous_node..edge.end];
        for id in &edge.ids {
            let len = id.spelling().chars().count();
            let Some((piece, rest)) = spelling.split_at_checked(len) else {
                return false;
            };
            if SyllableId::parse(piece) != Some(*id) {
                return false;
            }
            spelling = rest;
        }
        if !spelling.is_empty() {
            return false;
        }
        if path.previous_node == 0 {
            return true;
        }
        path = beams[path.previous_node][path.previous_path];
    }
}

enum Search<'a> {
    All(Option<&'a str>),
    LearnedParts,
}

fn viterbi(
    lattice: &[Vec<Edge<'_>>],
    dict: &StaticDictionary,
    context: History,
    search: Search<'_>,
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
            if matches!(search, Search::LearnedParts)
                && (!edge.user_boosted || (node == 0 && edge.end == lattice.len()))
            {
                continue;
            }
            let beam = &mut later[edge.end - node - 1];
            let edge_score = edge.path_score(node, lattice.len());
            let use_history = node != 0 && edge.exact;
            let upper_bound = if use_history { MAX_GAIN } else { 0.0 };
            for (path_index, path) in earlier[node].iter().enumerate() {
                let mut unigram_score = path.score + edge_score - WORD_PENALTY;
                if edge.mixed_suffix {
                    let Search::All(Some(text)) = search else {
                        continue;
                    };
                    if !fully_spelled_prefix(lattice, earlier, *path, text) {
                        continue;
                    }
                    let head = &lattice[path.previous_node][path.edge];
                    unigram_score +=
                        english::suffix_context_bonus(head.word, head.score, edge.word);
                } else if beam.len() == BEAM && unigram_score + upper_bound <= beam[BEAM - 1].score
                {
                    break;
                }
                let mut score =
                    unigram_score + transition(dict, path.previous.word, edge.static_id);
                if use_history {
                    score += path.previous.tail.gain(edge.word);
                }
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
                        previous: History {
                            word: PreviousWord::Word(edge.static_id),
                            tail: path.previous.tail.append(edge.word),
                        },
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
        return candidate(parts[0], kind, consumed_units);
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
    Candidate {
        text,
        pinyin,
        score: final_path.score,
        kind: CandidateKind::WholeSentence,
        consumed_syllables,
        pinned: false,
        corrected,
        // Only a direct dictionary entry proves the entire phrase was learned.
        user_boosted: false,
        segment: CommittedSegment {
            text: String::new(),
            syllables: ids,
            last_static_id: parts[0].static_id,
            consumed_units,
        },
    }
}

#[cfg(test)]
thread_local! { static USER_ROWS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) }; }

#[test]
fn unrelated_rows_do_not_reach_dag_matcher() {
    let user = crate::UserDict::in_memory().unwrap();
    for i in 0..1000 {
        user.learn(&format!("词{i}"), "ni zuo zuo", 1).unwrap();
    }
    let (cache, _) = user.load_all_split().unwrap();
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../shared-assets/dicts/sys_dict.bin");
    let dictionary = unsafe { StaticDictionary::open(path).unwrap() };
    let dag = crate::full_pinyin::build_qwerty_dag("nihao", &[], &[], false);
    USER_ROWS.with(|count| count.set(0));
    decode_dag(
        &dag,
        &dictionary,
        &cache,
        History::default(),
        FuzzyConfig::default(),
        None,
        None,
    )
    .unwrap();
    USER_ROWS.with(|count| assert_eq!(count.get(), 0));
}
