use std::{collections::HashMap, sync::LazyLock};

use crate::{syllables, SyllableId};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct SyllableEdge {
    pub(crate) end: usize,
    pub(crate) id: SyllableId,
    pub(crate) exact: bool,
    pub(crate) corrected: bool,
    locked: bool,
}

impl SyllableEdge {
    pub(crate) fn readings(&self, fuzzy: crate::FuzzyConfig) -> Vec<(SyllableId, f32)> {
        if self.locked {
            vec![(self.id, 0.0)]
        } else {
            fuzzy.expand(self.id)
        }
    }
}

pub(crate) fn char_to_t9(ch: char) -> Option<u8> {
    match ch.to_ascii_lowercase() {
        'a' | 'b' | 'c' => Some(2),
        'd' | 'e' | 'f' => Some(3),
        'g' | 'h' | 'i' => Some(4),
        'j' | 'k' | 'l' => Some(5),
        'm' | 'n' | 'o' => Some(6),
        'p' | 'q' | 'r' | 's' => Some(7),
        't' | 'u' | 'v' | 'ü' => Some(8),
        'w' | 'x' | 'y' | 'z' => Some(9),
        _ => None,
    }
}

pub(crate) fn spelling_to_t9(spelling: &str) -> Vec<u8> {
    spelling.chars().filter_map(char_to_t9).collect()
}

struct QuanpinTables {
    t9_codes: Vec<Vec<u8>>,
    t9_exact: HashMap<Vec<u8>, Vec<SyllableId>>,
    t9_prefix: HashMap<Vec<u8>, Vec<SyllableId>>,
    qwerty_prefix: HashMap<String, Vec<SyllableId>>,
    qwerty_typos: HashMap<String, Vec<SyllableId>>,
}

fn tables() -> &'static QuanpinTables {
    static TABLES: LazyLock<QuanpinTables> = LazyLock::new(|| {
        let mut t9_codes = Vec::with_capacity(syllables().len());
        let mut t9_exact: HashMap<Vec<u8>, Vec<SyllableId>> = HashMap::new();
        let mut t9_prefix: HashMap<Vec<u8>, Vec<SyllableId>> = HashMap::new();
        let mut qwerty_prefix: HashMap<String, Vec<SyllableId>> = HashMap::new();
        let mut exact_ascii: HashMap<String, SyllableId> = HashMap::new();

        for (index, &spelling) in syllables()
            .iter()
            .chain(crate::scheme::EXTRA.iter())
            .enumerate()
        {
            let id = SyllableId::from_raw(index as u16).expect("valid syllable");
            let code = spelling_to_t9(spelling);
            t9_codes.push(code.clone());
            t9_exact.entry(code.clone()).or_default().push(id);
            // Index supplementary syllables as exact spans only. They should
            // never turn into new initials or typo suggestions.
            if id.is_supplement() {
                continue;
            }
            for len in 1..=code.len() {
                t9_prefix.entry(code[..len].to_vec()).or_default().push(id);
            }

            // Index ASCII-normalized spellings (both 'ü' and 'v' forms for nü/lü/nüe/lüe).
            let ascii_v = spelling.replace('ü', "v");
            exact_ascii.insert(ascii_v.clone(), id);
            let mut variants = vec![ascii_v];
            if spelling.contains('ü') && spelling.ends_with('e') {
                let ascii_u = spelling.replace('ü', "u");
                exact_ascii.insert(ascii_u.clone(), id);
                variants.push(ascii_u);
            }
            if spelling.starts_with(['j', 'q', 'x', 'y'])
                && spelling.as_bytes().get(1) == Some(&b'u')
            {
                variants.push(spelling.replacen('u', "v", 1));
            }
            for variant in &variants {
                for len in 1..=variant.len() {
                    let list = qwerty_prefix.entry(variant[..len].to_owned()).or_default();
                    if !list.contains(&id) {
                        list.push(id);
                    }
                }
            }
        }

        // Precompute Nova-style QWERTY typo / adjacent transposition table:
        // 1) Adjacent character transpositions of length >= 3 (e.g. "gaun"->"guan", "zhogn"->"zhong", "shiu"->"shui", "jaio"->"jiao")
        // 2) Common adjacent key slip "mg" -> "ng" (e.g. "zhomg"->"zhong", "wamg"->"wang")
        // Never overwrite valid exact Mandarin syllables!
        let mut qwerty_typos: HashMap<String, Vec<SyllableId>> = HashMap::new();
        for (variant, &id) in &exact_ascii {
            if variant.len() >= 3 {
                let bytes = variant.as_bytes();
                for i in 1..(bytes.len() - 1) {
                    let mut swapped = bytes.to_vec();
                    swapped.swap(i, i + 1);
                    if let Ok(typo_str) = String::from_utf8(swapped) {
                        if !exact_ascii.contains_key(&typo_str)
                            && SyllableId::parse(&typo_str).is_none()
                        {
                            let entry = qwerty_typos.entry(typo_str).or_default();
                            if !entry.contains(&id) {
                                entry.push(id);
                            }
                        }
                    }
                }
                if let Some(stem) = variant.strip_suffix("ng") {
                    let mg_typo = format!("{stem}mg");
                    if !exact_ascii.contains_key(&mg_typo) {
                        let entry = qwerty_typos.entry(mg_typo).or_default();
                        if !entry.contains(&id) {
                            entry.push(id);
                        }
                    }
                }
            }
        }

        QuanpinTables {
            t9_codes,
            t9_exact,
            t9_prefix,
            qwerty_prefix,
            qwerty_typos,
        }
    });
    &TABLES
}

pub(crate) fn t9_code_of(id: SyllableId) -> &'static [u8] {
    &tables().t9_codes[usize::from(id.raw())]
}

pub(crate) fn t9_exact(digits: &[u8]) -> &'static [SyllableId] {
    tables().t9_exact.get(digits).map_or(&[], Vec::as_slice)
}

pub(crate) fn t9_prefix(digits: &[u8]) -> &'static [SyllableId] {
    tables().t9_prefix.get(digits).map_or(&[], Vec::as_slice)
}

pub(crate) fn qwerty_prefix(prefix: &str) -> &'static [SyllableId] {
    tables()
        .qwerty_prefix
        .get(prefix)
        .map_or(&[], Vec::as_slice)
}

pub(crate) fn qwerty_typo(piece: &str) -> &'static [SyllableId] {
    tables().qwerty_typos.get(piece).map_or(&[], Vec::as_slice)
}

fn next_limit(
    start: usize,
    total: usize,
    boundaries: &[usize],
    locks: &[(usize, usize, SyllableId)],
) -> usize {
    let mut limit = total;
    for &b in boundaries {
        if b > start && b < limit {
            limit = b;
        }
    }
    for &(lstart, _, _) in locks {
        if lstart > start && lstart < limit {
            limit = lstart;
        }
    }
    limit
}

fn can_reach(dag: &[Vec<SyllableEdge>], from: usize, to: usize) -> bool {
    if from >= to {
        return from == to;
    }
    let mut reachable = vec![false; to + 1];
    reachable[from] = true;
    for pos in from..to {
        if !reachable[pos] {
            continue;
        }
        for edge in &dag[pos] {
            if edge.end <= to && !edge.id.is_supplement() {
                reachable[edge.end] = true;
            }
        }
    }
    reachable[to]
}

fn push_unique(edges: &mut Vec<SyllableEdge>, edge: SyllableEdge) {
    if !edges
        .iter()
        .any(|existing| existing.end == edge.end && existing.id == edge.id)
    {
        edges.push(edge);
    }
}

/// Build variable-length syllable DAG for 9-key T9 full pinyin (`2..=9`, `boundaries` from `1`).
pub(crate) fn build_t9_quanpin_dag(
    digits: &[u8],
    boundaries: &[usize],
    locks: &[(usize, usize, SyllableId)],
) -> Vec<Vec<SyllableEdge>> {
    let n = digits.len();
    let mut dag = vec![Vec::new(); n];
    if n == 0 {
        return dag;
    }

    let mut covered_by_lock = vec![false; n];
    for &(start, end, id) in locks {
        if start < end && end <= n {
            dag[start].push(SyllableEdge {
                end,
                id,
                exact: true,
                corrected: false,
                locked: true,
            });
            for flag in &mut covered_by_lock[start..end] {
                *flag = true;
            }
        }
    }

    // Pass 1: exact full syllables + trailing prefix at end of input.
    for start in 0..n {
        if covered_by_lock[start] {
            continue;
        }
        let limit = next_limit(start, n, boundaries, locks);
        let max_len = (limit - start).min(6);
        for len in 1..=max_len {
            let end = start + len;
            for &id in t9_exact(&digits[start..end]) {
                push_unique(
                    &mut dag[start],
                    SyllableEdge {
                        end,
                        id,
                        exact: true,
                        corrected: false,
                        locked: false,
                    },
                );
            }
        }
        // Allow live prefix completion on the trailing incomplete segment.
        if limit == n && limit - start <= 6 {
            for &id in t9_prefix(&digits[start..limit]) {
                push_unique(
                    &mut dag[start],
                    SyllableEdge {
                        end: limit,
                        id,
                        exact: false,
                        corrected: false,
                        locked: false,
                    },
                );
            }
        }
    }

    // Pass 2: if no exact/trailing-prefix path reaches the end (e.g. jianpin like 773 -> srf -> 输入法),
    // enable 1-digit jianpin across uncovered segments (and also for short <=4-digit inputs).
    let needs_jianpin = !can_reach(&dag, 0, n);
    if needs_jianpin || n <= 4 {
        for start in 0..n {
            if covered_by_lock[start] {
                continue;
            }
            let limit = next_limit(start, n, boundaries, locks);
            if start < limit {
                for &id in t9_prefix(&digits[start..start + 1]) {
                    push_unique(
                        &mut dag[start],
                        SyllableEdge {
                            end: start + 1,
                            id,
                            exact: false,
                            corrected: false,
                            locked: false,
                        },
                    );
                }
            }
        }
    }

    dag
}

fn is_initial_letter(b: u8) -> bool {
    // Support both consonant initials (b..z) and zero-initial vowels (a/e/o) for Super Jianpin
    // (e.g. `aq` -> 安全, `aw` -> 安慰, `ey` -> 恶意, `et` -> 儿童).
    matches!(
        b,
        b'a' | b'b'
            | b'c'
            | b'd'
            | b'e'
            | b'f'
            | b'g'
            | b'h'
            | b'j'
            | b'k'
            | b'l'
            | b'm'
            | b'n'
            | b'o'
            | b'p'
            | b'q'
            | b'r'
            | b's'
            | b't'
            | b'w'
            | b'x'
            | b'y'
            | b'z'
    )
}

#[derive(Default)]
struct GroupIndex {
    exact: HashMap<String, Vec<SyllableId>>,
    prefixes: HashMap<String, Vec<SyllableId>>,
}

fn group_index() -> &'static GroupIndex {
    static INDEX: LazyLock<GroupIndex> = LazyLock::new(|| {
        let mut index = GroupIndex::default();
        for (piece, ids) in &tables().qwerty_prefix {
            for mask in 0..(1 << piece.len()) {
                let code: String = piece
                    .chars()
                    .enumerate()
                    .map(|(pos, key)| {
                        if mask & (1 << pos) == 0 {
                            key
                        } else {
                            crate::qwerty::group(key)
                        }
                    })
                    .collect();
                let exact: Vec<_> = ids
                    .iter()
                    .copied()
                    .filter(|id| id.spelling().chars().count() == piece.len())
                    .collect();
                if !exact.is_empty() {
                    index.exact.entry(code.clone()).or_default().extend(exact);
                }
                index.prefixes.entry(code).or_default().extend(ids);
            }
        }
        for spelling in crate::scheme::EXTRA {
            let id = SyllableId::parse(spelling).unwrap();
            for mask in 0..(1 << spelling.len()) {
                let code = spelling
                    .chars()
                    .enumerate()
                    .map(|(pos, key)| {
                        if mask & (1 << pos) == 0 {
                            key
                        } else {
                            crate::qwerty::group(key)
                        }
                    })
                    .collect::<String>();
                index.exact.entry(code).or_default().push(id);
            }
        }
        for ids in index.exact.values_mut().chain(index.prefixes.values_mut()) {
            ids.sort_unstable();
            ids.dedup();
        }
        index
    });
    &INDEX
}

pub(crate) fn fourteen_exact(piece: &str) -> &'static [SyllableId] {
    group_index().exact.get(piece).map_or(&[], Vec::as_slice)
}

pub(crate) fn build_qwerty_dag(
    letters: &str,
    boundaries: &[usize],
    locks: &[(usize, usize, SyllableId)],
    fourteen: bool,
) -> Vec<Vec<SyllableEdge>> {
    let prefix = |piece: &str| {
        if fourteen {
            group_index()
                .prefixes
                .get(piece)
                .map_or(&[][..], Vec::as_slice)
        } else {
            qwerty_prefix(piece)
        }
    };
    let bytes = letters.as_bytes();
    let n = bytes.len();
    let mut dag = vec![Vec::new(); n];
    if n == 0 {
        return dag;
    }

    let mut covered_by_lock = vec![false; n];
    for &(start, end, id) in locks {
        if start < end && end <= n {
            dag[start].push(SyllableEdge {
                end,
                id,
                exact: true,
                corrected: false,
                locked: true,
            });
            for flag in &mut covered_by_lock[start..end] {
                *flag = true;
            }
        }
    }

    // Pass 1: all exact syllables + trailing incomplete prefix at end of input + Nova typo tolerance.
    for start in 0..n {
        if covered_by_lock[start] {
            continue;
        }
        let limit = next_limit(start, n, boundaries, locks);
        let max_len = (limit - start).min(6);
        for len in 1..=max_len {
            let end = start + len;
            let piece = &letters[start..end];
            if fourteen {
                if let Some(ids) = group_index().exact.get(piece) {
                    for &id in ids {
                        push_unique(
                            &mut dag[start],
                            SyllableEdge {
                                end,
                                id,
                                exact: true,
                                corrected: false,
                                locked: false,
                            },
                        );
                    }
                }
            } else if let Some(id) = SyllableId::parse(piece) {
                push_unique(
                    &mut dag[start],
                    SyllableEdge {
                        end,
                        id,
                        exact: true,
                        corrected: false,
                        locked: false,
                    },
                );
            } else if len >= 3 {
                for &typo_id in qwerty_typo(piece) {
                    push_unique(
                        &mut dag[start],
                        SyllableEdge {
                            end,
                            id: typo_id,
                            exact: true,
                            corrected: true,
                            locked: false,
                        },
                    );
                }
            }
        }
        // Live prefix completion on the trailing incomplete segment (e.g. "zhongg", "shuruf").
        if limit == n && limit - start <= 6 {
            for &id in prefix(&letters[start..limit]) {
                push_unique(
                    &mut dag[start],
                    SyllableEdge {
                        end: limit,
                        id,
                        exact: false,
                        corrected: false,
                        locked: false,
                    },
                );
            }
        }
    }

    // Pass 2: jianpin (initial-only abbreviation like "srf" -> 输入法, "zg" -> 中国, "shrf" -> 输入法, "wmen" -> 我们).
    // Activate at any position that has no exact outgoing syllable, or globally if no exact path reaches the end.
    let global_fallback = !can_reach(&dag, 0, n);
    for start in 0..n {
        if covered_by_lock[start] {
            continue;
        }
        let has_exact = dag[start]
            .iter()
            .any(|e| e.exact && !e.corrected && !e.id.is_supplement());
        if has_exact && !global_fallback {
            continue;
        }
        let limit = next_limit(start, n, boundaries, locks);
        // 2-letter digraph initials zh / ch / sh
        if start + 2 <= limit && matches!(&letters[start..start + 2], "zh" | "ch" | "sh") {
            for &id in qwerty_prefix(&letters[start..start + 2]) {
                push_unique(
                    &mut dag[start],
                    SyllableEdge {
                        end: start + 2,
                        id,
                        exact: false,
                        corrected: false,
                        locked: false,
                    },
                );
            }
        }
        // 1-letter initial jianpin
        if start < limit && (fourteen || is_initial_letter(bytes[start])) {
            for &id in prefix(&letters[start..start + 1]) {
                push_unique(
                    &mut dag[start],
                    SyllableEdge {
                        end: start + 1,
                        id,
                        exact: false,
                        corrected: false,
                        locked: false,
                    },
                );
            }
        }
    }

    dag
}
