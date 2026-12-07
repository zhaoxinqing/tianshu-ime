use serde::{Deserialize, Serialize};

use crate::{
    acronym::LexiconAux,
    code_bucket::{self, CodeBucketMode},
    decoder::{decode, UserCache},
    dictionary::StaticDictionary,
    digit,
    english::suggest_words,
    full_pinyin::t9_code_of,
    fuzzy::FuzzyConfig,
    invalid,
    predict::{is_cjk_ideograph, predict_next_words},
    user_dict::{pinyin_text, LearningIntent, ENGLISH_TAG},
    DigitPair, Result, ShuangpinScheme, SyllableId, UserDict, UserWord, MAX_SYLLABLES,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum InputMode {
    #[default]
    T9Shuangpin,
    T9Quanpin,
    QwertyQuanpin,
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

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Candidate {
    pub text: String,
    pub score: f32,
    pub kind: CandidateKind,
    pub consumed_syllables: usize,
    pub pinyin: String,
    #[serde(skip)]
    pub(crate) segment: CommittedSegment,
    pub pinned: bool,
    pub corrected: bool,
    pub user_boosted: bool,
}

impl Candidate {
    /// Number of input units consumed by selecting this candidate. Compare to
    /// the full input length, not to the candidate's displayed syllable count.
    pub fn consumed_input_units(&self) -> usize {
        self.segment.consumed_units
    }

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

#[derive(Debug, Clone, PartialEq, Serialize)]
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
    pub pinyin_candidates: &'a [PinyinCandidate],
    pub action: KeyAction,
    /// Text to insert for this operation only, including the latest partial selection.
    pub committed_text: Option<&'a str>,
    /// Entire learned composition on completion. Earlier segments were already inserted.
    pub completed_phrase: Option<&'a str>,
    /// Reading for a deferred learning record. The editor must accept the commit first.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deferred_reading: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deferred_learning_intent: Option<LearningIntent>,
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

#[derive(Debug, Default, Clone, PartialEq)]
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
    corrected_selection: bool,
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
            InputMode::T9Shuangpin => match self.digits.len() {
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
            InputMode::QwertyQuanpin => {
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
            InputMode::QwertyQuanpin => self.letters.len(),
        }
    }

    pub(crate) fn syllable_count(&self, top_candidate: Option<&Candidate>) -> usize {
        match self.mode {
            InputMode::T9Shuangpin => self.digits.len().div_ceil(2),
            InputMode::T9Quanpin | InputMode::QwertyQuanpin => {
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
        self.letters.push(letter.to_ascii_lowercase());
        KeyAction::Input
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
            InputMode::QwertyQuanpin => match key {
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
            InputMode::T9Shuangpin => {
                let slots = self.digits.len() / 2;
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
                self.digits.pop();
                self.locks.retain(|(slot, _)| *slot < self.digits.len() / 2);
                if self.digits.is_empty() {
                    self.committed_segments.clear();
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
                }
            }
            InputMode::QwertyQuanpin => {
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
            InputMode::T9Shuangpin => {
                let pair = self
                    .pair(slot)
                    .ok_or_else(|| invalid("no complete syllable at this slot"))?;
                let base_matches = scheme.decode(pair).contains(&syllable);
                let fuzzy_matches = !self.fuzzy.is_empty()
                    && scheme
                        .decode(pair)
                        .iter()
                        .any(|&b| self.fuzzy.expand(b).iter().any(|&(fid, _)| fid == syllable));
                if !base_matches && !fuzzy_matches {
                    return Err(invalid("syllable does not match slot code"));
                }
                match self.locks.binary_search_by_key(&slot, |(index, _)| *index) {
                    Ok(index) => self.locks[index].1 = syllable,
                    Err(index) => self.locks.insert(index, (slot, syllable)),
                }
                self.last_edited_slot = Some(slot);
                // Advance focus forward to next unlocked completed slot (`slot + 1 .. completed`),
                // without wrapping backward to `0` when user edited a later syllable!
                let completed = self.digits.len() / 2;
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
            InputMode::QwertyQuanpin => {
                if slot >= self.letters.len() {
                    return Err(invalid("slot out of letter bounds"));
                }
                let spelling = syllable.spelling();
                let ascii_v = spelling.replace('ü', "v");
                let ascii_u = spelling.replace('ü', "u");
                let remaining = &self.letters[slot..];
                let end = if remaining.len() >= ascii_v.len()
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

    pub(crate) fn pair(&self, slot: usize) -> Option<DigitPair> {
        let index = slot.checked_mul(2)?;
        let [a, b] = *self.digits.get(index..index.checked_add(2)?)? else {
            return None;
        };
        DigitPair::new(a, b)
    }

    fn consume_units(&mut self, units: usize, syllables: usize) {
        self.focus_slot = None;
        self.last_edited_slot = None;
        match self.mode {
            InputMode::T9Shuangpin => {
                self.digits.drain(..units.min(self.digits.len()));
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
            InputMode::QwertyQuanpin => {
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
            InputMode::QwertyQuanpin => {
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

struct CompositionCheckpoint {
    bucket_previous_id: Option<u32>,
    session: InputSession,
    candidates: Vec<Candidate>,
    pinyin: Vec<PinyinCandidate>,
    extension_input: Option<String>,
    last_committed_static_id: Option<u32>,
    recent_context: String,
}

pub struct MigalaEngine {
    bucket_mode: CodeBucketMode,
    bucket_table: Option<&'static code_bucket::Table>,
    bucket_previous_id: Option<u32>,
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
    deferred_learning_intent: Option<LearningIntent>,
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
            bucket_mode: CodeBucketMode::Off,
            bucket_table: None,
            bucket_previous_id: None,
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
            deferred_learning_intent: None,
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

    /// Enable only for a current, non-private editor that permits learning.
    /// Call before supplying the left context at editor attachment. This does
    /// not learn or persist anything and does not change the legacy Bigram.
    pub fn set_code_bucket_mode(&mut self, mode: CodeBucketMode) -> Result<()> {
        if self.bucket_mode != mode {
            self.bucket_mode = mode;
            if mode == CodeBucketMode::Off {
                self.invalidate_code_bucket_context();
            } else if self.bucket_table.is_none() {
                self.bucket_table = code_bucket::Table::compatible(&self.dictionary, &self.scheme);
            }
            if self.session.total_units() > 0 {
                self.refresh()?;
            }
        }
        Ok(())
    }

    /// Invalidate the ranking anchor after an external edit without altering
    /// the existing Stage-1 context/next-word behavior.
    pub fn invalidate_code_bucket_context(&mut self) {
        self.bucket_previous_id = None;
    }

    #[doc(hidden)]
    pub fn code_bucket_observation(&self, word: &str) -> (Option<u32>, Option<u32>) {
        (
            self.resolve_tail_ids(&self.recent_context).1,
            code_bucket::observations(
                &self.candidates,
                self.session.total_units(),
                &self.dictionary,
                word,
            ),
        )
    }

    fn code_bucket_inputs(&self) -> Option<(&'static code_bucket::Table, u32, u64, usize)> {
        if self.bucket_mode == CodeBucketMode::Off
            || self.extension_input.is_some()
            || !self.session.committed_segments.is_empty()
            || !self.session.locks.is_empty()
            || !self.session.span_locks.is_empty()
            || !self.session.boundaries.is_empty()
            || self.session.fuzzy.0 != 0
            || self.session.position() != Position::EvenPos
        {
            return None;
        }
        Some((
            self.bucket_table?,
            self.bucket_previous_id?,
            code_bucket::packed_code(self.session.mode, self.session.digits.iter().copied())?,
            self.session.total_units(),
        ))
    }

    /// Benchmark the exact runtime pass against a saved uncalibrated snapshot.
    #[doc(hidden)]
    pub fn probe_code_bucket(&self, candidates: &mut [Candidate]) {
        if let Some((table, previous, code, units)) = self.code_bucket_inputs() {
            table.apply(
                self.bucket_mode,
                code,
                previous,
                self.last_committed_static_id,
                units,
                &self.dictionary,
                candidates,
            );
        }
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
        let (legacy, longest) = self.resolve_tail_ids(&trimmed);
        self.last_committed_static_id = legacy;
        self.bucket_previous_id = if self.bucket_mode == CodeBucketMode::Off {
            None
        } else {
            longest
        };
        self.recent_context = trimmed;
    }

    // Keep the legacy Bigram resolver unchanged. For calibration, prefer the
    // longest indexed suffix without bias towards words with Bigram edges.
    fn resolve_tail_ids(&self, context: &str) -> (Option<u32>, Option<u32>) {
        if !context.chars().last().is_some_and(is_cjk_ideograph) {
            return (None, None);
        }
        let tail: Vec<char> = context
            .chars()
            .rev()
            .take_while(|&c| is_cjk_ideograph(c))
            .take(4)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        let mut longest_any = None;
        for len in (1..=tail.len()).rev() {
            let suffix: String = tail[tail.len() - len..].iter().collect();
            if let Some(id) = self.aux.word_id(&self.dictionary, &suffix) {
                if longest_any.is_none() {
                    longest_any = Some(id);
                }
                if self.dictionary.bigrams_from(id).next().is_some() {
                    return (Some(id), longest_any);
                }
            }
        }
        (longest_any, longest_any)
    }

    pub fn clear_context(&mut self) {
        self.invalidate_code_bucket_context();
        self.recent_context.clear();
        self.last_committed_static_id = None;
    }

    pub fn user_dict(&self) -> &UserDict {
        &self.user
    }

    fn ensure_user_cache(&mut self) -> Result<()> {
        let version = self.user.version();
        if self.user_cache_version != version {
            let (grouped, english) = self.user.load_all_split()?;
            self.user_cache = grouped;
            self.en_user_cache = english;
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

    pub fn snapshot(&self) -> SessionSnapshot<'_> {
        let locks: Vec<(usize, &'static str)> = match self.session.mode {
            InputMode::T9Shuangpin => self
                .session
                .locks
                .iter()
                .map(|&(slot, id)| (slot, id.spelling()))
                .collect(),
            InputMode::T9Quanpin | InputMode::QwertyQuanpin => self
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
            pinyin_candidates: &self.pinyin,
            action: self.action,
            committed_text: self.committed.as_deref(),
            completed_phrase: self.completed.as_deref(),
            deferred_reading: self.deferred_reading.as_deref(),
            deferred_learning_intent: self.deferred_learning_intent,
        }
    }

    pub fn input_key(&mut self, key: char) -> Result<KeyAction> {
        self.input_key_with_learning(key, true)
    }

    /// Advance composition and return any completed phrase without writing to the user dictionary.
    pub fn input_key_deferred(&mut self, key: char) -> Result<KeyAction> {
        self.input_key_with_learning(key, false)
    }

    /// Accept a QWERTY full-pinyin letter (`a..z` or `'`), switching mode to `QwertyQuanpin` if needed.
    pub fn input_pinyin_letter(&mut self, letter: char) -> Result<KeyAction> {
        if self.session.mode != InputMode::QwertyQuanpin {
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
            bucket_previous_id: self.bucket_previous_id,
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
            self.bucket_previous_id = checkpoint.bucket_previous_id;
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
            InputMode::QwertyQuanpin => key.is_ascii_alphabetic() || matches!(key, '\'' | ' '),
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
                    self.select(index, LearningIntent::Default, learn)?;
                    self.committed
                        .get_or_insert_with(String::new)
                        .push(punctuation);
                    self.invalidate_code_bucket_context();
                    return Ok(self.action);
                }
            }
        }
        let allow_zero_final = self.scheme.has_finals(0);
        self.action = self.session.input_key_for_scheme(key, allow_zero_final);
        match self.action {
            KeyAction::Commit => {
                if let Some(index) = self.full_candidate() {
                    self.select(index, LearningIntent::Default, learn)?;
                } else {
                    self.action = KeyAction::NoOp;
                }
            }
            KeyAction::Space => {
                self.invalidate_code_bucket_context();
                self.committed = Some(" ".to_owned());
            }
            KeyAction::DirectPunctuation => self.invalidate_code_bucket_context(),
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
            InputMode::T9Shuangpin => {
                let completed = self.session.digits.len() / 2;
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
            InputMode::QwertyQuanpin => {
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
        let intent = self.selection_intent(index);
        self.select(index, intent, true)
    }

    /// Advance composition and describe any completed learning record in the snapshot.
    pub fn select_candidate_deferred(&mut self, index: usize) -> Result<()> {
        let intent = self.selection_intent(index);
        self.select_candidate_deferred_with_intent(index, intent)
    }

    /// For a host that knows its displayed default (e.g. after host-side reranking).
    pub fn select_candidate_deferred_with_intent(
        &mut self,
        index: usize,
        intent: LearningIntent,
    ) -> Result<()> {
        self.reset_event();
        self.select(index, intent, false)
    }

    fn selection_intent(&self, index: usize) -> LearningIntent {
        if Some(index) == self.full_candidate() {
            LearningIntent::Default
        } else {
            LearningIntent::Correction
        }
    }

    fn select(&mut self, index: usize, intent: LearningIntent, learn: bool) -> Result<()> {
        let candidate = self
            .candidates
            .get(index)
            .ok_or_else(|| invalid("candidate index out of range"))?;
        if self.extension_input.is_some() {
            let text = candidate.text.clone();
            self.invalidate_code_bucket_context();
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
            if pure_mandarin {
                let reading = pinyin_text(
                    segments
                        .iter()
                        .flat_map(|part| part.syllables.iter().copied()),
                );
                if !reading.is_empty() {
                    let intent = if self.session.corrected_selection {
                        LearningIntent::Correction
                    } else {
                        intent
                    };
                    if learn {
                        self.user.learn_mandarin(&full, &reading, intent)?;
                    } else {
                        self.deferred_reading = Some(reading);
                        self.deferred_learning_intent = Some(intent);
                    }
                }
            }
            self.last_committed_static_id = segment.last_static_id;
            // A deferred caller must checkpoint and settle after the host edit.
            // Partial compositions are never reranked; a rejected edit restores
            // precisely the previous anchor with the composition.
            self.bucket_previous_id = if self.bucket_mode != CodeBucketMode::Off
                && (learn || self.checkpoint.is_some())
                && segment.text.chars().all(is_cjk_ideograph)
            {
                segment.last_static_id
            } else {
                None
            };
            self.append_recent_context(&full);
            self.completed = Some(full);
            self.session.clear();
        } else {
            self.session.consume_units(consumed_units, syllable_count);
            self.session.committed_segments.push(segment.clone());
            self.session.corrected_selection |= intent == LearningIntent::Correction;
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

    /// Generate Stage-1 post-commit next-word predictions (UserDict + Bigrams + Collocations + Phrase Suffixes).
    pub fn predict_next(&mut self, context: Option<&str>, limit: usize) -> Result<Vec<String>> {
        self.ensure_user_cache()?;
        let ctx = context.unwrap_or(&self.recent_context);
        Ok(predict_next_words(
            ctx,
            &self.dictionary,
            &self.aux,
            &self.user_cache,
            self.last_committed_static_id,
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
        )?;
        self.filter_and_rerank();
        Ok(())
    }

    fn filter_and_rerank(&mut self) {
        for filter in &self.filters {
            filter.filter(&mut self.candidates);
        }
        if let Some((table, previous, code, units)) = self.code_bucket_inputs() {
            table.apply(
                self.bucket_mode,
                code,
                previous,
                self.last_committed_static_id,
                units,
                &self.dictionary,
                &mut self.candidates,
            );
        }
        if let Some(reranker) = &self.reranker {
            let ctx = self.committed_context();
            let top = self.candidates.len().min(12);
            if top > 0 {
                reranker.rerank(&ctx, &mut self.candidates[..top]);
            }
        }
    }

    fn reset_event(&mut self) {
        self.action = KeyAction::NoOp;
        self.committed = None;
        self.completed = None;
        self.deferred_reading = None;
        self.deferred_learning_intent = None;
    }
}
