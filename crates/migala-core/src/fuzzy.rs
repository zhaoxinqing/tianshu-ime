use crate::SyllableId;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FuzzyConfig(pub u32);

impl FuzzyConfig {
    pub const Z_ZH: u32 = 1 << 0;
    pub const C_CH: u32 = 1 << 1;
    pub const S_SH: u32 = 1 << 2;
    pub const N_L: u32 = 1 << 3;
    pub const F_H: u32 = 1 << 4;
    pub const R_L: u32 = 1 << 5;
    pub const IN_ING: u32 = 1 << 6;
    pub const EN_ENG: u32 = 1 << 7;
    pub const AN_ANG: u32 = 1 << 8;
    pub const IAN_IANG: u32 = 1 << 9;
    pub const UAN_UANG: u32 = 1 << 10;

    pub const PENALTY: f32 = 0.85;
    pub const SHUANGPIN_PENALTY: f32 = 2.15;

    pub fn is_empty(self) -> bool {
        self.0 == 0
    }

    pub fn has(self, flag: u32) -> bool {
        (self.0 & flag) != 0
    }

    /// Expand a standard syllable into `(syllable, penalty)` pairs (`0.0` for exact,
    /// `PENALTY` for 1-step fuzzy variants enabled in `self`).
    pub fn expand(self, base: SyllableId) -> Vec<(SyllableId, f32)> {
        self.expand_with_penalty(base, Self::PENALTY)
    }

    /// Expand a standard syllable with a caller-specified per-step fuzzy penalty.
    pub fn expand_with_penalty(
        self,
        base: SyllableId,
        step_penalty: f32,
    ) -> Vec<(SyllableId, f32)> {
        if self.is_empty() {
            return vec![(base, 0.0)];
        }
        let s = base.spelling();
        let (init, fin) = split_initial_final(s);

        let mut inits = vec![(init, false)];
        match init {
            "z" if self.has(Self::Z_ZH) => inits.push(("zh", true)),
            "zh" if self.has(Self::Z_ZH) => inits.push(("z", true)),
            "c" if self.has(Self::C_CH) => inits.push(("ch", true)),
            "ch" if self.has(Self::C_CH) => inits.push(("c", true)),
            "s" if self.has(Self::S_SH) => inits.push(("sh", true)),
            "sh" if self.has(Self::S_SH) => inits.push(("s", true)),
            "n" => {
                if self.has(Self::N_L) {
                    inits.push(("l", true));
                }
            }
            "l" => {
                if self.has(Self::N_L) {
                    inits.push(("n", true));
                }
                if self.has(Self::R_L) {
                    inits.push(("r", true));
                }
            }
            "r" if self.has(Self::R_L) => inits.push(("l", true)),
            "f" if self.has(Self::F_H) => inits.push(("h", true)),
            "h" if self.has(Self::F_H) => inits.push(("f", true)),
            _ => {}
        }

        let mut fins = vec![(fin, false)];
        match fin {
            "in" if self.has(Self::IN_ING) => fins.push(("ing", true)),
            "ing" if self.has(Self::IN_ING) => fins.push(("in", true)),
            "en" if self.has(Self::EN_ENG) => fins.push(("eng", true)),
            "eng" if self.has(Self::EN_ENG) => fins.push(("en", true)),
            "an" if self.has(Self::AN_ANG) => fins.push(("ang", true)),
            "ang" if self.has(Self::AN_ANG) => fins.push(("an", true)),
            "ian" if self.has(Self::IAN_IANG) => fins.push(("iang", true)),
            "iang" if self.has(Self::IAN_IANG) => fins.push(("ian", true)),
            "uan" if self.has(Self::UAN_UANG) => fins.push(("uang", true)),
            "uang" if self.has(Self::UAN_UANG) => fins.push(("uan", true)),
            _ => {}
        }

        let mut out = Vec::with_capacity(inits.len() * fins.len() + 2);
        out.push((base, 0.0));
        let mut upsert = |id: SyllableId, pen: f32| {
            if let Some(existing) = out.iter_mut().find(|(eid, _)| *eid == id) {
                if pen < existing.1 {
                    existing.1 = pen;
                }
            } else {
                out.push((id, pen));
            }
        };

        for &(i_part, i_fuz) in &inits {
            for &(f_part, f_fuz) in &fins {
                if !i_fuz && !f_fuz {
                    continue;
                }
                let candidate = format!("{i_part}{f_part}");
                if let Some(id) = SyllableId::parse(&candidate) {
                    let steps = usize::from(i_fuz) + usize::from(f_fuz);
                    upsert(id, step_penalty * (steps as f32));
                }
            }
        }

        // Southern dialect u-medial labial/velar pairs (`f` <-> `hu`):
        // symmetric `fa<->hua`, `fei<->hui`, `fen<->hun`, `fang<->huang`, `feng<->hong`.
        if self.has(Self::F_H) {
            if let Some(mapped) = match s {
                "fa" => Some("hua"),
                "hua" => Some("fa"),
                "fei" => Some("hui"),
                "hui" => Some("fei"),
                "fen" => Some("hun"),
                "hun" => Some("fen"),
                "fang" => Some("huang"),
                "huang" => Some("fang"),
                "feng" => Some("hong"),
                "hong" => Some("feng"),
                _ => None,
            } {
                if let Some(id) = SyllableId::parse(mapped) {
                    upsert(id, step_penalty);
                }
            }
        }

        out
    }
}

fn split_initial_final(s: &str) -> (&str, &str) {
    for &digraph in &["zh", "ch", "sh"] {
        if let Some(rest) = s.strip_prefix(digraph) {
            return (digraph, rest);
        }
    }
    let first = s.as_bytes().first().copied().unwrap_or(0);
    if matches!(
        first,
        b'b' | b'p'
            | b'm'
            | b'f'
            | b'd'
            | b't'
            | b'n'
            | b'l'
            | b'g'
            | b'k'
            | b'h'
            | b'j'
            | b'q'
            | b'x'
            | b'r'
            | b'z'
            | b'c'
            | b's'
            | b'y'
            | b'w'
    ) {
        (&s[..1], &s[1..])
    } else {
        ("", s)
    }
}
