use std::{cmp::Ordering, collections::BTreeMap, fs::File, io::Write, ops::Range, path::Path};

use memmap2::Mmap;

use crate::{invalid, scheme::INVENTORY, Result, SyllableId, MAX_SYLLABLES};

pub const MAGIC: &[u8; 8] = b"MGLDICT\0";
pub const VERSION: u32 = 1;
pub const HEADER_LEN: usize = 64;
const ENTRY_LEN: usize = 14;
const BIGRAM_LEN: usize = 10;

#[derive(Debug, Clone)]
pub struct DictEntry {
    pub word: String,
    pub syllables: Vec<SyllableId>,
    pub frequency: u16,
}

#[derive(Debug, Clone, Copy)]
pub struct Entry<'a> {
    pub id: u32,
    pub word: &'a str,
    pub frequency: u16,
    sequence: &'a [u8],
}

impl Entry<'_> {
    pub fn syllables(&self) -> impl ExactSizeIterator<Item = SyllableId> + '_ {
        self.sequence
            .chunks_exact(2)
            .map(|bytes| SyllableId::from_raw(u16_at(bytes, 0)).expect("validated syllable ID"))
    }
}

#[derive(Debug)]
struct Sections {
    entries: Range<usize>,
    syllables: Range<usize>,
    words: Range<usize>,
    bigrams: Range<usize>,
}

#[derive(Debug)]
pub struct StaticDictionary {
    mmap: Mmap,
    sections: Sections,
}

impl StaticDictionary {
    /// Opens an immutable dictionary inode. Install replacements through atomic rename.
    ///
    /// # Safety
    /// The caller must ensure the opened inode cannot be written or truncated for
    /// the lifetime of the mapping, including by other processes or via hard links.
    pub unsafe fn open(path: impl AsRef<Path>) -> Result<Self> {
        let file = File::open(path)?;
        // SAFETY: the caller guarantees inode stability. Validation covers file contents.
        let mmap = unsafe { Mmap::map(&file)? };
        let sections = validate(&mmap)?;
        Ok(Self { mmap, sections })
    }

    pub fn mapped_len(&self) -> usize {
        self.mmap.len()
    }
    pub fn len(&self) -> usize {
        self.sections.entries.len() / ENTRY_LEN
    }
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn entries(&self) -> impl Iterator<Item = Entry<'_>> {
        self.range(0..self.len())
    }

    pub fn range(&self, indices: Range<usize>) -> impl Iterator<Item = Entry<'_>> {
        indices.filter_map(|i| self.entry(i))
    }

    pub fn entry(&self, index: usize) -> Option<Entry<'_>> {
        read_entry(&self.mmap, &self.sections, index)
    }

    pub fn exact(&self, syllables: &[SyllableId]) -> impl Iterator<Item = Entry<'_>> {
        self.range(self.search(syllables, false))
    }

    pub fn prefix(&self, syllables: &[SyllableId]) -> Range<usize> {
        self.search(syllables, true)
    }

    fn search(&self, syllables: &[SyllableId], prefix: bool) -> Range<usize> {
        let compare = |index| {
            let record = self.record(index);
            let sequence = pool_slice(
                &self.mmap[self.sections.syllables.clone()],
                u32_at(record, 0),
                usize::from(record[4]) * 2,
            )
            .expect("validated syllable range");
            let mut ids = sequence.chunks_exact(2).map(|bytes| u16_at(bytes, 0));
            for syllable in syllables {
                match ids.next().map(|id| id.cmp(&syllable.raw())) {
                    Some(Ordering::Equal) => (),
                    Some(order) => return order,
                    None => return Ordering::Less,
                }
            }
            if prefix || ids.next().is_none() {
                Ordering::Equal
            } else {
                Ordering::Greater
            }
        };
        partition(0..self.len(), |i| compare(i).is_lt())..partition(0..self.len(), |i| {
            !compare(i).is_gt()
        })
    }

    // Narrow a known prefix range in one partition per bound. The first part
    // of a prefix range contains exact matches, before longer sequences.
    pub(crate) fn advance(
        &self,
        range: Range<usize>,
        depth: usize,
        id: SyllableId,
    ) -> Range<usize> {
        let syllable = |index| {
            let record = self.record(index);
            (depth < usize::from(record[4])).then(|| {
                u16_at(
                    &self.mmap[self.sections.syllables.clone()],
                    u32_at(record, 0) as usize + depth * 2,
                )
            })
        };
        let start = partition(range.clone(), |i| syllable(i) < Some(id.raw()));
        start..partition(start..range.end, |i| syllable(i) <= Some(id.raw()))
    }

    pub(crate) fn exact_end(&self, range: Range<usize>, depth: usize) -> usize {
        partition(range, |i| usize::from(self.record(i)[4]) == depth)
    }

    fn record(&self, index: usize) -> &[u8] {
        let offset = self.sections.entries.start + index * ENTRY_LEN;
        &self.mmap[offset..offset + ENTRY_LEN]
    }

    pub fn bigram(&self, from: u32, to: u32) -> Option<u16> {
        let bytes = &self.mmap[self.sections.bigrams.clone()];
        let record = |i| &bytes[i * BIGRAM_LEN..(i + 1) * BIGRAM_LEN];
        let count = bytes.len() / BIGRAM_LEN;
        let index = partition(0..count, |i| key(record(i)) < (from, to));
        (index < count && key(record(index)) == (from, to)).then(|| u16_at(record(index), 8))
    }

    pub fn bigrams_from(&self, from: u32) -> impl Iterator<Item = (u32, u16)> + '_ {
        let bytes = &self.mmap[self.sections.bigrams.clone()];
        let record = move |i: usize| &bytes[i * BIGRAM_LEN..(i + 1) * BIGRAM_LEN];
        let count = bytes.len() / BIGRAM_LEN;
        let start = partition(0..count, |i| u32_at(record(i), 0) < from);
        let end = partition(start..count, |i| u32_at(record(i), 0) <= from);
        (start..end).map(move |i| {
            let rec = record(i);
            (u32_at(rec, 4), u16_at(rec, 8))
        })
    }
}

fn partition(mut range: Range<usize>, mut predicate: impl FnMut(usize) -> bool) -> usize {
    while range.start < range.end {
        let mid = range.start + (range.end - range.start) / 2;
        if predicate(mid) {
            range.start = mid + 1;
        } else {
            range.end = mid;
        }
    }
    range.start
}

fn read_entry<'a>(bytes: &'a [u8], sections: &Sections, index: usize) -> Option<Entry<'a>> {
    let records = &bytes[sections.entries.clone()];
    let start = index.checked_mul(ENTRY_LEN)?;
    let record = records.get(start..start.checked_add(ENTRY_LEN)?)?;
    let sequence = pool_slice(
        &bytes[sections.syllables.clone()],
        u32_at(record, 0),
        usize::from(record[4]) * 2,
    )?;
    let word = pool_slice(
        &bytes[sections.words.clone()],
        u32_at(record, 8),
        usize::from(u16_at(record, 12)),
    )?;
    Some(Entry {
        id: index as u32,
        word: std::str::from_utf8(word).ok()?,
        frequency: u16_at(record, 6),
        sequence,
    })
}

fn pool_slice(bytes: &[u8], offset: u32, len: usize) -> Option<&[u8]> {
    let start = offset as usize;
    bytes.get(start..start.checked_add(len)?)
}

fn u16_at(bytes: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([bytes[i], bytes[i + 1]])
}
fn u32_at(bytes: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(bytes[i..i + 4].try_into().expect("fixed record"))
}
fn key(record: &[u8]) -> (u32, u32) {
    (u32_at(record, 0), u32_at(record, 4))
}

fn checksum(bytes: &[u8]) -> u32 {
    let mut hasher = crc32fast::Hasher::new();
    hasher.update(&bytes[..52]);
    hasher.update(&[0; 4]);
    hasher.update(&bytes[56..]);
    hasher.finalize()
}

fn validate(bytes: &[u8]) -> Result<Sections> {
    if bytes.len() < HEADER_LEN || &bytes[..8] != MAGIC || u32_at(bytes, 8) != VERSION {
        return Err(invalid("invalid dictionary header or version"));
    }
    let legacy = u32_at(bytes, 56) == crc32fast::hash(INVENTORY.as_bytes());
    let mut cursor = HEADER_LEN;
    let mut section = |i| -> Result<Range<usize>> {
        let start = u32_at(bytes, i) as usize;
        let end = start
            .checked_add(u32_at(bytes, i + 4) as usize)
            .filter(|&end| end <= bytes.len());
        if start != cursor {
            return Err(invalid("dictionary sections are not contiguous"));
        }
        cursor = end.ok_or_else(|| invalid("dictionary section out of bounds"))?;
        Ok(start..cursor)
    };
    let sections = Sections {
        entries: section(20)?,
        syllables: section(28)?,
        words: section(36)?,
        bigrams: section(44)?,
    };
    let count = u32_at(bytes, 12) as usize;
    if cursor != bytes.len()
        || count == 0
        || count.checked_mul(ENTRY_LEN) != Some(sections.entries.len())
        || (u32_at(bytes, 16) as usize).checked_mul(BIGRAM_LEN) != Some(sections.bigrams.len())
        || (!legacy && u32_at(bytes, 56) != crate::scheme::inventory_hash())
        || u32_at(bytes, 60) != 0
        || checksum(bytes) != u32_at(bytes, 52)
    {
        return Err(invalid(
            "dictionary size, counts, inventory, or checksum mismatch",
        ));
    }
    let mut previous: Option<Entry<'_>> = None;
    let mut syll_offset = 0;
    let mut word_offset = 0;
    for (index, record) in bytes[sections.entries.clone()]
        .chunks_exact(ENTRY_LEN)
        .enumerate()
    {
        let entry = read_entry(bytes, &sections, index)
            .ok_or_else(|| invalid("invalid dictionary entry range or UTF-8"))?;
        if record[5] != 0
            || u32_at(record, 0) as usize != syll_offset
            || u32_at(record, 8) as usize != word_offset
            || entry.sequence.is_empty()
            || entry.sequence.len() > MAX_SYLLABLES * 2
            || entry.word.is_empty()
            || entry.sequence.chunks_exact(2).any(|s| {
                SyllableId::from_raw(u16_at(s, 0)).is_none()
                    || (legacy && usize::from(u16_at(s, 0)) >= crate::syllables().len())
            })
        {
            return Err(invalid("invalid dictionary entry metadata or syllable"));
        }
        if let Some(last) = previous {
            let order = last
                .syllables()
                .cmp(entry.syllables())
                .then_with(|| entry.frequency.cmp(&last.frequency))
                .then_with(|| last.word.cmp(entry.word));
            if !order.is_lt() {
                return Err(invalid("unsorted or duplicate dictionary entries"));
            }
        }
        syll_offset += entry.sequence.len();
        word_offset += entry.word.len();
        previous = Some(entry);
    }
    if syll_offset != sections.syllables.len() || word_offset != sections.words.len() {
        return Err(invalid("dictionary pools contain unindexed bytes"));
    }
    let mut previous = None;
    for record in bytes[sections.bigrams.clone()].chunks_exact(BIGRAM_LEN) {
        let pair = key(record);
        if pair.0 as usize >= count
            || pair.1 as usize >= count
            || previous.is_some_and(|last| last >= pair)
        {
            return Err(invalid("invalid or unsorted dictionary bigram"));
        }
        previous = Some(pair);
    }
    Ok(sections)
}

/// Bigram IDs index the input entries. The writer remaps them to sorted disk IDs.
pub fn write_dict(
    path: impl AsRef<Path>,
    entries: &[DictEntry],
    bigrams: &[(u32, u32, u16)],
) -> Result<()> {
    let path = path.as_ref();
    let mut order: Vec<_> = entries.iter().enumerate().collect();
    order.sort_unstable_by(|(_, a), (_, b)| {
        a.syllables
            .cmp(&b.syllables)
            .then(b.frequency.cmp(&a.frequency))
            .then(a.word.cmp(&b.word))
    });
    let mut records = Vec::new();
    let mut syllables = Vec::new();
    let mut words = Vec::new();
    let mut ids = vec![0; entries.len()];
    for (sorted, (original, entry)) in order.into_iter().enumerate() {
        ids[original] = as_u32(sorted)?;
        let syllable_count =
            u8::try_from(entry.syllables.len()).map_err(|_| invalid("too many syllables"))?;
        let word_len =
            u16::try_from(entry.word.len()).map_err(|_| invalid("dictionary word too long"))?;
        records.extend_from_slice(&as_u32(syllables.len())?.to_le_bytes());
        records.extend_from_slice(&[syllable_count, 0]);
        records.extend_from_slice(&entry.frequency.to_le_bytes());
        records.extend_from_slice(&as_u32(words.len())?.to_le_bytes());
        records.extend_from_slice(&word_len.to_le_bytes());
        for id in &entry.syllables {
            syllables.extend_from_slice(&id.raw().to_le_bytes());
        }
        words.extend_from_slice(entry.word.as_bytes());
    }
    let mut transitions = BTreeMap::new();
    for &(from, to, weight) in bigrams {
        let resolve = |id: u32| {
            ids.get(id as usize)
                .copied()
                .ok_or_else(|| invalid("unknown bigram entry ID"))
        };
        if transitions
            .insert((resolve(from)?, resolve(to)?), weight)
            .is_some()
        {
            return Err(invalid("duplicate bigram"));
        }
    }
    let mut bytes = vec![0; HEADER_LEN];
    bytes[..8].copy_from_slice(MAGIC);
    set(&mut bytes, 8, VERSION);
    set(&mut bytes, 12, as_u32(entries.len())?);
    set(&mut bytes, 16, as_u32(transitions.len())?);
    let mut transition_bytes = Vec::new();
    for ((from, to), weight) in transitions {
        transition_bytes.extend_from_slice(&from.to_le_bytes());
        transition_bytes.extend_from_slice(&to.to_le_bytes());
        transition_bytes.extend_from_slice(&weight.to_le_bytes());
    }
    for (index, section) in [records, syllables, words, transition_bytes]
        .into_iter()
        .enumerate()
    {
        let offset = as_u32(bytes.len())?;
        set(&mut bytes, 20 + index * 8, offset);
        set(&mut bytes, 24 + index * 8, as_u32(section.len())?);
        bytes.extend_from_slice(&section);
    }
    let extended = entries
        .iter()
        .flat_map(|e| &e.syllables)
        .any(|id| usize::from(id.raw()) >= crate::syllables().len());
    set(
        &mut bytes,
        56,
        if extended {
            crate::scheme::inventory_hash()
        } else {
            crc32fast::hash(INVENTORY.as_bytes())
        },
    );
    let crc = checksum(&bytes);
    set(&mut bytes, 52, crc);
    validate(&bytes)?;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut staging = tempfile::NamedTempFile::new_in(parent)?;
    staging.write_all(&bytes)?;
    staging.as_file().sync_all()?;
    staging.persist(path).map_err(|error| error.error)?;
    Ok(())
}

fn as_u32(n: usize) -> Result<u32> {
    u32::try_from(n).map_err(|_| invalid("dictionary exceeds 32-bit format bounds"))
}
fn set(bytes: &mut [u8], offset: usize, value: u32) {
    bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
}

pub fn quantize_log_probability(probability: f64) -> u16 {
    if !probability.is_finite() {
        return 0;
    }
    u16::MAX - (-probability.clamp(f64::MIN_POSITIVE, 1.0).ln() * 1024.0).round() as u16
}

pub fn log_probability(weight: u16) -> f32 {
    -f32::from(u16::MAX - weight) / 1024.0
}
