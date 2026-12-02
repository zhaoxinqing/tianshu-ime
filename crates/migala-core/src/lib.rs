mod decoder;
pub mod dictionary;
mod full_pinyin;
pub mod neural_lm;
mod scheme;
mod session;
mod user_dict;

pub use neural_lm::NeuralLm;
pub use scheme::{digit, syllables, DigitPair, ShuangpinScheme, ShuangpinSchemeLoader, SyllableId};
pub use session::{
    Candidate, CandidateFilter, CandidateKind, ContextualReranker, EngineInterceptor, InputMode,
    InputSession, KeyAction, MigalaEngine, PinyinCandidate, Position, SessionSnapshot,
};
pub use user_dict::{UserDict, UserWord};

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
