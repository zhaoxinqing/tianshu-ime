use crate::SyllableId;

const INDEX: &[u8] = include_bytes!("../../../shared-assets/dicts/tones.bin");

fn u32_at(offset: usize) -> usize {
    u32::from_le_bytes(INDEX[offset..offset + 4].try_into().unwrap()) as usize
}

fn lookup(word: &str, reading: &str, slot: usize) -> u8 {
    let count = u32_at(0);
    let base = 4 * (count + 2);
    let mut low = 0;
    let mut high = count;
    while low < high {
        let middle = low + (high - low) / 2;
        let start = base + u32_at(4 * (middle + 1));
        let end = base + u32_at(4 * (middle + 2));
        let row = &INDEX[start..end];
        let separator = row.iter().position(|&byte| byte == 0).unwrap();
        match row[..separator]
            .iter()
            .copied()
            .cmp(word.bytes().chain([b'\t']).chain(reading.bytes()))
        {
            std::cmp::Ordering::Less => low = middle + 1,
            std::cmp::Ordering::Greater => high = middle,
            std::cmp::Ordering::Equal => {
                return row[separator + 1..].get(slot).copied().unwrap_or(0);
            }
        }
    }
    0
}

/// Known tones for a candidate slot. A zero mask means the reading is unknown.
pub fn candidate_tones(word: &str, pinyin: &str, slot: usize) -> u8 {
    let word_len = word.chars().count();
    if slot >= word_len {
        return 0;
    }
    let syllables = pinyin.split_whitespace();
    if syllables.clone().count() != word_len {
        return 0;
    }

    // Engine readings already use canonical syllable spellings with one separating space.
    let mask = lookup(word, pinyin, slot);
    if mask != 0 {
        return mask;
    }
    let Some(canonical) = syllables
        .map(|syllable| SyllableId::parse(syllable).map(SyllableId::spelling))
        .collect::<Option<Vec<_>>>()
    else {
        return 0;
    };
    let reading = canonical.join(" ");
    // A missing phrase reading is unknown even when a character's tone is known in isolation.
    if reading == pinyin {
        return 0;
    }
    lookup(word, &reading, slot)
}

#[cfg(test)]
mod tests {
    use super::{candidate_tones, u32_at, INDEX};

    #[test]
    fn looks_up_exact_phrase_and_character_readings() {
        assert_eq!(candidate_tones("会议", "hui yi", 0), 1 << 3);
        assert_eq!(candidate_tones("回忆", "hui yi", 0), 1 << 1);
        assert_eq!(candidate_tones("柜子", "gui zi", 1), 1 << 4);
        assert_eq!(candidate_tones("走", "zou", 0), 1 << 2);
        assert_eq!(candidate_tones("说", "shui", 0), 1 << 3);
        assert_eq!(candidate_tones("说服", "shui fu", 0), 0);
        assert_eq!(candidate_tones("说服", "shui fu", 1), 0);
        assert_eq!(candidate_tones("说服", "shuo fu", 0), 1);
        assert_eq!(candidate_tones("说服", " SHUO\t  FU ", 0), 1);
        assert_eq!(candidate_tones("女", "NV", 0), (1 << 2) | (1 << 3));
    }

    #[test]
    fn handles_neutral_tones_and_unknown_readings() {
        assert_eq!(candidate_tones("妈妈", "ma ma", 1), 1 << 4);
        assert_eq!(candidate_tones("朋友", "peng you", 1), 1 << 4);
        assert_eq!(candidate_tones("嗯", "en", 0), 0);
        assert_eq!(candidate_tones("花儿", "huar", 0), 0);
        assert_eq!(candidate_tones("一", "yi", 0) & 1, 1);
        assert_eq!(candidate_tones("会议", "hui", 0), 0);
        assert_eq!(candidate_tones("会议", "hui yi", 2), 0);
        assert_eq!(candidate_tones("会议", "hui yi", usize::MAX), 0);
        assert_eq!(candidate_tones("", "", 0), 0);
    }

    #[test]
    fn embedded_index_has_sorted_unique_keys_and_complete_masks() {
        let count = u32_at(0);
        assert!(count > 0);
        let base = 4 * (count + 2);
        assert_eq!(u32_at(4), 0);
        assert_eq!(base + u32_at(4 * (count + 1)), INDEX.len());
        let mut previous = &[][..];
        for i in 0..count {
            let start = base + u32_at(4 * (i + 1));
            let end = base + u32_at(4 * (i + 2));
            let row = &INDEX[start..end];
            let split = row.iter().position(|&byte| byte == 0).unwrap();
            let (key, masks) = (&row[..split], &row[split + 1..]);
            assert!(previous < key);
            previous = key;
            let (word, reading) = std::str::from_utf8(key).unwrap().split_once('\t').unwrap();
            assert_eq!(masks.len(), word.chars().count());
            assert_eq!(masks.len(), reading.split(' ').count());
            assert!(masks.iter().all(|&mask| (1..32).contains(&mask)));
        }
    }
}
