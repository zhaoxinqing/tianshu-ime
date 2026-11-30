use std::{collections::HashMap, fs::File, path::Path};

use crc32fast::Hasher;
use memmap2::Mmap;

use crate::{invalid, Candidate, Result, SyllableId};

pub const MAGIC: &[u8; 8] = b"MIGDICT\0";
pub const VERSION: u16 = 1;
pub const HEADER_LEN: usize = 64;
type CodeIndex = HashMap<Vec<u8>, Vec<usize>>;

#[derive(Debug, Clone)]
pub struct DictEntry {
    pub word: String,
    pub syllables: Vec<SyllableId>,
    pub frequency: u16,
}

#[derive(Debug)]
pub struct StaticDictionary {
    mmap: Mmap,
    entries: Vec<DictEntry>,
    by_code: CodeIndex,
}

impl StaticDictionary {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let file = File::open(path)?;
        // SAFETY: the mapping is read-only and all accesses below are bounds checked.
        let mmap = unsafe { Mmap::map(&file)? };
        let (entries, by_code) = parse(&mmap)?;
        Ok(Self {
            mmap,
            entries,
            by_code,
        })
    }

    pub fn entries(&self) -> &[DictEntry] {
        &self.entries
    }

    pub fn candidates(&self, codes: &[u8]) -> Vec<Candidate> {
        let mut result: Vec<Candidate> = self
            .by_code
            .get(codes)
            .map(|ids| {
                ids.iter()
                    .map(|&id| {
                        Candidate::word(
                            self.entries[id].word.clone(),
                            self.entries[id].frequency as i32,
                        )
                    })
                    .collect()
            })
            .unwrap_or_default();
        result.sort_by(|a, b| b.score.total_cmp(&a.score));
        result
    }

    pub fn mapped_len(&self) -> usize {
        self.mmap.len()
    }
}

pub fn write_dict(
    path: impl AsRef<Path>,
    entries: &[DictEntry],
    bigrams: &[(u16, u16, u16)],
) -> Result<()> {
    let mut sequences = Vec::new();
    let mut strings = Vec::new();
    for entry in entries {
        sequences.push(entry.syllables.len() as u8);
        for syllable in &entry.syllables {
            sequences.extend_from_slice(&syllable.raw().to_le_bytes());
        }
        let offset = strings.len();
        if offset > u16::MAX as usize {
            return Err(invalid(
                "dictionary string pool exceeds 64 KiB in M1 format",
            ));
        }
        sequences.extend_from_slice(&(offset as u16).to_le_bytes());
        sequences.push((entry.frequency.min(255)) as u8);
        strings.extend_from_slice(entry.word.as_bytes());
        strings.push(0);
    }
    let mut bigram_bytes = Vec::with_capacity(bigrams.len() * 6);
    for &(from, to, weight) in bigrams {
        bigram_bytes.extend_from_slice(&from.to_le_bytes());
        bigram_bytes.extend_from_slice(&to.to_le_bytes());
        bigram_bytes.extend_from_slice(&weight.to_le_bytes());
    }
    let sequence_offset = HEADER_LEN as u32;
    let string_offset = sequence_offset + sequences.len() as u32;
    let bigram_offset = string_offset + strings.len() as u32;
    let mut bytes = vec![0u8; HEADER_LEN];
    bytes[0..8].copy_from_slice(MAGIC);
    bytes[8..10].copy_from_slice(&VERSION.to_le_bytes());
    bytes[12..16].copy_from_slice(&(entries.len() as u32).to_le_bytes());
    bytes[16..20].copy_from_slice(&sequence_offset.to_le_bytes());
    bytes[20..24].copy_from_slice(&string_offset.to_le_bytes());
    bytes[24..28].copy_from_slice(&bigram_offset.to_le_bytes());
    bytes[28..32].copy_from_slice(&(bigrams.len() as u32).to_le_bytes());
    bytes.extend_from_slice(&sequences);
    bytes.extend_from_slice(&strings);
    bytes.extend_from_slice(&bigram_bytes);
    let mut hasher = Hasher::new();
    hasher.update(&bytes[HEADER_LEN..]);
    bytes[32..36].copy_from_slice(&hasher.finalize().to_le_bytes());
    std::fs::write(path, bytes)?;
    Ok(())
}

fn parse(bytes: &[u8]) -> Result<(Vec<DictEntry>, CodeIndex)> {
    if bytes.len() < HEADER_LEN || &bytes[0..8] != MAGIC {
        return Err(invalid("invalid dictionary magic or short header"));
    }
    if u16::from_le_bytes([bytes[8], bytes[9]]) != VERSION {
        return Err(invalid("unsupported dictionary version"));
    }
    let count = u32_at(bytes, 12)? as usize;
    let sequence_offset = u32_at(bytes, 16)? as usize;
    let string_offset = u32_at(bytes, 20)? as usize;
    let bigram_offset = u32_at(bytes, 24)? as usize;
    if sequence_offset != HEADER_LEN
        || sequence_offset > string_offset
        || string_offset > bigram_offset
        || bigram_offset > bytes.len()
    {
        return Err(invalid("dictionary section offsets out of bounds"));
    }
    let expected = u32_at(bytes, 32)?;
    let mut hasher = Hasher::new();
    hasher.update(&bytes[HEADER_LEN..]);
    if hasher.finalize() != expected {
        return Err(invalid("dictionary checksum mismatch"));
    }
    let sequence_bytes = &bytes[sequence_offset..string_offset];
    let string_bytes = &bytes[string_offset..bigram_offset];
    let mut cursor = 0;
    let mut entries = Vec::with_capacity(count);
    let mut by_code: CodeIndex = HashMap::new();
    for index in 0..count {
        if cursor >= sequence_bytes.len() {
            return Err(invalid("truncated dictionary sequence index"));
        }
        let length = sequence_bytes[cursor] as usize;
        cursor += 1;
        let end = cursor
            .checked_add(
                length
                    .checked_mul(2)
                    .ok_or_else(|| invalid("sequence length overflow"))?,
            )
            .ok_or_else(|| invalid("sequence index overflow"))?;
        if end + 3 > sequence_bytes.len() {
            return Err(invalid("truncated dictionary sequence"));
        }
        let mut syllables = Vec::with_capacity(length);
        let mut code = Vec::with_capacity(length * 2);
        for chunk in sequence_bytes[cursor..end].chunks_exact(2) {
            let id = SyllableId::from_raw(u16::from_le_bytes([chunk[0], chunk[1]]))
                .ok_or_else(|| invalid("dictionary references unknown syllable"))?;
            syllables.push(id);
            code.extend_from_slice(&id.raw().to_le_bytes());
        }
        let offset = u16::from_le_bytes([sequence_bytes[end], sequence_bytes[end + 1]]) as usize;
        let frequency = u16::from_le_bytes([sequence_bytes[end + 2], 0]);
        let end_string = string_bytes[offset..]
            .iter()
            .position(|&b| b == 0)
            .ok_or_else(|| invalid("unterminated dictionary word"))?
            + offset;
        let word = std::str::from_utf8(&string_bytes[offset..end_string])
            .map_err(|_| invalid("dictionary word is not UTF-8"))?
            .to_owned();
        let entry = DictEntry {
            word,
            syllables,
            frequency,
        };
        by_code.entry(code).or_default().push(index);
        entries.push(entry);
        cursor = end + 3;
    }
    Ok((entries, by_code))
}

fn u32_at(bytes: &[u8], offset: usize) -> Result<u32> {
    bytes
        .get(offset..offset + 4)
        .and_then(|v| v.try_into().ok())
        .map(u32::from_le_bytes)
        .ok_or_else(|| invalid("dictionary header truncated"))
}
