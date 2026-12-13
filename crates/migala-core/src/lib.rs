mod acronym;
mod decoder;
pub mod dictionary;
mod english;
mod full_pinyin;
pub mod fuzzy;
pub mod neural_lm;
mod predict;
mod qwerty;
mod scheme;
mod session;
mod stroke;
mod user_dict;

pub use fuzzy::FuzzyConfig;
pub use neural_lm::NeuralLm;
pub use qwerty::QwertyScheme;
pub use scheme::{digit, syllables, DigitPair, ShuangpinScheme, ShuangpinSchemeLoader, SyllableId};
pub use session::{
    Candidate, CandidateFilter, CandidateKind, ContextualReranker, EngineInterceptor, InputMode,
    InputSession, KeyAction, MigalaEngine, PinyinCandidate, Position, SessionSnapshot,
};
pub use stroke::candidate_first_strokes;
pub use user_dict::{UserDict, UserWord, ENGLISH_TAG};

pub const MAX_SYLLABLES: usize = 32;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Invalid(String),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
}

pub type Result<T> = std::result::Result<T, Error>;

pub(crate) fn invalid(message: impl Into<String>) -> Error {
    Error::Invalid(message.into())
}
