use std::collections::HashSet;

use crate::{DigitPair, ShuangpinScheme, SyllableId};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Position {
    Idle,
    OddPos,
    EvenPos,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyAction {
    NoOp,
    Space,
    DirectPunctuation,
    Commit,
    LockDelimiter,
    Input,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CandidateKind {
    WholeSentence,
    Word,
    Prefix,
    Character,
    Pinyin,
}
#[derive(Debug, Clone)]
pub struct Candidate {
    pub text: String,
    pub score: f32,
    pub kind: CandidateKind,
    pub consumed_syllables: usize,
}
impl Candidate {
    pub(crate) fn word(text: String, score: i32) -> Self {
        Self {
            text,
            score: score as f32,
            kind: CandidateKind::Word,
            consumed_syllables: 0,
        }
    }
}
#[derive(Debug, Clone)]
pub struct PinyinCandidate {
    pub syllable: SyllableId,
    pub spelling: &'static str,
    pub score: f32,
}
#[derive(Debug, Clone)]
pub struct SessionSnapshot {
    pub position: Position,
    pub digits: Vec<u8>,
    pub locked: Vec<(usize, SyllableId)>,
}
pub trait CandidateFilter: Send + Sync {
    fn filter(&self, candidates: &mut Vec<Candidate>);
}
pub trait EngineInterceptor: Send + Sync {
    fn intercept(&self, input: char) -> Option<Vec<Candidate>>;
}
#[derive(Default)]
pub struct InputSession {
    digits: Vec<u8>,
    locked: Vec<(usize, SyllableId)>,
    selected: HashSet<String>,
}
impl InputSession {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn position(&self) -> Position {
        match self.digits.len() % 2 {
            0 if self.digits.is_empty() => Position::Idle,
            0 => Position::EvenPos,
            _ => Position::OddPos,
        }
    }
    pub fn snapshot(&self) -> SessionSnapshot {
        SessionSnapshot {
            position: self.position(),
            digits: self.digits.clone(),
            locked: self.locked.clone(),
        }
    }
    pub fn input_key(&mut self, key: char) -> KeyAction {
        let Some(digit) = key.to_digit(10).map(|d| d as u8) else {
            return KeyAction::NoOp;
        };
        match (self.position(), digit) {
            (Position::Idle, 0) => KeyAction::Space,
            (Position::Idle, 1) => KeyAction::DirectPunctuation,
            (Position::Idle, 2..=9) => {
                self.digits.push(digit);
                KeyAction::Input
            }
            (Position::OddPos, _) => {
                self.digits.push(digit);
                KeyAction::Input
            }
            (Position::EvenPos, 0) => KeyAction::Commit,
            (Position::EvenPos, 1) => KeyAction::LockDelimiter,
            (Position::EvenPos, 2..=9) => {
                self.digits.push(digit);
                KeyAction::Input
            }
            _ => KeyAction::NoOp,
        }
    }
    pub fn backspace(&mut self) {
        if self
            .locked
            .last()
            .map(|(slot, _)| *slot + 1 == self.digits.len() / 2)
            .unwrap_or(false)
        {
            self.locked.pop();
        } else {
            self.digits.pop();
        }
    }
    pub fn clear(&mut self) {
        self.digits.clear();
        self.locked.clear();
        self.selected.clear();
    }
    pub fn lock_syllable(&mut self, slot: usize, syllable: SyllableId) {
        self.locked.retain(|(index, _)| *index != slot);
        self.locked.push((slot, syllable));
        self.locked.sort_unstable_by_key(|(index, _)| *index);
    }
    pub fn select_partial(&mut self, candidate: &Candidate) -> String {
        let count = candidate.consumed_syllables.min(self.digits.len() / 2);
        let text = candidate.text.clone();
        if count > 0 {
            self.digits.drain(..count * 2);
            self.locked = self
                .locked
                .iter()
                .filter_map(|(slot, id)| (*slot >= count).then_some((*slot - count, *id)))
                .collect();
        }
        self.selected.insert(text.clone());
        text
    }
    pub fn pinyin_candidates(&self, scheme: &ShuangpinScheme) -> Vec<PinyinCandidate> {
        if self.digits.len() < 2 {
            return Vec::new();
        }
        let pair =
            DigitPair::new(self.digits[0], self.digits[1]).expect("session stores valid pair");
        scheme
            .decode(pair)
            .iter()
            .enumerate()
            .map(|(index, &syllable)| PinyinCandidate {
                syllable,
                spelling: syllable.spelling(),
                score: 1.0 / (index as f32 + 1.0),
            })
            .collect()
    }
}
