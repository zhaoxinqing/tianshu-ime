use serde::Serialize;

use crate::{
    decoder::decode, dictionary::StaticDictionary, digit, invalid, user_dict::pinyin_text,
    DigitPair, Result, ShuangpinScheme, SyllableId, UserDict, MAX_SYLLABLES,
};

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
    #[serde(skip)]
    pub(crate) segment: CommittedSegment,
    pub pinned: bool,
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
    pub position: Position,
    pub preedit: String,
    pub digits: &'a [u8],
    pub boundaries: &'a [usize],
    pub locks: Vec<(usize, &'static str)>,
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

#[derive(Debug, Default, Clone)]
pub(crate) struct CommittedSegment {
    pub text: String,
    pub syllables: Vec<SyllableId>,
    pub last_static_id: Option<u32>,
}

#[derive(Default, Clone)]
pub struct InputSession {
    pub(crate) digits: Vec<u8>,
    pub(crate) locks: Vec<(usize, SyllableId)>,
    pub(crate) boundaries: Vec<usize>,
    pub(crate) committed_segments: Vec<CommittedSegment>,
}

impl InputSession {
    pub fn position(&self) -> Position {
        match self.digits.len() {
            0 => Position::Idle,
            len if len % 2 == 1 => Position::OddPos,
            _ => Position::EvenPos,
        }
    }

    pub fn digits(&self) -> &[u8] {
        &self.digits
    }

    fn push(&mut self, key: u8) -> KeyAction {
        let committed: usize = self
            .committed_segments
            .iter()
            .map(|s| s.syllables.len())
            .sum();
        if self.digits.len() + committed * 2 >= MAX_SYLLABLES * 2 {
            return KeyAction::NoOp;
        }
        self.digits.push(key);
        KeyAction::Input
    }

    pub fn input_key(&mut self, key: char) -> KeyAction {
        match (self.position(), digit(key)) {
            (Position::Idle, Some(0)) => KeyAction::Space,
            (Position::Idle, Some(1)) => KeyAction::DirectPunctuation,
            (Position::EvenPos, Some(0)) => KeyAction::Commit,
            (Position::EvenPos, Some(1)) => {
                let boundary = self.digits.len() / 2;
                if self.boundaries.last() != Some(&boundary) {
                    self.boundaries.push(boundary);
                }
                KeyAction::LockDelimiter
            }
            (Position::OddPos, Some(key)) | (_, Some(key @ 2..=9)) => self.push(key),
            _ => KeyAction::NoOp,
        }
    }

    pub fn backspace(&mut self) {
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

    pub fn lock_syllable(
        &mut self,
        scheme: &ShuangpinScheme,
        slot: usize,
        syllable: SyllableId,
    ) -> Result<()> {
        let pair = self
            .pair(slot)
            .ok_or_else(|| invalid("no complete syllable at this slot"))?;
        if !scheme.decode(pair).contains(&syllable) {
            return Err(invalid("syllable does not match slot code"));
        }
        match self.locks.binary_search_by_key(&slot, |(index, _)| *index) {
            Ok(index) => self.locks[index].1 = syllable,
            Err(index) => self.locks.insert(index, (slot, syllable)),
        }
        Ok(())
    }

    pub(crate) fn pair(&self, slot: usize) -> Option<DigitPair> {
        let index = slot.checked_mul(2)?;
        let [a, b] = *self.digits.get(index..index.checked_add(2)?)? else {
            return None;
        };
        DigitPair::new(a, b)
    }

    fn consume(&mut self, count: usize) {
        self.digits.drain(..(count * 2).min(self.digits.len()));
        self.locks
            .retain_mut(|(slot, _)| match slot.checked_sub(count) {
                Some(index) => {
                    *slot = index;
                    true
                }
                None => false,
            });
        self.boundaries
            .retain_mut(|slot| match slot.checked_sub(count) {
                Some(index) if index > 0 => {
                    *slot = index;
                    true
                }
                _ => false,
            });
    }

    fn clear(&mut self) {
        *self = Self::default();
    }

    fn preedit(&self) -> String {
        let mut text = String::new();
        for (slot, pair) in self.digits.chunks(2).enumerate() {
            if self.boundaries.contains(&slot) {
                text.push('\'');
            }
            for &digit in pair {
                text.push(char::from(b'0' + digit));
            }
        }
        if self.boundaries.last() == Some(&self.digits.len().div_ceil(2)) {
            text.push('\'');
        }
        text
    }
}

struct CompositionCheckpoint {
    session: InputSession,
    candidates: Vec<Candidate>,
    pinyin: Vec<PinyinCandidate>,
    extension_input: Option<String>,
}

pub struct MigalaEngine {
    scheme: ShuangpinScheme,
    dictionary: StaticDictionary,
    user: UserDict,
    session: InputSession,
    action: KeyAction,
    committed: Option<String>,
    completed: Option<String>,
    deferred_reading: Option<String>,
    candidates: Vec<Candidate>,
    pinyin: Vec<PinyinCandidate>,
    interceptors: Vec<Box<dyn EngineInterceptor>>,
    filters: Vec<Box<dyn CandidateFilter>>,
    extension_input: Option<String>,
    checkpoint: Option<CompositionCheckpoint>,
    punctuation: Option<char>,
}

impl MigalaEngine {
    pub fn new(scheme: ShuangpinScheme, dictionary: StaticDictionary, user: UserDict) -> Self {
        Self {
            scheme,
            dictionary,
            user,
            session: InputSession::default(),
            action: KeyAction::NoOp,
            committed: None,
            completed: None,
            deferred_reading: None,
            candidates: Vec::new(),
            pinyin: Vec::new(),
            interceptors: Vec::new(),
            filters: Vec::new(),
            extension_input: None,
            checkpoint: None,
            punctuation: None,
        }
    }

    pub fn add_interceptor(&mut self, interceptor: Box<dyn EngineInterceptor>) {
        self.interceptors.push(interceptor);
    }
    pub fn add_filter(&mut self, filter: Box<dyn CandidateFilter>) {
        self.filters.push(filter);
        self.filters.sort_by_key(|f| f.priority());
    }
    pub fn set_commit_punctuation(&mut self, punctuation: Option<char>) {
        self.punctuation = punctuation;
    }
    pub fn user_dict(&self) -> &UserDict {
        &self.user
    }

    pub fn snapshot(&self) -> SessionSnapshot<'_> {
        SessionSnapshot {
            position: self.session.position(),
            preedit: self
                .extension_input
                .clone()
                .unwrap_or_else(|| self.session.preedit()),
            digits: &self.session.digits,
            boundaries: &self.session.boundaries,
            locks: self
                .session
                .locks
                .iter()
                .map(|&(slot, id)| (slot, id.spelling()))
                .collect(),
            candidates: &self.candidates,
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
            self.reset_event();
        }
        Ok(())
    }

    fn input_key_with_learning(&mut self, key: char, learn: bool) -> Result<KeyAction> {
        self.reset_event();
        if self.extension_input.is_some() || digit(key).is_none() {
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
        if key == '1' && self.session.position() == Position::EvenPos {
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
        self.action = self.session.input_key(key);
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
        let size = self.session.digits.len().div_ceil(2);
        self.candidates
            .iter()
            .position(|c| c.segment.syllables.len() == size)
    }

    fn intercept(&mut self, raw: &str) -> bool {
        if let Some(candidates) = self
            .interceptors
            .iter()
            .find_map(|extension| extension.intercept(raw, &self.session))
        {
            self.candidates = candidates;
            self.pinyin.clear();
            self.filter();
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
        let count = candidate.segment.syllables.len();
        if count == 0 || count > self.session.digits.len().div_ceil(2) {
            return Err(invalid("candidate has an invalid syllable span"));
        }
        let segment = CommittedSegment {
            text: candidate.text.clone(),
            ..candidate.segment.clone()
        };
        if count == self.session.digits.len().div_ceil(2) {
            let segments = self
                .session
                .committed_segments
                .iter()
                .chain(std::iter::once(&segment));
            let full: String = segments.clone().map(|part| part.text.as_str()).collect();
            let reading = pinyin_text(segments.flat_map(|part| part.syllables.iter().copied()));
            if learn {
                self.user.learn(&full, &reading, 1)?;
            } else {
                self.deferred_reading = Some(reading);
            }
            self.completed = Some(full);
            self.session.clear();
        } else {
            self.session.consume(count);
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
        self.refresh()
    }

    fn refresh(&mut self) -> Result<()> {
        if let Some(raw) = self.extension_input.clone() {
            if self.intercept(&raw) {
                return Ok(());
            }
            self.extension_input = None;
        }
        (self.candidates, self.pinyin) =
            decode(&self.session, &self.scheme, &self.dictionary, &self.user)?;
        self.filter();
        Ok(())
    }

    fn filter(&mut self) {
        for filter in &self.filters {
            filter.filter(&mut self.candidates);
        }
    }
    fn reset_event(&mut self) {
        self.action = KeyAction::NoOp;
        self.committed = None;
        self.completed = None;
        self.deferred_reading = None;
    }
}
