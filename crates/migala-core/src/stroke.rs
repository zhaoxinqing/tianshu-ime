const INDEX: &[u8] = include_bytes!("../../../shared-assets/dicts/first_strokes.bin");

fn entry(index: usize) -> u32 {
    let start = index * 4;
    u32::from_le_bytes(INDEX[start..start + 4].try_into().unwrap())
}

/// Bitmap of first strokes (horizontal, vertical, left-falling, dot/right-falling,
/// turning) for the zero-based character position. Zero means unknown.
pub fn candidate_first_strokes(word: &str, slot: usize) -> u8 {
    let Some(character) = word.chars().nth(slot) else {
        return 0;
    };
    let codepoint = u32::from(character);
    let mut start = 0;
    let mut end = INDEX.len() / 4;
    while start < end {
        let middle = start + (end - start) / 2;
        let value = entry(middle);
        match (value >> 5).cmp(&codepoint) {
            std::cmp::Ordering::Less => start = middle + 1,
            std::cmp::Ordering::Greater => end = middle,
            std::cmp::Ordering::Equal => return (value & 31) as u8,
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_strokes_include_variants_and_non_bmp_characters() {
        assert_eq!(candidate_first_strokes("会议", 0), 4);
        assert_eq!(candidate_first_strokes("会议", 1), 8);
        assert_eq!(candidate_first_strokes("回忆", 0), 2);
        assert_eq!(candidate_first_strokes("柜子", 0), 1);
        assert_eq!(candidate_first_strokes("柜子", 1), 16);
        assert_eq!(candidate_first_strokes("以", 0), 2 | 16);
        assert_eq!(candidate_first_strokes("𠀀议", 1), 8);
        assert_eq!(candidate_first_strokes("𠀀", 0), 1);
        assert_eq!(candidate_first_strokes("🙂", 0), 0);
        assert_eq!(candidate_first_strokes("会", 1), 0);
    }

    #[test]
    fn index_contains_sorted_unique_scalars_with_nonempty_masks() {
        assert_eq!(INDEX.len() % 4, 0);
        let mut previous = 0;
        for index in 0..INDEX.len() / 4 {
            let value = entry(index);
            let codepoint = value >> 5;
            assert!(codepoint > previous && char::from_u32(codepoint).is_some());
            assert_ne!(value & 31, 0);
            previous = codepoint;
        }
    }
}
