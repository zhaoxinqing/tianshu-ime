//! Bounded, read-only candidate calibration. No candidate generation or user I/O.
use std::sync::LazyLock;

use crate::{
    dictionary::StaticDictionary, predict::is_cjk_ideograph, Candidate, InputMode, ShuangpinScheme,
};

const MAGIC: &[u8; 8] = b"MGLCB01\0";
const HEADER_BYTES: usize = 20;
const ROW_BYTES: usize = 24;
pub const MAX_ROWS: usize = 20_000;
const TABLE: &[u8] = include_bytes!("../data/context-code-bucket.bin");
const PRIOR: u32 = u32::MAX;
const WINDOW: usize = 8;
// Stage-1 scores are in log space. Keep the original order when the engine
// strongly prefers the incumbent; only a qualified conditional row gets more latitude.
const PRIOR_MAX_GAP: f32 = 3.0;
const CONTEXT_MAX_GAP: f32 = 4.0;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum CodeBucketMode {
    #[default]
    Off,
    PriorOnly,
    PriorAndPrevious,
}

/// Exact packed keys (no hash collisions). Four bits/digit; mode in bit 63.
/// Long codes (>15 digits), QWERTY and delimiter keys are deliberately unsupported.
#[doc(hidden)]
pub fn packed_code(mode: InputMode, digits: impl IntoIterator<Item = u8>) -> Option<u64> {
    let mut code = 0u64;
    for (i, digit) in digits.into_iter().enumerate() {
        if i == 15 || !(2..=9).contains(&digit) {
            return None;
        }
        code = (code << 4) | u64::from(digit);
    }
    if code == 0 {
        return None;
    }
    match mode {
        InputMode::T9Shuangpin => Some(code),
        InputMode::T9Quanpin => Some(code | (1 << 63)),
        InputMode::QwertyQuanpin => None,
    }
}

/// Generator interface. One qualified winner per code/preceding word. None is
/// the independent code prior. IDs are specific to the dictionary checksum.
#[doc(hidden)]
#[derive(Clone, Copy, Debug)]
pub struct Row {
    pub code: u64,
    pub previous: Option<u32>,
    pub candidate: u32,
    pub support: u32,
    pub total: u32,
}

impl Row {
    fn key(self) -> (u64, u32) {
        (self.code, self.previous.unwrap_or(PRIOR))
    }
}

#[doc(hidden)]
pub fn qualified(support: u32, total: u32) -> bool {
    support >= 2 && support <= total && u64::from(support) * 3 >= u64::from(total) * 2
}

fn scheme_checksum(scheme: &ShuangpinScheme) -> u32 {
    let mut hash = crc32fast::Hasher::new();
    for i in 0..crate::syllables().len() {
        hash.update(
            &scheme
                .encode(crate::SyllableId::from_raw(i as u16).unwrap())
                .digits(),
        );
    }
    hash.finalize()
}

#[doc(hidden)]
pub fn encode_table(
    dict: &StaticDictionary,
    scheme: &ShuangpinScheme,
    rows: &mut [Row],
) -> Vec<u8> {
    assert!(rows.len() <= MAX_ROWS);
    rows.sort_unstable_by_key(|row| row.key());
    assert!(rows.windows(2).all(|p| p[0].key() < p[1].key()));
    let mut bytes = Vec::with_capacity(HEADER_BYTES + ROW_BYTES * rows.len());
    bytes.extend_from_slice(MAGIC);
    bytes.extend_from_slice(&dict.content_checksum().to_le_bytes());
    bytes.extend_from_slice(&scheme_checksum(scheme).to_le_bytes());
    bytes.extend_from_slice(&(rows.len() as u32).to_le_bytes());
    for row in rows {
        assert!(qualified(row.support, row.total));
        bytes.extend_from_slice(&row.code.to_le_bytes());
        bytes.extend_from_slice(&row.key().1.to_le_bytes());
        bytes.extend_from_slice(&row.candidate.to_le_bytes());
        bytes.extend_from_slice(&row.support.to_le_bytes());
        bytes.extend_from_slice(&row.total.to_le_bytes());
    }
    bytes
}

fn u32_at(bytes: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap())
}

fn u64_at(bytes: &[u8], offset: usize) -> u64 {
    u64::from_le_bytes(bytes[offset..offset + 8].try_into().unwrap())
}

fn row_key(row: &[u8]) -> (u64, u32) {
    (u64_at(row, 0), u32_at(row, 8))
}

pub(crate) struct Table {
    dict_checksum: u32,
    scheme_checksum: u32,
    rows: &'static [u8],
}

impl Table {
    fn parse(bytes: &'static [u8]) -> Option<Self> {
        if bytes.get(..8)? != MAGIC || bytes.len() < HEADER_BYTES {
            return None;
        }
        let count = u32_at(bytes, 16) as usize;
        if count > MAX_ROWS || bytes.len() != HEADER_BYTES + count * ROW_BYTES {
            return None;
        }
        let rows = &bytes[HEADER_BYTES..];
        let mut last = None;
        for row in rows.chunks_exact(ROW_BYTES) {
            let key = row_key(row);
            if last.is_some_and(|prev| prev >= key) || !qualified(u32_at(row, 16), u32_at(row, 20))
            {
                return None;
            }
            last = Some(key);
        }
        Some(Self {
            dict_checksum: u32_at(bytes, 8),
            scheme_checksum: u32_at(bytes, 12),
            rows,
        })
    }

    pub(crate) fn compatible(
        dict: &StaticDictionary,
        scheme: &ShuangpinScheme,
    ) -> Option<&'static Self> {
        static VALIDATED: LazyLock<Option<Table>> = LazyLock::new(|| Table::parse(TABLE));
        let table = VALIDATED.as_ref()?;
        (table.dict_checksum == dict.content_checksum()
            && table.scheme_checksum == scheme_checksum(scheme))
        .then_some(table)
    }

    fn winner(&self, code: u64, previous: u32) -> Option<u32> {
        let mut lo = 0;
        let mut hi = self.rows.len() / ROW_BYTES;
        let target = (code, previous);
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let row = &self.rows[mid * ROW_BYTES..][..ROW_BYTES];
            match row_key(row).cmp(&target) {
                std::cmp::Ordering::Less => lo = mid + 1,
                std::cmp::Ordering::Greater => hi = mid,
                std::cmp::Ordering::Equal => return Some(u32_at(row, 12)),
            }
        }
        None
    }

    pub(crate) fn apply(
        &self,
        mode: CodeBucketMode,
        code: u64,
        previous: u32,
        legacy_previous: Option<u32>,
        units: usize,
        dict: &StaticDictionary,
        candidates: &mut [Candidate],
    ) {
        // Preserve a first choice independently supported by the decoder's
        // existing contextual evidence. A sparse majority must not undo a
        // known transition (especially a context-free code prior).
        if let Some((prev, top_id)) =
            legacy_previous.zip(candidates.first().and_then(|c| dictionary_id(c, dict)))
        {
            if dict.bigram(prev, top_id).is_some() {
                return;
            }
        }
        let conditional = match mode {
            CodeBucketMode::Off => return,
            CodeBucketMode::PriorOnly => None,
            CodeBucketMode::PriorAndPrevious => self.winner(code, previous),
        };
        if conditional.is_some_and(|id| promote(candidates, units, dict, id, CONTEXT_MAX_GAP)) {
            return;
        }
        if let Some(id) = self.winner(code, PRIOR) {
            promote(candidates, units, dict, id, PRIOR_MAX_GAP);
        }
    }
}

/// The one table is embedded in read-only pages of the native library. No heap
/// copy, replaceable mapping, or per-engine table; max rounding at 64 KiB pages
/// is 589,824 bytes (including up to two partial pages).
pub fn code_bucket_table_bytes() -> usize {
    TABLE.len()
}

fn full_han(c: &Candidate, units: usize) -> bool {
    c.consumed_input_units() == units && !c.text.is_empty() && c.text.chars().all(is_cjk_ideograph)
}

fn protected(c: &Candidate) -> bool {
    c.pinned || c.user_boosted || c.corrected
}

fn dictionary_id(c: &Candidate, dict: &StaticDictionary) -> Option<u32> {
    let id = c.segment.last_static_id?;
    // WholeSentence can carry just its last segment's ID. Never treat it as
    // the ID for the entire string (same check for candidates from extensions).
    let entry = dict.entry(id as usize)?;
    (entry.word == c.text && entry.syllables().eq(c.segment.syllables.iter().copied()))
        .then_some(id)
}

pub(crate) fn observations(
    candidates: &[Candidate],
    units: usize,
    dict: &StaticDictionary,
    word: &str,
) -> Option<u32> {
    candidates
        .iter()
        .filter(|c| full_han(c, units))
        .take(WINDOW)
        .find(|c| c.text == word && !protected(c))
        .and_then(|c| dictionary_id(c, dict))
}

fn promote(
    candidates: &mut [Candidate],
    units: usize,
    dict: &StaticDictionary,
    winner: u32,
    max_gap: f32,
) -> bool {
    let Some(top) = candidates
        .first()
        .filter(|c| full_han(c, units) && !protected(c))
    else {
        return false;
    };
    let mut indexes = [0usize; WINDOW];
    let mut len = 0;
    for (i, c) in candidates.iter().enumerate() {
        // Never move anything across a protected choice. Partial and non-Han
        // slots retain their exact indices; same-span full Han slots rotate.
        if protected(c) {
            break;
        }
        if !full_han(c, units) {
            continue;
        }
        if len == WINDOW {
            break;
        }
        if c.consumed_syllables == top.consumed_syllables && dictionary_id(c, dict) == Some(winner)
        {
            let gap = top.score - c.score;
            if !gap.is_finite() || gap > max_gap {
                return false;
            }
            let mut from = i;
            for &to in indexes[..len].iter().rev() {
                candidates.swap(to, from);
                from = to;
            }
            return true;
        }
        if c.consumed_syllables != top.consumed_syllables {
            break;
        }
        indexes[len] = i;
        len += 1;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn promotion_is_stable_bounded_and_respects_existing_priorities() {
        use crate::{
            dictionary::{write_dict, DictEntry},
            session::CommittedSegment,
            CandidateKind, SyllableId,
        };
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("dict.bin");
        let syllable = SyllableId::parse("shi").unwrap();
        let entries: Vec<_> = "是市事式士视试室世"
            .chars()
            .map(|c| DictEntry {
                word: c.to_string(),
                syllables: vec![syllable],
                frequency: 99,
            })
            .collect();
        write_dict(&path, &entries, &[]).unwrap();
        let dict = unsafe { StaticDictionary::open(path).unwrap() };
        let mut list: Vec<_> = dict
            .entries()
            .map(|entry| Candidate {
                kind: CandidateKind::Character,
                text: entry.word.into(),
                pinyin: "shi".into(),
                score: 1.0,
                consumed_syllables: 1,
                pinned: false,
                corrected: false,
                user_boosted: false,
                segment: CommittedSegment {
                    last_static_id: Some(entry.id),
                    consumed_units: 2,
                    syllables: vec![syllable],
                    ..Default::default()
                },
            })
            .collect();
        list.insert(1, Candidate::extension("partial".into()));
        let intact = list.clone();
        assert!(!promote(&mut list, 2, &dict, 8, PRIOR_MAX_GAP)); // ninth full Han choice
        assert_eq!(list, intact);
        list[2].score = 100.0;
        list[0].score = 104.0;
        assert!(!promote(&mut list, 2, &dict, 1, PRIOR_MAX_GAP));
        list[2].pinned = true;
        assert!(!promote(&mut list, 2, &dict, 2, PRIOR_MAX_GAP));
        list[2].pinned = false;
        list = intact;
        let before = list.clone();
        assert!(promote(&mut list, 2, &dict, 2, PRIOR_MAX_GAP));
        assert_eq!(list[0], before[3]);
        assert_eq!(list[1], before[1]); // no movement of partial/non-Han slots
        assert_eq!(list[2], before[0]);
        assert_eq!(list[3], before[2]);
        assert_eq!(list[4..], before[4..]);
    }

    #[test]
    fn exact_codes_and_conservative_majority() {
        assert_ne!(
            packed_code(InputMode::T9Shuangpin, [2, 3]),
            packed_code(InputMode::T9Quanpin, [2, 3])
        );
        assert_ne!(
            packed_code(InputMode::T9Shuangpin, [2, 3]),
            packed_code(InputMode::T9Shuangpin, [2, 3, 2])
        );
        assert_eq!(packed_code(InputMode::T9Shuangpin, [2; 16]), None);
        assert_eq!(packed_code(InputMode::QwertyQuanpin, [2, 3]), None);
        assert_eq!(packed_code(InputMode::T9Quanpin, [2, 1, 3]), None);
        assert!(qualified(2, 3));
        assert!(!qualified(1, 1));
        assert!(!qualified(2, 4));
        assert!(!qualified(3, 2));
        assert!(HEADER_BYTES + MAX_ROWS * ROW_BYTES + 2 * 65536 + 4096 <= 640_000);
    }
}
