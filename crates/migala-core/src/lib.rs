mod acronym;
mod decoder;
pub mod dictionary;
mod english;
mod full_pinyin;
pub mod fuzzy;
pub mod neural_lm;
mod predict;
mod scheme;
mod session;
mod user_dict;

#[cfg(feature = "local-eval")]
pub use decoder::CandidateRecall;
pub use fuzzy::FuzzyConfig;
pub use neural_lm::NeuralLm;
pub use scheme::{digit, syllables, DigitPair, ShuangpinScheme, ShuangpinSchemeLoader, SyllableId};
pub use session::{
    Candidate, CandidateFilter, CandidateKind, ContextualReranker, EngineInterceptor, InputMode,
    InputSession, KeyAction, MigalaEngine, PinyinCandidate, Position, SessionSnapshot,
};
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
