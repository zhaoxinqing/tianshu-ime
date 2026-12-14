use std::collections::HashMap;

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

/// Compact zero-heap-item auxiliary index built once per `StaticDictionary`:
/// 1) 26-key Super Jianpin acronym lookup (`aq` -> 安全, `da` -> 答案, `ylsf` -> 一路顺风, `zhrmghg` -> 中华人民共和国)
/// 2) 9-key T9 Super Jianpin acronym lookup (`9573` -> 一路顺风, `2497` -> 不好意思, `7496` -> 人工智能)
/// 3) Fast word -> static `id` + 1/2-char prefix -> phrase continuation lookup for Post-Commit Next-Word Prediction!
///
/// Total dirty memory footprint is ~1.5 MB (`u64` keys -> inline 40-byte structs), well within
/// the iOS `UIInputViewController` 60 MB Jetsam ceiling.
pub(crate) struct LexiconAux {
    qwerty_acronyms: HashMap<u64, TopEntries>,
    t9_acronyms: HashMap<u64, TopEntries>,
    word_hash_to_id: HashMap<u64, (u32, u16)>,
    prefix1_phrases: HashMap<u64, TopEntries>,
    prefix2_phrases: HashMap<u64, TopEntries>,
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
        let mut t9_acronyms: HashMap<u64, TopEntries> = HashMap::with_capacity(8_192);
        let mut word_hash_to_id: HashMap<u64, (u32, u16)> = HashMap::with_capacity(32_768);
        let mut prefix1_phrases: HashMap<u64, TopEntries> = HashMap::with_capacity(4_096);
        let mut prefix2_phrases: HashMap<u64, TopEntries> = HashMap::with_capacity(8_192);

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
                    if chars.next().is_some() {
                        prefix2_phrases
                            .entry(pack_prefix2(c0, c1))
                            .or_default()
                            .insert(entry.id, entry.frequency);
                    }
                }
            }
        }

        Self {
            qwerty_acronyms,
            t9_acronyms,
            word_hash_to_id,
            prefix1_phrases,
            prefix2_phrases,
        }
    }

    pub(crate) fn qwerty_ids(&self, letters: &str) -> &[u32] {
        pack_qwerty_acronym(letters)
            .and_then(|k| self.qwerty_acronyms.get(&k))
            .map_or(&[], TopEntries::slice)
    }

    pub(crate) fn t9_ids(&self, digits: &[u8]) -> &[u32] {
        pack_t9_acronym(digits)
            .and_then(|k| self.t9_acronyms.get(&k))
            .map_or(&[], TopEntries::slice)
    }

    pub(crate) fn word_id(&self, dictionary: &StaticDictionary, word: &str) -> Option<u32> {
        let &(id, _) = self.word_hash_to_id.get(&fnv1a(word))?;
        let entry = dictionary.entry(id as usize)?;
        (entry.word == word).then_some(id)
    }

    pub(crate) fn prefix1_ids(&self, c0: char) -> &[u32] {
        self.prefix1_phrases
            .get(&pack_prefix1(c0))
            .map_or(&[], TopEntries::slice)
    }

    pub(crate) fn prefix2_ids(&self, c0: char, c1: char) -> &[u32] {
        self.prefix2_phrases
            .get(&pack_prefix2(c0, c1))
            .map_or(&[], TopEntries::slice)
    }
}
