use serde::{Deserialize, Serialize};

use crate::{
    acronym::LexiconAux,
    decoder::{decode, UserCache},
    dictionary::StaticDictionary,
    digit,
    english::suggest_words,
    full_pinyin::{self, t9_code_of, SyllableEdge},
    fuzzy::FuzzyConfig,
    invalid,
    predict::predict_next_words,
    user_dict::{pinyin_text, ENGLISH_TAG},
    DigitPair, Result, ShuangpinScheme, SyllableId, UserDict, UserWord, MAX_SYLLABLES,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum InputMode {
    #[default]
    T9Shuangpin,
    T9Quanpin,
    QwertyQuanpin,
    QwertyShuangpin(crate::QwertyScheme),
    FourteenQuanpin,
}

impl InputMode {
    fn letter(self, key: char) -> char {
        match self {
            Self::FourteenQuanpin => key,
            Self::QwertyShuangpin(profile) if profile.is_fourteen() => key,
            _ => key.to_ascii_lowercase(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub enum Position {
    Idle,
    OddPos,
    EvenPos,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub enum KeyAction {
    NoOp,
    Space,
    DirectPunctuation,
    Commit,
    LockDelimiter,
    Input,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub enum CandidateKind {
    WholeSentence,
    Word,
    Prefix,
    Character,
    Extension,
}

#[derive(Debug, Clone, Serialize)]
pub struct Candidate {
    pub text: String,
    pub score: f32,
    pub kind: CandidateKind,
    pub consumed_syllables: usize,
    pub pinyin: String,
    #[serde(rename = "consumed_units", serialize_with = "serialize_consumed_units")]
    pub(crate) segment: CommittedSegment,
    pub pinned: bool,
    pub corrected: bool,
    pub user_boosted: bool,
}

// Expose the same span select_candidate uses, without serializing the learning record.
fn serialize_consumed_units<S: serde::Serializer>(
    segment: &CommittedSegment,
    serializer: S,
) -> std::result::Result<S::Ok, S::Error> {
    serializer.serialize_u64(segment.consumed_units as u64)
}

impl Candidate {
    pub fn extension(text: String) -> Self {
        Self {
            text,
            score: 0.0,
            kind: CandidateKind::Extension,
            consumed_syllables: 0,
            pinyin: String::new(),
            segment: CommittedSegment::default(),
            pinned: false,
            corrected: false,
            user_boosted: false,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct PinyinCandidate {
    pub slot: usize,
    pub spelling: &'static str,
    pub score: Option<f32>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SessionSnapshot<'a> {
    pub mode: InputMode,
    pub position: Position,
    pub preedit: String,
    pub digits: &'a [u8],
    pub syllable_count: usize,
    pub boundaries: &'a [usize],
    pub locks: Vec<(usize, &'static str)>,
    pub focus_slot: Option<usize>,
    pub candidates: &'a [Candidate],
    pub ranking_slots: Vec<usize>,
    pub pinyin_candidates: &'a [PinyinCandidate],
    pub action: KeyAction,
    /// Text to insert for this operation only, including the latest partial selection.
    pub committed_text: Option<&'a str>,
    /// Entire learned composition on completion. Earlier segments were already inserted.
    pub completed_phrase: Option<&'a str>,
    /// Reading for a deferred learning record. The editor must accept the commit first.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deferred_reading: Option<&'a str>,
}

pub trait CandidateFilter: Send + Sync {
    fn priority(&self) -> i32 {
        0
    }
    fn filter(&self, candidates: &mut Vec<Candidate>);
}

pub trait EngineInterceptor: Send + Sync {
    fn intercept(&self, raw_input: &str, session: &InputSession) -> Option<Vec<Candidate>>;
}

/// Optional contextual / on-device neural LM reranking hook invoked on the top candidates.
pub trait ContextualReranker: Send + Sync {
    fn rerank(&self, committed_context: &str, top_candidates: &mut [Candidate]);
}

#[derive(Debug, Default, Clone)]
pub(crate) struct CommittedSegment {
    pub text: String,
    pub syllables: Vec<SyllableId>,
    pub last_static_id: Option<u32>,
    pub consumed_units: usize,
}

#[derive(Default, Clone)]
pub struct InputSession {
    pub(crate) mode: InputMode,
    pub(crate) digits: Vec<u8>,
    pub(crate) letters: String,
    pub(crate) raw_letters: String,
    pub(crate) locks: Vec<(usize, SyllableId)>,
    pub(crate) span_locks: Vec<(usize, usize, SyllableId)>,
    pub(crate) boundaries: Vec<usize>,
    pub(crate) focus_slot: Option<usize>,
    pub(crate) last_edited_slot: Option<usize>,
    pub(crate) fuzzy: FuzzyConfig,
    pub(crate) committed_segments: Vec<CommittedSegment>,
    uncertain_reading: bool,
}

impl InputSession {
    pub fn mode(&self) -> InputMode {
        self.mode
    }

    pub fn set_mode(&mut self, mode: InputMode) {
        if self.mode != mode {
            self.clear();
            self.mode = mode;
        }
    }

    pub fn position(&self) -> Position {
        match self.mode {
            InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => match self.total_units() {
                0 => Position::Idle,
                len if len % 2 == 1 => Position::OddPos,
                _ => Position::EvenPos,
            },
            InputMode::T9Quanpin => {
                if self.digits.is_empty() {
                    Position::Idle
                } else {
                    Position::EvenPos
                }
            }
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                if self.letters.is_empty() {
                    Position::Idle
                } else {
                    Position::EvenPos
                }
            }
        }
    }

    pub fn digits(&self) -> &[u8] {
        &self.digits
    }

    pub fn letters(&self) -> &str {
        &self.letters
    }

    pub(crate) fn total_units(&self) -> usize {
        match self.mode {
            InputMode::T9Shuangpin | InputMode::T9Quanpin => self.digits.len(),
            InputMode::QwertyQuanpin
            | InputMode::FourteenQuanpin
            | InputMode::QwertyShuangpin(_) => self.letters.len(),
        }
    }

    pub(crate) fn syllable_count(&self, top_candidate: Option<&Candidate>) -> usize {
        match self.mode {
            InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => {
                self.total_units().div_ceil(2)
            }
            InputMode::T9Quanpin | InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                if self.total_units() == 0 {
                    0
                } else {
                    top_candidate.map_or(1, |c| c.consumed_syllables.max(1))
                }
            }
        }
    }

    fn committed_syllables(&self) -> usize {
        self.committed_segments
            .iter()
            .map(|s| s.syllables.len())
            .sum()
    }

    fn push_shuangpin_digit(&mut self, key: u8) -> KeyAction {
        if self.digits.len() + self.committed_syllables() * 2 >= MAX_SYLLABLES * 2 {
            return KeyAction::NoOp;
        }
        self.focus_slot = None;
        self.last_edited_slot = None;
        self.digits.push(key);
        KeyAction::Input
    }

    fn push_quanpin_digit(&mut self, key: u8) -> KeyAction {
        let max_digits = MAX_SYLLABLES.saturating_sub(self.committed_syllables()) * 6;
        if self.digits.len() >= max_digits {
            return KeyAction::NoOp;
        }
        self.focus_slot = None;
        self.last_edited_slot = None;
        self.digits.push(key);
        KeyAction::Input
    }

    fn push_letter(&mut self, letter: char) -> KeyAction {
        let max_letters = MAX_SYLLABLES.saturating_sub(self.committed_syllables()) * 6;
        if self.letters.len() >= max_letters {
            return KeyAction::NoOp;
        }
        self.focus_slot = None;
        self.raw_letters.push(letter);
        self.letters.push(self.mode.letter(letter));
        KeyAction::Input
    }

    fn fourteen_end(&self, slot: usize, id: SyllableId) -> Option<usize> {
        crate::full_pinyin::build_qwerty_dag(&self.letters, &self.boundaries, &[], true)
            .get(slot)?
            .iter()
            .filter(|edge| edge.id == id)
            .map(|edge| edge.end)
            .max()
    }

    pub fn input_key(&mut self, key: char) -> KeyAction {
        self.input_key_for_scheme(key, false)
    }

    pub(crate) fn input_key_for_scheme(&mut self, key: char, allow_zero_final: bool) -> KeyAction {
        match self.mode {
            InputMode::T9Shuangpin => match (self.position(), digit(key)) {
                (Position::Idle, Some(0)) => KeyAction::Space,
                (Position::Idle, Some(1)) => KeyAction::DirectPunctuation,
                (Position::EvenPos, Some(0)) => KeyAction::Commit,
                (Position::OddPos, Some(0)) => {
                    if allow_zero_final {
                        self.push_shuangpin_digit(0)
                    } else {
                        KeyAction::Commit
                    }
                }
                (Position::EvenPos, Some(1)) => {
                    let boundary = self.digits.len() / 2;
                    if self.boundaries.last() != Some(&boundary) {
                        self.boundaries.push(boundary);
                    }
                    KeyAction::LockDelimiter
                }
                (Position::OddPos, Some(key @ 1..=9)) | (_, Some(key @ 2..=9)) => {
                    self.push_shuangpin_digit(key)
                }
                _ => KeyAction::NoOp,
            },
            InputMode::T9Quanpin => match (self.digits.is_empty(), digit(key)) {
                (true, Some(0)) => KeyAction::Space,
                (true, Some(1)) => KeyAction::DirectPunctuation,
                (false, Some(0)) => KeyAction::Commit,
                (false, Some(1)) => {
                    let boundary = self.digits.len();
                    if self.boundaries.last() != Some(&boundary) {
                        self.boundaries.push(boundary);
                    }
                    KeyAction::LockDelimiter
                }
                (_, Some(key @ 2..=9)) => self.push_quanpin_digit(key),
                _ => KeyAction::NoOp,
            },
            InputMode::QwertyShuangpin(profile) => match key {
                ' ' if self.letters.is_empty() => KeyAction::Space,
                ' ' => KeyAction::Commit,
                '\'' if self.position() == Position::EvenPos => {
                    let boundary = self.letters.len() / 2;
                    if self.boundaries.last() != Some(&boundary) {
                        self.boundaries.push(boundary);
                    }
                    KeyAction::LockDelimiter
                }
                ch if ch.is_ascii_alphabetic() || ch == ';' => {
                    let mut code = self.letters[self.letters.len() / 2 * 2..].to_owned();
                    code.push(self.mode.letter(ch));
                    if self.letters.len() + self.committed_syllables() * 2 >= MAX_SYLLABLES * 2
                        || profile.input_options(&code).is_empty()
                    {
                        return KeyAction::NoOp;
                    }
                    self.last_edited_slot = None;
                    self.push_letter(ch)
                }
                _ => KeyAction::NoOp,
            },
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => match key {
                ' ' if self.letters.is_empty() => KeyAction::Space,
                ' ' => KeyAction::Commit,
                '\'' => {
                    if self.letters.is_empty() {
                        KeyAction::NoOp
                    } else {
                        let boundary = self.letters.len();
                        if self.boundaries.last() != Some(&boundary) {
                            self.boundaries.push(boundary);
                        }
                        KeyAction::LockDelimiter
                    }
                }
                ch if ch.is_ascii_alphabetic() => self.push_letter(ch),
                _ => KeyAction::NoOp,
            },
        }
    }

    pub fn backspace(&mut self) {
        self.focus_slot = None;
        match self.mode {
            InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => {
                let slots = self.total_units() / 2;
                if self.position() == Position::EvenPos {
                    if self.boundaries.last() == Some(&slots) {
                        self.boundaries.pop();
                        return;
                    }
                    if self
                        .locks
                        .last()
                        .is_some_and(|(slot, _)| *slot + 1 == slots)
                    {
                        self.locks.pop();
                        return;
                    }
                }
                if self.mode == InputMode::T9Shuangpin {
                    self.digits.pop();
                } else {
                    self.letters.pop();
                    self.raw_letters.pop();
                }
                let remaining = self.total_units();
                self.locks.retain(|(slot, _)| *slot < remaining / 2);
                if remaining == 0 {
                    self.committed_segments.clear();
                    self.uncertain_reading = false;
                }
            }
            InputMode::T9Quanpin => {
                let len = self.digits.len();
                if self.boundaries.last() == Some(&len) && len > 0 {
                    self.boundaries.pop();
                    return;
                }
                if self
                    .span_locks
                    .last()
                    .is_some_and(|&(_, end, _)| end == len)
                    && len > 0
                {
                    self.span_locks.pop();
                    return;
                }
                self.digits.pop();
                let new_len = self.digits.len();
                self.boundaries.retain(|&b| b > 0 && b <= new_len);
                self.span_locks.retain(|&(_, end, _)| end <= new_len);
                if self.digits.is_empty() {
                    self.committed_segments.clear();
                    self.uncertain_reading = false;
                }
            }
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                let len = self.letters.len();
                if self.boundaries.last() == Some(&len) && len > 0 {
                    self.boundaries.pop();
                    return;
                }
                if self
                    .span_locks
                    .last()
                    .is_some_and(|&(_, end, _)| end == len)
                    && len > 0
                {
                    self.span_locks.pop();
                    return;
                }
                self.letters.pop();
                self.raw_letters.pop();
                let new_len = self.letters.len();
                self.boundaries.retain(|&b| b > 0 && b <= new_len);
                self.span_locks.retain(|&(_, end, _)| end <= new_len);
                if self.letters.is_empty() {
                    self.committed_segments.clear();
                    self.uncertain_reading = false;
                }
            }
        }
    }

    pub fn lock_syllable(
        &mut self,
        scheme: &ShuangpinScheme,
        slot: usize,
        syllable: SyllableId,
    ) -> Result<()> {
        match self.mode {
            InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => {
                let completed = self.total_units() / 2;
                if slot >= completed {
                    return Err(invalid("no complete syllable at this slot"));
                }
                if !self
                    .shuangpin_readings(scheme, slot)
                    .iter()
                    .any(|&(id, _)| id == syllable)
                {
                    return Err(invalid("syllable does not match slot code"));
                }
                match self.locks.binary_search_by_key(&slot, |(index, _)| *index) {
                    Ok(index) => self.locks[index].1 = syllable,
                    Err(index) => self.locks.insert(index, (slot, syllable)),
                }
                self.last_edited_slot = Some(slot);
                // Advance focus forward to next unlocked completed slot (`slot + 1 .. completed`),
                // without wrapping backward to `0` when user edited a later syllable!
                let next_unlocked =
                    ((slot + 1)..completed).find(|s| !self.locks.iter().any(|(idx, _)| idx == s));
                self.focus_slot = Some(next_unlocked.unwrap_or(slot));
                Ok(())
            }
            InputMode::T9Quanpin => {
                if slot >= self.digits.len() {
                    return Err(invalid("slot out of T9 digit bounds"));
                }
                let code = t9_code_of(syllable);
                let remaining = &self.digits[slot..];
                let end = if remaining.len() >= code.len() && &remaining[..code.len()] == code {
                    slot + code.len()
                } else if code.len() >= remaining.len() && &code[..remaining.len()] == remaining {
                    // Trailing prefix completion (e.g. user typed `94` and locked `zhong` `94664`)
                    self.digits.len()
                } else if !code.is_empty() && remaining[0] == code[0] {
                    // 1-digit jianpin lock
                    slot + 1
                } else {
                    return Err(invalid("syllable does not match T9 digits at slot"));
                };
                if self.boundaries.iter().any(|&b| b > slot && b < end) {
                    return Err(invalid("syllable crosses explicit delimiter"));
                }
                self.span_locks.retain(|&(start, _, _)| start < slot);
                self.span_locks.push((slot, end, syllable));
                self.focus_slot = None;
                Ok(())
            }
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                if slot >= self.letters.len() {
                    return Err(invalid("slot out of letter bounds"));
                }
                let spelling = syllable.spelling();
                let ascii_v = spelling.replace('ü', "v");
                let ascii_u = spelling.replace('ü', "u");
                let remaining = &self.letters[slot..];
                let end = if self.mode == InputMode::FourteenQuanpin {
                    self.fourteen_end(slot, syllable)
                        .ok_or_else(|| invalid("syllable does not match group"))?
                } else if remaining.len() >= ascii_v.len()
                    && (SyllableId::parse(&remaining[..ascii_v.len()]) == Some(syllable)
                        || crate::full_pinyin::qwerty_typo(&remaining[..ascii_v.len()])
                            .contains(&syllable))
                {
                    slot + ascii_v.len()
                } else if ascii_v.starts_with(remaining) || ascii_u.starts_with(remaining) {
                    // Trailing prefix completion (e.g. typed "zh" and locked "zhong")
                    self.letters.len()
                } else if remaining.len() >= 2
                    && matches!(&remaining[..2], "zh" | "ch" | "sh")
                    && ascii_v.starts_with(&remaining[..2])
                {
                    slot + 2
                } else if ascii_v.as_bytes().first() == remaining.as_bytes().first() {
                    slot + 1
                } else {
                    return Err(invalid("syllable does not match letters at slot"));
                };
                if self.boundaries.iter().any(|&b| b > slot && b < end) {
                    return Err(invalid("syllable crosses explicit delimiter"));
                }
                self.span_locks.retain(|&(start, _, _)| start < slot);
                self.span_locks.push((slot, end, syllable));
                self.focus_slot = None;
                Ok(())
            }
        }
    }

    pub(crate) fn shuangpin_options<'a>(
        &self,
        scheme: &'a ShuangpinScheme,
        slot: usize,
    ) -> &'a [SyllableId] {
        let start = slot * 2;
        let end = (start + 2).min(self.total_units());
        if let InputMode::QwertyShuangpin(profile) = self.mode {
            return profile.input_options(&self.letters[start..end]);
        }
        match self.digits[start..end] {
            [initial, rhyme] => {
                DigitPair::new(initial, rhyme).map_or(&[], |pair| scheme.decode(pair))
            }
            [initial] => scheme.prefix(initial),
            _ => &[],
        }
    }

    pub(crate) fn shuangpin_readings(
        &self,
        scheme: &ShuangpinScheme,
        slot: usize,
    ) -> Vec<(SyllableId, f32)> {
        let base = self.shuangpin_options(scheme, slot);
        if let InputMode::QwertyShuangpin(profile) = self.mode {
            let start = slot * 2;
            if profile.is_exact_alias(&self.letters[start..(start + 2).min(self.letters.len())]) {
                return vec![(base[0], 0.0)];
            }
        }
        crate::decoder::expand_slot_syllables(base, self.fuzzy)
    }

    pub(crate) fn quanpin_dag(&self) -> Vec<Vec<SyllableEdge>> {
        if self.mode == InputMode::T9Quanpin {
            full_pinyin::build_t9_quanpin_dag(&self.digits, &self.boundaries, &self.span_locks)
        } else {
            full_pinyin::build_qwerty_dag(
                &self.letters,
                &self.boundaries,
                &self.span_locks,
                self.mode == InputMode::FourteenQuanpin,
            )
        }
    }

    // Keep the decoder's actual key spans, including short final syllables.
    // Never cut the raw input before building the graph: a prefix selected in
    // longer input is not eligible for a new trailing completion at the cut.
    fn reading_paths(&self, scheme: &ShuangpinScheme, item: &Candidate) -> ReadingPaths {
        let units = item.segment.consumed_units;
        let mut paths = vec![Vec::new(); units];
        match self.mode {
            InputMode::QwertyShuangpin(_) | InputMode::T9Shuangpin => {
                for slot in 0..units.div_ceil(2) {
                    let start = slot * 2;
                    let end = (start + 2).min(units);
                    if let Some(&(_, id)) = self.locks.iter().find(|&&(i, _)| i == slot) {
                        paths[start].push((id, end));
                    } else {
                        for (id, _) in self.shuangpin_readings(scheme, slot) {
                            paths[start].push((id, end));
                        }
                    }
                }
            }
            _ => {
                for (start, edges) in self.quanpin_dag().iter().take(units).enumerate() {
                    for edge in edges {
                        if edge.end <= units && (!edge.corrected || item.corrected) {
                            for (id, _) in edge.readings(self.fuzzy) {
                                paths[start].push((id, edge.end));
                            }
                        }
                    }
                }
            }
        }
        ReadingPaths(paths)
    }

    // Fully spelled single characters take precedence over longer prefix
    // completions. A typed standalone m, for example, explicitly specifies m.
    fn single_ambiguity(
        &self,
        scheme: &ShuangpinScheme,
        item: &Candidate,
        lexicon: &ActiveReadings<'_>,
    ) -> Option<bool> {
        if item.corrected {
            return None;
        }
        let units = item.segment.consumed_units;
        let selected = *item.segment.syllables.first()?;
        let typed;
        let exact = match self.mode {
            InputMode::QwertyShuangpin(_) | InputMode::T9Shuangpin => {
                if self.locks.first().is_some_and(|&(slot, _)| slot == 0) {
                    return Some(false);
                }
                self.shuangpin_options(scheme, 0)
            }
            _ if self
                .span_locks
                .first()
                .is_some_and(|&(start, _, _)| start == 0) =>
            {
                return Some(false)
            }
            InputMode::T9Quanpin => full_pinyin::t9_exact(&self.digits[..units]),
            InputMode::FourteenQuanpin => full_pinyin::fourteen_exact(&self.letters[..units]),
            InputMode::QwertyQuanpin => {
                typed = SyllableId::parse(&self.letters[..units])?;
                std::slice::from_ref(&typed)
            }
        };
        // A fuzzy rule applies to the complete spellings of this span, not
        // their trailing completions. A selected completion falls through to
        // the normal path check, which also handles abbreviations and typos.
        let expanded;
        let options = if self.fuzzy.is_empty() {
            exact
        } else {
            let readings = match self.mode {
                InputMode::QwertyShuangpin(_) | InputMode::T9Shuangpin => {
                    self.shuangpin_readings(scheme, 0)
                }
                _ => crate::decoder::expand_slot_syllables(exact, self.fuzzy),
            };
            expanded = readings.into_iter().map(|(py, _)| py).collect::<Vec<_>>();
            &expanded
        };
        if !options.contains(&selected) {
            return None;
        }
        Some(
            options.len() > 1
                && lexicon
                    .for_word(&item.text)
                    .any(|alt| alt.len() == 1 && alt[0] != selected && options.contains(&alt[0])),
        )
    }

    fn ambiguous_selection(
        &self,
        item: &Candidate,
        scheme: &ShuangpinScheme,
        dict: &StaticDictionary,
        aux: &LexiconAux,
        users: &UserCache,
    ) -> bool {
        let ids = &item.segment.syllables;
        if ids.is_empty() {
            return false;
        }
        let lexicon = ActiveReadings { dict, aux, users };
        if ids.len() == 1 {
            if let Some(ambiguous) = self.single_ambiguity(scheme, item, &lexicon) {
                return ambiguous;
            }
        }
        if matches!(item.kind, CandidateKind::Word | CandidateKind::Prefix) {
            let mut paths = None;
            // A lexical edge confirms the word as a unit. Only other active
            // readings of this same word can make that selection ambiguous.
            return lexicon.for_word(&item.text).any(|alt| {
                alt.as_slice() != ids
                    && (paths
                        .get_or_insert_with(|| self.reading_paths(scheme, item))
                        .accepts(&alt)
                        || self.matches_initials(&alt, item.segment.consumed_units))
            });
        }
        // For generated text, carry ambiguity through all possible splits.
        // A different prefix only matters if the rest also reaches the cut.
        let paths = self.reading_paths(scheme, item);
        let mut states = vec![(0, false)];
        for (ch, &chosen) in item.text.chars().zip(ids) {
            let mut buffer = [0; 4];
            let word = ch.encode_utf8(&mut buffer);
            let mut alternatives = vec![chosen];
            for alt in lexicon.for_word(word) {
                if alt.len() == 1 && alt[0] != chosen {
                    alternatives.push(alt[0]);
                }
            }
            let mut next = Vec::new();
            for (start, changed) in states {
                for &(id, end) in paths.0.get(start).into_iter().flatten() {
                    let state = (end, changed || id != chosen);
                    if alternatives.contains(&id) && !next.contains(&state) {
                        next.push(state);
                    }
                }
            }
            states = next;
        }
        states.contains(&(item.segment.consumed_units, true))
    }

    fn matches_initials(&self, ids: &[SyllableId], units: usize) -> bool {
        if units != self.total_units()
            || !(2..=12).contains(&units)
            || !self.span_locks.is_empty()
            || !self.boundaries.is_empty()
        {
            return false;
        }
        match self.mode {
            InputMode::T9Quanpin => ids
                .iter()
                .map(|&id| t9_code_of(id)[0])
                .eq(self.digits.iter().copied()),
            InputMode::QwertyQuanpin => {
                if ids
                    .iter()
                    .map(|id| id.spelling().as_bytes()[0])
                    .eq(self.letters.bytes())
                {
                    return true;
                }
                ids.len() <= 4
                    && ids
                        .iter()
                        .flat_map(|id| {
                            let py = id.spelling();
                            let length =
                                if matches!(py.as_bytes().get(..2), Some(b"zh" | b"ch" | b"sh")) {
                                    2
                                } else {
                                    1
                                };
                            py[..length].bytes()
                        })
                        .eq(self.letters.bytes())
            }
            _ => false,
        }
    }

    fn consume_units(&mut self, units: usize, syllables: usize) {
        self.focus_slot = None;
        self.last_edited_slot = None;
        match self.mode {
            InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => {
                if self.mode == InputMode::T9Shuangpin {
                    self.digits.drain(..units.min(self.digits.len()));
                } else {
                    self.letters.drain(..units.min(self.letters.len()));
                    self.raw_letters.drain(..units.min(self.raw_letters.len()));
                }
                self.locks
                    .retain_mut(|(slot, _)| match slot.checked_sub(syllables) {
                        Some(index) => {
                            *slot = index;
                            true
                        }
                        None => false,
                    });
                self.boundaries
                    .retain_mut(|slot| match slot.checked_sub(syllables) {
                        Some(index) if index > 0 => {
                            *slot = index;
                            true
                        }
                        _ => false,
                    });
            }
            InputMode::T9Quanpin => {
                let cut = units.min(self.digits.len());
                self.digits.drain(..cut);
                self.boundaries.retain_mut(|b| match b.checked_sub(cut) {
                    Some(pos) if pos > 0 => {
                        *b = pos;
                        true
                    }
                    _ => false,
                });
                self.span_locks.retain_mut(|(start, end, _)| {
                    match (start.checked_sub(cut), end.checked_sub(cut)) {
                        (Some(s), Some(e)) => {
                            *start = s;
                            *end = e;
                            true
                        }
                        _ => false,
                    }
                });
            }
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                let cut = units.min(self.letters.len());
                self.letters.drain(..cut);
                self.raw_letters.drain(..cut.min(self.raw_letters.len()));
                self.boundaries.retain_mut(|b| match b.checked_sub(cut) {
                    Some(pos) if pos > 0 => {
                        *b = pos;
                        true
                    }
                    _ => false,
                });
                self.span_locks.retain_mut(|(start, end, _)| {
                    match (start.checked_sub(cut), end.checked_sub(cut)) {
                        (Some(s), Some(e)) => {
                            *start = s;
                            *end = e;
                            true
                        }
                        _ => false,
                    }
                });
            }
        }
    }

    fn clear(&mut self) {
        let mode = self.mode;
        let fuzzy = self.fuzzy;
        *self = Self {
            mode,
            fuzzy,
            ..Self::default()
        };
    }

    fn preedit(&self) -> String {
        match self.mode {
            InputMode::QwertyShuangpin(_) => {
                let mut text = self.letters.clone();
                for slot in self.boundaries.iter().rev() {
                    text.insert(slot * 2, '\'');
                }
                text
            }
            InputMode::T9Shuangpin => {
                let mut text = String::new();
                for (slot, pair) in self.digits.chunks(2).enumerate() {
                    if self.boundaries.contains(&slot) {
                        text.push('\'');
                    }
                    for &digit in pair {
                        text.push(char::from(b'0' + digit));
                    }
                }
                if self.boundaries.last() == Some(&self.digits.len().div_ceil(2))
                    && !self.digits.is_empty()
                {
                    text.push('\'');
                }
                text
            }
            InputMode::T9Quanpin => {
                let mut text = String::new();
                for (index, &digit) in self.digits.iter().enumerate() {
                    if index > 0 && self.boundaries.contains(&index) {
                        text.push('\'');
                    }
                    text.push(char::from(b'0' + digit));
                }
                if self.boundaries.last() == Some(&self.digits.len()) && !self.digits.is_empty() {
                    text.push('\'');
                }
                text
            }
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                let mut text = String::new();
                for (index, ch) in self.letters.chars().enumerate() {
                    if index > 0 && self.boundaries.contains(&index) {
                        text.push('\'');
                    }
                    text.push(ch);
                }
                if self.boundaries.last() == Some(&self.letters.len()) && !self.letters.is_empty() {
                    text.push('\'');
                }
                text
            }
        }
    }
}

struct ReadingPaths(Vec<Vec<(SyllableId, usize)>>);

impl ReadingPaths {
    fn accepts(&self, ids: &[SyllableId]) -> bool {
        let mut positions = vec![0];
        for &id in ids {
            let mut next = Vec::new();
            for start in positions {
                for &(candidate, end) in self.0.get(start).into_iter().flatten() {
                    if id == candidate && !next.contains(&end) {
                        next.push(end);
                    }
                }
            }
            if next.is_empty() {
                return false;
            }
            positions = next;
        }
        positions.contains(&self.0.len())
    }
}

struct ActiveReadings<'a> {
    dict: &'a StaticDictionary,
    aux: &'a LexiconAux,
    users: &'a UserCache,
}

impl ActiveReadings<'_> {
    fn for_word<'a>(&'a self, word: &'a str) -> impl Iterator<Item = Vec<SyllableId>> + 'a {
        let system = self
            .aux
            .entries_for_text(self.dict, word)
            .map(|entry| entry.syllables().collect::<Vec<_>>())
            .filter(move |ids| !self.users.blocked_reading(word, ids));
        system.chain(self.users.readings(word).map(<[SyllableId]>::to_vec))
    }
}

struct CompositionCheckpoint {
    session: InputSession,
    candidates: Vec<Candidate>,
    pinyin: Vec<PinyinCandidate>,
    extension_input: Option<String>,
    last_committed_static_id: Option<u32>,
    recent_context: String,
}

pub struct MigalaEngine {
    scheme: ShuangpinScheme,
    dictionary: StaticDictionary,
    aux: LexiconAux,
    user: UserDict,
    user_cache: UserCache,
    en_user_cache: Vec<UserWord>,
    user_cache_version: u64,
    session: InputSession,
    action: KeyAction,
    committed: Option<String>,
    completed: Option<String>,
    deferred_reading: Option<String>,
    candidates: Vec<Candidate>,
    pinyin: Vec<PinyinCandidate>,
    interceptors: Vec<Box<dyn EngineInterceptor>>,
    filters: Vec<Box<dyn CandidateFilter>>,
    reranker: Option<Box<dyn ContextualReranker>>,
    extension_input: Option<String>,
    checkpoint: Option<CompositionCheckpoint>,
    punctuation: Option<char>,
    last_committed_static_id: Option<u32>,
    recent_context: String,
}

impl MigalaEngine {
    pub fn new(scheme: ShuangpinScheme, dictionary: StaticDictionary, user: UserDict) -> Self {
        let aux = LexiconAux::build(&dictionary);
        Self {
            scheme,
            dictionary,
            aux,
            user,
            user_cache: UserCache::new(),
            en_user_cache: Vec::new(),
            user_cache_version: 0,
            session: InputSession::default(),
            action: KeyAction::NoOp,
            committed: None,
            completed: None,
            deferred_reading: None,
            candidates: Vec::new(),
            pinyin: Vec::new(),
            interceptors: Vec::new(),
            filters: Vec::new(),
            reranker: None,
            extension_input: None,
            checkpoint: None,
            punctuation: None,
            last_committed_static_id: None,
            recent_context: String::new(),
        }
    }

    pub fn mode(&self) -> InputMode {
        self.session.mode()
    }

    pub fn set_mode(&mut self, mode: InputMode) {
        if self.session.mode() != mode {
            self.checkpoint = None;
            self.clear_composition();
            self.session.set_mode(mode);
        }
    }

    pub fn add_interceptor(&mut self, interceptor: Box<dyn EngineInterceptor>) {
        self.interceptors.push(interceptor);
    }

    pub fn add_filter(&mut self, filter: Box<dyn CandidateFilter>) {
        self.filters.push(filter);
        self.filters.sort_by_key(|f| f.priority());
    }

    pub fn set_reranker(&mut self, reranker: Option<Box<dyn ContextualReranker>>) {
        self.reranker = reranker;
    }

    pub fn set_commit_punctuation(&mut self, punctuation: Option<char>) {
        self.punctuation = punctuation;
    }

    pub fn set_context(&mut self, committed_text: &str) {
        self.recent_context.clear();
        let trimmed: String = committed_text
            .chars()
            .rev()
            .take(64)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        self.last_committed_static_id = self.matching_last_word(&trimmed);
        self.recent_context = trimmed;
    }

    fn matching_last_word(&self, context: &str) -> Option<u32> {
        self.last_committed_static_id.filter(|&id| {
            self.dictionary
                .entry(id as usize)
                .is_some_and(|entry| context.ends_with(entry.word))
        })
    }

    pub fn clear_context(&mut self) {
        self.recent_context.clear();
        self.last_committed_static_id = None;
    }

    pub fn user_dict(&self) -> &UserDict {
        &self.user
    }

    fn ensure_user_cache(&mut self) -> Result<()> {
        let version = self.user.version();
        if self.user_cache_version != version {
            self.user.update_cache(
                self.user_cache_version,
                &mut self.user_cache,
                &mut self.en_user_cache,
            )?;
            self.user_cache_version = version;
        }
        Ok(())
    }

    fn committed_context(&self) -> String {
        if self.session.committed_segments.is_empty() {
            return self.recent_context.clone();
        }
        let mut ctx = self.recent_context.clone();
        for seg in &self.session.committed_segments {
            ctx.push_str(&seg.text);
        }
        ctx
    }

    fn append_recent_context(&mut self, text: &str) {
        self.recent_context.push_str(text);
        let char_count = self.recent_context.chars().count();
        if char_count > 64 {
            let skip = char_count - 64;
            if let Some((byte_idx, _)) = self.recent_context.char_indices().nth(skip) {
                self.recent_context.drain(..byte_idx);
            }
        }
    }

    /// Internal mobile transport. Keep public snapshots and the C JSON contract
    /// intact. Batch simple single scalars into columns so large homophone sets
    /// need neither a JSON object nor repeated field names per character.
    pub fn mobile_snapshot_json(&self) -> Result<String> {
        #[derive(Serialize, Default)]
        struct Characters<'a> {
            indices: Vec<usize>,
            text: String,
            pinyin: Vec<&'a str>,
            scores: Vec<f32>,
            units: Vec<usize>,
        }
        #[derive(Serialize)]
        struct Mobile<'a> {
            #[serde(flatten)]
            state: SessionSnapshot<'a>,
            characters: Characters<'a>,
        }
        let mut state = self.snapshot();
        if state.candidates.len() < 64 {
            return Ok(serde_json::to_string(&state)?);
        }
        let mut characters = Characters::default();
        let mut other = Vec::new();
        for (i, c) in self.candidates.iter().enumerate() {
            if c.kind == CandidateKind::Character
                && c.consumed_syllables == 1
                && !c.corrected
                && !c.pinned
                && !c.user_boosted
                && c.text.chars().count() == 1
            {
                characters.indices.push(i);
                characters.text.push_str(&c.text);
                characters.pinyin.push(&c.pinyin);
                characters.scores.push(c.score);
                characters.units.push(c.segment.consumed_units);
            } else {
                other.push(c.clone());
            }
        }
        state.candidates = &other;
        Ok(serde_json::to_string(&Mobile { state, characters })?)
    }

    pub fn snapshot(&self) -> SessionSnapshot<'_> {
        let locks: Vec<(usize, &'static str)> = match self.session.mode {
            InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => self
                .session
                .locks
                .iter()
                .map(|&(slot, id)| (slot, id.spelling()))
                .collect(),
            InputMode::T9Quanpin | InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => self
                .session
                .span_locks
                .iter()
                .map(|&(start, _, id)| (start, id.spelling()))
                .collect(),
        };
        SessionSnapshot {
            mode: self.session.mode,
            position: self.session.position(),
            preedit: self
                .extension_input
                .clone()
                .unwrap_or_else(|| self.session.preedit()),
            digits: &self.session.digits,
            syllable_count: self.session.syllable_count(self.candidates.first()),
            boundaries: &self.session.boundaries,
            locks,
            focus_slot: self.pinyin.first().map(|p| p.slot),
            candidates: &self.candidates,
            ranking_slots: self.ranking_slots(),
            pinyin_candidates: &self.pinyin,
            action: self.action,
            committed_text: self.committed.as_deref(),
            completed_phrase: self.completed.as_deref(),
            deferred_reading: self.deferred_reading.as_deref(),
        }
    }

    pub fn input_key(&mut self, key: char) -> Result<KeyAction> {
        self.input_key_with_learning(key, true)
    }

    /// Advance composition and return any completed phrase without writing to the user dictionary.
    pub fn input_key_deferred(&mut self, key: char) -> Result<KeyAction> {
        self.input_key_with_learning(key, false)
    }

    pub fn input_pinyin_letter(&mut self, letter: char) -> Result<KeyAction> {
        if matches!(
            self.session.mode,
            InputMode::T9Quanpin | InputMode::T9Shuangpin
        ) {
            self.set_mode(InputMode::QwertyQuanpin);
        }
        self.input_key_with_learning(letter, false)
    }

    /// Keep one rollback point for a deferred editor operation.
    pub fn checkpoint_composition(&mut self) -> Result<()> {
        if self.checkpoint.is_some() {
            return Err(invalid("composition checkpoint already exists"));
        }
        self.checkpoint = Some(CompositionCheckpoint {
            session: self.session.clone(),
            candidates: self.candidates.clone(),
            pinyin: self.pinyin.clone(),
            extension_input: self.extension_input.clone(),
            last_committed_static_id: self.last_committed_static_id,
            recent_context: self.recent_context.clone(),
        });
        Ok(())
    }

    /// Roll back when no edit was sent, or consume the checkpoint when it was used.
    pub fn settle_composition(&mut self, keep: bool) -> Result<()> {
        let checkpoint = self
            .checkpoint
            .take()
            .ok_or_else(|| invalid("no composition checkpoint"))?;
        if !keep {
            self.session = checkpoint.session;
            self.candidates = checkpoint.candidates;
            self.pinyin = checkpoint.pinyin;
            self.extension_input = checkpoint.extension_input;
            self.last_committed_static_id = checkpoint.last_committed_static_id;
            self.recent_context = checkpoint.recent_context;
            self.reset_event();
        }
        Ok(())
    }

    fn input_key_with_learning(&mut self, key: char, learn: bool) -> Result<KeyAction> {
        self.reset_event();
        let handled_natively = match self.session.mode {
            InputMode::T9Shuangpin | InputMode::T9Quanpin => digit(key).is_some(),
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                key.is_ascii_alphabetic() || matches!(key, '\'' | ' ')
            }
            InputMode::QwertyShuangpin(_) => {
                key.is_ascii_alphabetic() || matches!(key, ';' | '\'' | ' ')
            }
        };
        if self.extension_input.is_some() || !handled_natively {
            let mut raw = self
                .extension_input
                .clone()
                .unwrap_or_else(|| self.session.preedit());
            if raw.chars().count() >= MAX_SYLLABLES * 2 {
                return Ok(self.action);
            }
            raw.push(key);
            if self.intercept(&raw) {
                self.extension_input = Some(raw);
                self.action = KeyAction::Input;
            }
            return Ok(self.action);
        }
        if self.session.mode == InputMode::T9Shuangpin
            && key == '1'
            && self.session.position() == Position::EvenPos
        {
            if let Some(punctuation) = self.punctuation {
                if let Some(index) = self.full_candidate() {
                    self.select(index, learn)?;
                    self.committed
                        .get_or_insert_with(String::new)
                        .push(punctuation);
                    return Ok(self.action);
                }
            }
        }
        let allow_zero_final = self.scheme.has_finals(0);
        self.action = self.session.input_key_for_scheme(key, allow_zero_final);
        match self.action {
            KeyAction::Commit => {
                if let Some(index) = self.full_candidate() {
                    self.select(index, learn)?;
                } else {
                    self.action = KeyAction::NoOp;
                }
            }
            KeyAction::Space => self.committed = Some(" ".to_owned()),
            KeyAction::Input | KeyAction::LockDelimiter => self.refresh()?,
            _ => (),
        }
        Ok(self.action)
    }

    fn full_candidate(&self) -> Option<usize> {
        let total = self.session.total_units();
        if total == 0 {
            return None;
        }
        self.candidates
            .iter()
            .position(|c| c.segment.consumed_units == total)
            .or_else(|| (!self.candidates.is_empty()).then_some(0))
    }

    fn intercept(&mut self, raw: &str) -> bool {
        if let Some(candidates) = self
            .interceptors
            .iter()
            .find_map(|extension| extension.intercept(raw, &self.session))
        {
            self.candidates = candidates;
            self.pinyin.clear();
            self.filter_and_rerank();
            true
        } else {
            false
        }
    }

    pub fn backspace(&mut self) -> Result<()> {
        self.reset_event();
        if let Some(mut raw) = self.extension_input.take() {
            raw.pop();
            if !self.interceptors.is_empty() && self.intercept(&raw) {
                self.extension_input = Some(raw);
                return Ok(());
            }
        } else {
            self.session.backspace();
        }
        self.refresh()
    }

    pub fn clear(&mut self) {
        self.checkpoint = None;
        self.clear_composition();
    }

    fn clear_composition(&mut self) {
        self.reset_event();
        self.session.clear();
        self.extension_input = None;
        self.candidates.clear();
        self.pinyin.clear();
    }

    pub fn set_fuzzy(&mut self, flags: u32) -> Result<()> {
        self.reset_event();
        let next = FuzzyConfig(flags);
        if self.session.fuzzy != next {
            self.session.fuzzy = next;
            if self.session.total_units() > 0 {
                self.refresh()?;
            }
        }
        Ok(())
    }

    /// Focus the `syl_index`-th syllable in the active composition for targeted pinyin re-selection.
    pub fn focus_syllable(&mut self, syl_index: usize) -> Result<()> {
        self.reset_event();
        match self.session.mode {
            InputMode::T9Shuangpin | InputMode::QwertyShuangpin(_) => {
                let completed = self.session.total_units() / 2;
                if syl_index < completed {
                    self.session.focus_slot = Some(syl_index);
                    self.session.last_edited_slot = Some(syl_index);
                    self.refresh()?;
                }
            }
            InputMode::T9Quanpin => {
                let target_pos = self.quanpin_unit_offset(syl_index, true);
                if target_pos < self.session.digits.len() {
                    self.session
                        .span_locks
                        .retain(|&(start, _, _)| start < target_pos);
                    self.session.focus_slot = Some(target_pos);
                    self.refresh()?;
                }
            }
            InputMode::QwertyQuanpin | InputMode::FourteenQuanpin => {
                let target_pos = self.quanpin_unit_offset(syl_index, false);
                if target_pos < self.session.letters.len() {
                    self.session
                        .span_locks
                        .retain(|&(start, _, _)| start < target_pos);
                    self.session.focus_slot = Some(target_pos);
                    self.refresh()?;
                }
            }
        }
        Ok(())
    }

    fn quanpin_unit_offset(&self, syl_index: usize, t9: bool) -> usize {
        if syl_index == 0 {
            return 0;
        }
        if let Some(top) = self.candidates.first() {
            let mut cursor = 0usize;
            for (idx, &id) in top.segment.syllables.iter().enumerate() {
                if idx == syl_index {
                    return cursor;
                }
                if let Some(&(_, end, _)) = self
                    .session
                    .span_locks
                    .iter()
                    .find(|&&(start, _, _)| start == cursor)
                {
                    cursor = end;
                } else if self.session.mode == InputMode::FourteenQuanpin {
                    cursor = self.session.fourteen_end(cursor, id).unwrap_or(cursor + 1);
                } else if t9 {
                    let code = t9_code_of(id);
                    let rem = &self.session.digits[cursor.min(self.session.digits.len())..];
                    if rem.len() >= code.len() && &rem[..code.len()] == code {
                        cursor += code.len();
                    } else {
                        cursor += 1;
                    }
                } else {
                    let ascii = id.spelling().replace('ü', "v");
                    let rem = &self.session.letters[cursor.min(self.session.letters.len())..];
                    if rem.len() >= ascii.len()
                        && (SyllableId::parse(&rem[..ascii.len()]) == Some(id)
                            || crate::full_pinyin::qwerty_typo(&rem[..ascii.len()]).contains(&id))
                    {
                        cursor += ascii.len();
                    } else if rem.len() >= 2 && matches!(&rem[..2], "zh" | "ch" | "sh") {
                        cursor += 2;
                    } else {
                        cursor += 1;
                    }
                }
            }
        }
        0
    }

    pub fn lock_syllable(&mut self, slot: usize, spelling: &str) -> Result<()> {
        self.reset_event();
        let id = SyllableId::parse(spelling).ok_or_else(|| invalid("unknown syllable"))?;
        self.session.lock_syllable(&self.scheme, slot, id)?;
        self.refresh()
    }

    pub fn select_candidate(&mut self, index: usize) -> Result<()> {
        self.reset_event();
        self.select(index, true)
    }

    /// Advance composition and describe any completed learning record in the snapshot.
    pub fn select_candidate_deferred(&mut self, index: usize) -> Result<()> {
        self.reset_event();
        self.select(index, false)
    }

    fn select(&mut self, index: usize, learn: bool) -> Result<()> {
        self.ensure_user_cache()?;
        let candidate = self
            .candidates
            .get(index)
            .ok_or_else(|| invalid("candidate index out of range"))?;
        if self.extension_input.is_some() {
            let text = candidate.text.clone();
            self.clear_composition();
            self.committed = Some(text);
            self.action = KeyAction::Commit;
            return Ok(());
        }
        let consumed_units = candidate.segment.consumed_units;
        let syllable_count = candidate.segment.syllables.len();
        let total = self.session.total_units();
        if consumed_units == 0 || consumed_units > total {
            return Err(invalid("candidate has an invalid span"));
        }
        let uncertain = self.session.uncertain_reading
            || self.session.ambiguous_selection(
                candidate,
                &self.scheme,
                &self.dictionary,
                &self.aux,
                &self.user_cache,
            );
        let segment = CommittedSegment {
            text: candidate.text.clone(),
            ..candidate.segment.clone()
        };
        if consumed_units == total {
            let segments: Vec<&CommittedSegment> = self
                .session
                .committed_segments
                .iter()
                .chain(std::iter::once(&segment))
                .collect();
            let full: String = segments.iter().map(|part| part.text.as_str()).collect();
            let pure_mandarin = segments.iter().all(|part| !part.syllables.is_empty())
                && full.chars().all(|c| !c.is_ascii_alphabetic());
            if pure_mandarin && !uncertain {
                let reading = pinyin_text(
                    segments
                        .iter()
                        .flat_map(|part| part.syllables.iter().copied()),
                );
                if !reading.is_empty() && !self.user_cache.blocked(&full, &reading) {
                    if learn {
                        self.user.learn(&full, &reading, 1)?;
                    } else {
                        self.deferred_reading = Some(reading);
                    }
                }
            }
            self.last_committed_static_id = segment.last_static_id;
            self.append_recent_context(&full);
            self.completed = Some(full);
            self.session.clear();
        } else {
            self.session.uncertain_reading = uncertain;
            self.session.consume_units(consumed_units, syllable_count);
            self.session.committed_segments.push(segment.clone());
        }
        self.committed = Some(segment.text);
        self.action = KeyAction::Commit;
        self.refresh()
    }

    pub fn pin(&mut self, word: &str, pinyin: &str, value: bool) -> Result<()> {
        self.reset_event();
        self.user.set_pinned(word, pinyin, value)?;
        self.refresh()
    }

    pub fn block(&mut self, word: &str, pinyin: &str, value: bool) -> Result<()> {
        self.reset_event();
        self.user.set_blocked(word, pinyin, value)?;
        self.refresh()
    }

    pub fn import_tsv(&mut self, text: &str) -> Result<()> {
        self.reset_event();
        self.user.import_tsv(text)?;
        self.refresh()
    }

    /// Update candidates after another SQLite connection has committed a user-dictionary edit.
    pub fn refresh_user_dictionary(&mut self) -> Result<()> {
        self.reset_event();
        self.user.bump_version();
        self.refresh()
    }

    /// Snapshot the exclusions before dispatching an asynchronous model request.
    pub fn prediction_exclusions_json(&mut self, context: &str) -> Result<String> {
        self.ensure_user_cache()?;
        let excluded = self.user_cache.prediction_exclusions(context);
        Ok(serde_json::to_string(&excluded)?)
    }

    /// Generate Stage-1 post-commit next-word predictions (UserDict + Bigrams + Collocations + Phrase Suffixes).
    pub fn predict_next(&mut self, context: Option<&str>, limit: usize) -> Result<Vec<String>> {
        self.ensure_user_cache()?;
        let ctx = context.unwrap_or(&self.recent_context);
        Ok(predict_next_words(
            ctx,
            &self.dictionary,
            &self.aux,
            &self.user_cache,
            self.matching_last_word(ctx),
            limit,
        ))
    }

    /// Generate offline English prefix completions, contractions, case-preserving variants,
    /// typo/transposition corrections, and `@en` personal user-dictionary boosts.
    pub fn suggest_english(&mut self, prefix: &str, limit: usize) -> Result<Vec<Candidate>> {
        self.ensure_user_cache()?;
        Ok(suggest_words(
            prefix,
            &self.en_user_cache,
            limit.clamp(1, 32),
        ))
    }

    /// Record/boost an English word in `UserDict` under the `@en` namespace.
    pub fn learn_english(&mut self, word: &str) -> Result<()> {
        self.user.learn(word, ENGLISH_TAG, 1)
    }

    fn refresh(&mut self) -> Result<()> {
        if let Some(raw) = self.extension_input.clone() {
            if self.intercept(&raw) {
                return Ok(());
            }
            self.extension_input = None;
        }
        self.ensure_user_cache()?;
        (self.candidates, self.pinyin) = decode(
            &self.session,
            &self.scheme,
            &self.dictionary,
            &self.aux,
            &self.user_cache,
            self.last_committed_static_id,
            &self.committed_context(),
        )?;
        self.filter_and_rerank();
        Ok(())
    }

    fn ranking_slots(&self) -> Vec<usize> {
        crate::neural_lm::ranking_slots(
            &self.candidates,
            self.session.total_units(),
            self.session.position() == Position::OddPos,
        )
    }

    fn filter_and_rerank(&mut self) {
        for filter in &self.filters {
            filter.filter(&mut self.candidates);
        }
        if let Some(reranker) = &self.reranker {
            let ctx = self.committed_context();
            let slots = self.ranking_slots();
            if slots.len() >= 2 {
                let mut pool: Vec<_> = slots
                    .iter()
                    .map(|&index| self.candidates[index].clone())
                    .collect();
                reranker.rerank(&ctx, &mut pool);
                for (index, item) in slots.into_iter().zip(pool) {
                    self.candidates[index] = item;
                }
            }
        }
    }

    fn reset_event(&mut self) {
        self.action = KeyAction::NoOp;
        self.committed = None;
        self.completed = None;
        self.deferred_reading = None;
    }
}

#[cfg(test)]
#[path = "character_audit.rs"]
mod character_audit;
