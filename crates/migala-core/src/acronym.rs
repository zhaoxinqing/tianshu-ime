use std::collections::{HashMap, HashSet};

use crate::{
    dictionary::{log_probability, StaticDictionary},
    full_pinyin::char_to_t9,
};

const CAP: usize = 10;

#[derive(Clone, Copy)]
struct TopEntries {
    ids: [u32; CAP],
    freqs: [u16; CAP],
    len: u8,
}

impl Default for TopEntries {
    fn default() -> Self {
        Self {
            ids: [0; CAP],
            freqs: [0; CAP],
            len: 0,
        }
    }
}

impl TopEntries {
    fn insert(&mut self, id: u32, freq: u16) {
        let len = usize::from(self.len);
        if len == CAP && freq <= self.freqs[CAP - 1] {
            return;
        }
        let mut pos = len;
        while pos > 0 && freq > self.freqs[pos - 1] {
            pos -= 1;
        }
        let new_len = (len + 1).min(CAP);
        for i in (pos + 1..new_len).rev() {
            self.ids[i] = self.ids[i - 1];
            self.freqs[i] = self.freqs[i - 1];
        }
        self.ids[pos] = id;
        self.freqs[pos] = freq;
        self.len = new_len as u8;
    }

    fn slice(&self) -> &[u32] {
        &self.ids[..usize::from(self.len)]
    }
}

// Frequencies are only needed during construction. Store just the ranked IDs
// and slice boundaries afterwards. The old five inline hash tables retained
// ~12.2 MB with the bundled dictionary (64-bit release, tests/aux_heap.rs).
struct RankedIds {
    offsets: HashMap<u64, (u32, u8)>,
    ids: Vec<u32>,
}
impl From<HashMap<u64, TopEntries>> for RankedIds {
    fn from(entries: HashMap<u64, TopEntries>) -> Self {
        let mut ids = Vec::with_capacity(entries.values().map(|v| v.slice().len()).sum());
        let mut offsets = HashMap::with_capacity(entries.len());
        for (key, top) in entries {
            offsets.insert(key, (ids.len() as u32, top.len));
            ids.extend_from_slice(top.slice());
        }
        Self { offsets, ids }
    }
}
impl RankedIds {
    fn get(&self, key: u64) -> &[u32] {
        let Some(&(start, len)) = self.offsets.get(&key) else {
            return &[];
        };
        &self.ids[start as usize..start as usize + usize::from(len)]
    }
}

pub(crate) struct LexiconAux {
    qwerty_acronyms: RankedIds,
    alternate_initials: HashMap<u64, u32>,
    t9_acronyms: RankedIds,
    word_hash_to_id: HashMap<u64, (u32, u16)>,
    // All readings, including rare ones omitted by the ranking index.
    by_text: Vec<u32>,
    suffix_diversity: HashMap<(char, crate::SyllableId), u16>,
    prefix1_phrases: RankedIds,
    prefix2_phrases: RankedIds,
}

pub(crate) fn pack_qwerty_acronym(letters: &str) -> Option<u64> {
    let bytes = letters.as_bytes();
    if bytes.len() < 2 || bytes.len() > 12 {
        return None;
    }
    let mut acc = 0u64;
    for &b in bytes {
        if !b.is_ascii_lowercase() {
            return None;
        }
        acc = (acc << 5) | u64::from(b - b'a' + 1);
    }
    Some(acc)
}

pub(crate) fn pack_t9_acronym(digits: &[u8]) -> Option<u64> {
    if digits.len() < 2 || digits.len() > 12 {
        return None;
    }
    let mut acc = 0u64;
    for &d in digits {
        if !(2..=9).contains(&d) {
            return None;
        }
        acc = (acc << 4) | u64::from(d);
    }
    Some(acc)
}

fn fnv1a(text: &str) -> u64 {
    let mut h = 0xcbf29ce484222325u64;
    for &b in text.as_bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn pack_prefix1(c0: char) -> u64 {
    u64::from(u32::from(c0))
}

fn pack_prefix2(c0: char, c1: char) -> u64 {
    (u64::from(u32::from(c0)) << 32) | u64::from(u32::from(c1))
}

impl LexiconAux {
    pub(crate) fn build(dictionary: &StaticDictionary) -> Self {
        let mut qwerty_acronyms: HashMap<u64, TopEntries> = HashMap::with_capacity(16_384);
        let daily: HashSet<_> = include_str!("../../../shared-assets/dict_src/modern_daily.tsv")
            .lines()
            .filter_map(|line| {
                let mut fields = line.split('\t');
                let word = fields.next()?;
                let frequency = fields.nth(1)?.parse::<u32>().ok()?;
                (frequency >= 10_000).then_some(word)
            })
            .collect();
        let mut alternatives = HashMap::<u64, (u32, u16)>::new();
        let mut t9_acronyms: HashMap<u64, TopEntries> = HashMap::with_capacity(8_192);
        let mut word_hash_to_id: HashMap<u64, (u32, u16)> = HashMap::with_capacity(32_768);
        let mut prefix1_phrases: HashMap<u64, TopEntries> = HashMap::with_capacity(4_096);
        let mut prefix2_phrases: HashMap<u64, TopEntries> = HashMap::with_capacity(8_192);

        // Score two-character continuations by association as well as raw counts.
        // Clamp the discount for rare suffixes so they cannot dominate the list.
        let mut standalone = HashMap::<char, u16>::new();
        let mut endings = HashSet::new();
        for entry in dictionary.entries() {
            let n = entry.syllables().len();
            if n >= 3 {
                let mut chars = entry.word.chars().rev();
                if let (Some(last), Some(before)) = (chars.next(), chars.next()) {
                    endings.insert((last, entry.syllables().last().unwrap(), before));
                }
            }
            if n != 1 {
                continue;
            }
            if let Some(c) = entry.word.chars().next() {
                let freq = standalone.entry(c).or_default();
                *freq = (*freq).max(entry.frequency);
            }
        }
        let mut suffix_diversity = HashMap::new();
        for (ch, id, _) in endings {
            *suffix_diversity.entry((ch, id)).or_insert(0u16) += 1;
        }
        suffix_diversity.retain(|_, n| *n >= 30);
        suffix_diversity.shrink_to_fit();
        let mut associations = HashMap::<u64, TopEntries>::new();
        let mut q_buf = [0u8; 12];
        let mut q_digraph_buf = [0u8; 12];
        let mut t9_buf = [0u8; 12];

        for entry in dictionary.entries() {
            let log_p = log_probability(entry.frequency);
            // Both indexes require the same floor. Lower weights cannot
            // replace an existing entry because frequency is monotonic.
            if log_p < -14.6 {
                continue;
            }
            let h = fnv1a(entry.word);
            match word_hash_to_id.get_mut(&h) {
                Some(existing) => {
                    if entry.frequency > existing.1 {
                        *existing = (entry.id, entry.frequency);
                    }
                }
                None => {
                    word_hash_to_id.insert(h, (entry.id, entry.frequency));
                }
            }

            let syl_count = entry.syllables().len();
            if !(2..=12).contains(&syl_count) {
                continue;
            }

            // Build 1-letter initial & T9 initial keys (+ 2-letter zh/ch/sh key for 2..=4 syllable words)
            let mut valid = true;
            let mut d_len = 0usize;
            let mut has_digraph = false;
            for (idx, syl_id) in entry.syllables().enumerate() {
                let sp = syl_id.spelling().as_bytes();
                let Some(&first) = sp.first() else {
                    valid = false;
                    break;
                };
                if !first.is_ascii_lowercase() {
                    valid = false;
                    break;
                }
                q_buf[idx] = first;
                if let Some(d) = char_to_t9(char::from(first)) {
                    t9_buf[idx] = d;
                } else {
                    valid = false;
                    break;
                }
                if syl_count <= 4
                    && d_len + 2 <= 12
                    && sp.len() >= 2
                    && sp[1] == b'h'
                    && matches!(first, b'z' | b'c' | b's')
                {
                    q_digraph_buf[d_len] = first;
                    q_digraph_buf[d_len + 1] = b'h';
                    d_len += 2;
                    has_digraph = true;
                } else if d_len < 12 {
                    q_digraph_buf[d_len] = first;
                    d_len += 1;
                }
            }

            if valid {
                if let Ok(q_str) = std::str::from_utf8(&q_buf[..syl_count]) {
                    if let Some(q_key) = pack_qwerty_acronym(q_str) {
                        qwerty_acronyms
                            .entry(q_key)
                            .or_default()
                            .insert(entry.id, entry.frequency);
                        if syl_count >= 3
                            && !q_str.contains(['a', 'e', 'i', 'o', 'u', 'v'])
                            && q_str
                                .as_bytes()
                                .windows(2)
                                .any(|s| matches!(s, b"zh" | b"ch" | b"sh"))
                        {
                            let bonus = if daily.contains(entry.word) {
                                5 * 1024
                            } else if log_p >= -9.0 {
                                1024
                            } else {
                                0
                            };
                            if bonus > 0 {
                                let rank = entry.frequency.saturating_add(bonus);
                                let best = alternatives.entry(q_key).or_default();
                                if rank > best.1 {
                                    *best = (entry.id, rank);
                                }
                            }
                        }
                    }
                }
                if has_digraph && d_len <= 12 {
                    if let Ok(qd_str) = std::str::from_utf8(&q_digraph_buf[..d_len]) {
                        if let Some(qd_key) = pack_qwerty_acronym(qd_str) {
                            qwerty_acronyms
                                .entry(qd_key)
                                .or_default()
                                .insert(entry.id, entry.frequency);
                        }
                    }
                }
                if let Some(t9_key) = pack_t9_acronym(&t9_buf[..syl_count]) {
                    t9_acronyms
                        .entry(t9_key)
                        .or_default()
                        .insert(entry.id, entry.frequency);
                }
            }

            // Index multi-char phrase continuations for high-frequency phrases
            if log_p >= -12.4 {
                let mut chars = entry.word.chars();
                if let (Some(c0), Some(c1)) = (chars.next(), chars.next()) {
                    prefix1_phrases
                        .entry(pack_prefix1(c0))
                        .or_default()
                        .insert(entry.id, entry.frequency);
                    if chars.next().is_none() {
                        let standalone = standalone.get(&c1).copied().unwrap_or_default();
                        let floor = u16::MAX - 13 * 1024;
                        let discount = standalone.saturating_sub(floor) / 2;
                        associations
                            .entry(pack_prefix1(c0))
                            .or_default()
                            .insert(entry.id, entry.frequency.saturating_sub(discount));
                    } else {
                        prefix2_phrases
                            .entry(pack_prefix2(c0, c1))
                            .or_default()
                            .insert(entry.id, entry.frequency);
                    }
                }
            }
        }

        for (key, associated) in associations {
            let top = prefix1_phrases.get_mut(&key).expect("indexed phrase");
            let original = *top;
            top.len = 0;
            for &id in original
                .slice()
                .iter()
                .take(2)
                .chain(associated.slice().iter().take(6))
                .chain(original.slice())
            {
                if top.slice().len() == CAP {
                    break;
                }
                if !top.slice().contains(&id) {
                    top.ids[usize::from(top.len)] = id;
                    top.len += 1;
                }
            }
        }

        // Do not displace a digraph entry in the frequency index. Only
        // retain an alternate reading strong enough to beat the fourth
        // regular injection and absent from those four positions.
        let alternate_initials = alternatives
            .into_iter()
            .filter_map(|(key, (id, rank))| {
                let bucket = &qwerty_acronyms[&key];
                (rank > bucket.freqs[3] && !bucket.ids[..4].contains(&id)).then_some((key, id))
            })
            .collect();
        // Store only entry IDs. The mapped spelling remains the source of
        // truth for matching text, without a hash collision or frequency cut.
        let mut by_text = Vec::with_capacity(dictionary.len());
        by_text.extend(dictionary.entries().map(|entry| (entry.word, entry.id)));
        by_text.sort_unstable();
        let by_text = by_text.iter().map(|&(_, id)| id).collect();
        Self {
            by_text,
            alternate_initials,
            suffix_diversity,
            qwerty_acronyms: qwerty_acronyms.into(),
            t9_acronyms: t9_acronyms.into(),
            word_hash_to_id,
            prefix1_phrases: prefix1_phrases.into(),
            prefix2_phrases: prefix2_phrases.into(),
        }
    }

    pub(crate) fn qwerty_ids(&self, letters: &str) -> &[u32] {
        pack_qwerty_acronym(letters).map_or(&[], |k| self.qwerty_acronyms.get(k))
    }

    pub(crate) fn alternate_initial(&self, letters: &str) -> Option<u32> {
        self.alternate_initials
            .get(&pack_qwerty_acronym(letters)?)
            .copied()
    }

    pub(crate) fn t9_ids(&self, digits: &[u8]) -> &[u32] {
        pack_t9_acronym(digits).map_or(&[], |k| self.t9_acronyms.get(k))
    }

    pub(crate) fn entries_for_text<'a>(
        &'a self,
        dictionary: &'a StaticDictionary,
        text: &'a str,
    ) -> impl Iterator<Item = crate::dictionary::Entry<'a>> + 'a {
        let entry = move |id: u32| dictionary.entry(id as usize).unwrap();
        let start = self.by_text.partition_point(|&id| entry(id).word < text);
        self.by_text[start..]
            .iter()
            .copied()
            .map(entry)
            .take_while(move |e| e.word == text)
    }

    pub(crate) fn word_id(&self, dictionary: &StaticDictionary, word: &str) -> Option<u32> {
        let &(id, _) = self.word_hash_to_id.get(&fnv1a(word))?;
        let entry = dictionary.entry(id as usize)?;
        (entry.word == word).then_some(id)
    }

    pub(crate) fn suffix_diversity(&self, ch: char, id: crate::SyllableId) -> u16 {
        self.suffix_diversity.get(&(ch, id)).copied().unwrap_or(0)
    }

    pub(crate) fn prefix1_ids(&self, c0: char) -> &[u32] {
        self.prefix1_phrases.get(pack_prefix1(c0))
    }

    pub(crate) fn prefix2_ids(&self, c0: char, c1: char) -> &[u32] {
        self.prefix2_phrases.get(pack_prefix2(c0, c1))
    }
}
