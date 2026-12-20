//! Character-level backoff across adjacent dictionary words. Each entry in
//! the read-only table stores the full key and a signed Q10 log-lift.
const TABLE: &[u8; 8 << 19] = include_bytes!("../../../shared-assets/dict_src/typing.bin");
const MASK: usize = (1 << 19) - 1;
pub(crate) const MAX_GAIN: f32 = 4.0;

fn lift(key: u64) -> f32 {
    let mut slot = (key.wrapping_mul(0x9e3779b97f4a7c15) >> 45) as usize;
    loop {
        let offset = slot * 8;
        let entry = u64::from_le_bytes(TABLE[offset..offset + 8].try_into().unwrap());
        if entry == 0 {
            return 0.0;
        }
        if entry >> 16 == key {
            return (entry as i16) as f32 / 1024.0;
        }
        slot = (slot + 1) & MASK;
    }
}

fn han(c: char) -> u32 {
    if ('一'..='鿿').contains(&c) {
        c as u32
    } else {
        0
    }
}

#[derive(Clone, Copy, Default)]
pub(crate) struct Tail(u32);

impl Tail {
    pub(crate) fn from_text(text: &str) -> Self {
        let mut chars = text.chars().rev();
        let last = chars.next().map_or(0, han);
        if last == 0 {
            return Self::default();
        }
        Self((chars.next().map_or(0, han) << 16) | last)
    }

    pub(crate) fn append(self, word: &str) -> Self {
        let mut chars = word.chars();
        let first = chars.next().map_or(0, han);
        if first != 0 && chars.as_str().is_empty() {
            Self((self.0 << 16) | first)
        } else {
            Self::from_text(word)
        }
    }

    // Only n-grams crossing the boundary are new evidence. A word's
    // internal character pairs already contribute to its dictionary prior.
    pub(crate) fn gain(self, word: &str) -> f32 {
        if self.0 == 0 {
            return 0.0;
        }
        let mut chars = word.chars();
        let first = chars.next().map_or(0, han);
        if first == 0 {
            return 0.0;
        }
        let pair = (self.0 << 16) | first;
        let mut score = 0.8 * lift(pair as u64);
        if self.0 > u16::MAX as u32 {
            score += lift(((self.0 as u64) << 16) | first as u64);
        }
        if let Some(second) = chars.next().map(han).filter(|&c| c != 0) {
            score += lift(((pair as u64) << 16) | second as u64);
        }
        score.clamp(-2.0, MAX_GAIN)
    }
}
