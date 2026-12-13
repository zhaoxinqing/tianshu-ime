use std::{
    cell::RefCell,
    collections::{BTreeMap, HashMap},
    fmt::Write,
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};

use crate::{invalid, Result, SyllableId, MAX_SYLLABLES};

pub const ENGLISH_TAG: &str = "@en";

const COLUMNS: &str = "word,pinyin,freq,pinned,blocked,last_used_at";
const TABLE: &str = "CREATE TABLE IF NOT EXISTS words (
    word TEXT NOT NULL, pinyin TEXT NOT NULL, freq INTEGER NOT NULL DEFAULT 0,
    pinned INTEGER NOT NULL DEFAULT 0, blocked INTEGER NOT NULL DEFAULT 0,
    last_used_at INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(word,pinyin));";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UserWord {
    pub word: String,
    pub pinyin: String,
    pub frequency: i64,
    pub pinned: bool,
    pub blocked: bool,
    pub last_used_at: i64,
}

impl UserWord {
    pub fn user_boost(&self, now: i64) -> f32 {
        let days = if self.last_used_at == 0 {
            0.0
        } else {
            now.saturating_sub(self.last_used_at).max(0) as f32 / 86_400.0
        };
        (self.frequency.max(0) as f32).ln_1p() * (-days / 30.0).exp2()
    }
}

pub(crate) fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |time| time.as_secs() as i64)
}

pub(crate) fn pinyin_text(ids: impl IntoIterator<Item = SyllableId>) -> String {
    let mut text = String::new();
    for id in ids {
        if !text.is_empty() {
            text.push(' ');
        }
        text.push_str(id.spelling());
    }
    text
}

pub(crate) type GroupedUserWords = HashMap<SyllableId, Vec<(UserWord, Vec<SyllableId>)>>;

pub struct UserDict {
    connection: Connection,
    version: AtomicU64,
    changes: RefCell<Vec<(String, String)>>,
}

impl UserDict {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        Self::init(Connection::open(path)?)
    }
    pub fn in_memory() -> Result<Self> {
        Self::init(Connection::open_in_memory()?)
    }

    pub(crate) fn version(&self) -> u64 {
        self.version.load(Ordering::Acquire)
    }

    pub(crate) fn bump_version(&self) {
        self.changes.borrow_mut().clear();
        self.version.fetch_add(1, Ordering::Release);
    }

    fn changed(&self, word: String, pinyin: String) {
        let mut changes = self.changes.borrow_mut();
        if changes.len() == 128 {
            changes.clear();
        }
        changes.push((word, pinyin));
        self.version.fetch_add(1, Ordering::Release);
    }

    pub(crate) fn update_cache(
        &self,
        version: u64,
        grouped: &mut GroupedUserWords,
        english: &mut Vec<UserWord>,
    ) -> Result<()> {
        let mut changes = self.changes.borrow_mut();
        if version == 0 || self.version() - version != changes.len() as u64 {
            (*grouped, *english) = self.load_all_split()?;
        } else {
            for (word, pinyin) in changes.iter() {
                let updated = self.get_state(word, pinyin)?;
                if pinyin == ENGLISH_TAG {
                    let position = english.binary_search_by(|row| row.word.cmp(word));
                    if let Ok(index) = position {
                        english.remove(index);
                    }
                    if let Some(row) = updated {
                        english.insert(position.unwrap_or_else(|index| index), row);
                    }
                } else {
                    let ids: Vec<_> = pinyin
                        .split_whitespace()
                        .filter_map(SyllableId::parse)
                        .collect();
                    let Some(&first) = ids.first() else { continue };
                    let group = grouped.entry(first).or_default();
                    let position = group
                        .binary_search_by(|(row, _)| (&row.word, &row.pinyin).cmp(&(word, pinyin)));
                    if let Ok(index) = position {
                        group.remove(index);
                    }
                    if let Some(row) = updated {
                        group.insert(position.unwrap_or_else(|index| index), (row, ids));
                    }
                    if group.is_empty() {
                        grouped.remove(&first);
                    }
                }
            }
        }
        changes.clear();
        Ok(())
    }

    fn init(mut connection: Connection) -> Result<Self> {
        connection.execute_batch("PRAGMA busy_timeout=2000; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-256;")?;
        let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let legacy: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('words') WHERE name='frequency')",
            [],
            |r| r.get(0),
        )?;
        if legacy {
            tx.execute_batch("ALTER TABLE words RENAME TO legacy_words;")?;
        }
        tx.execute_batch(TABLE)?;
        if legacy {
            tx.execute_batch("INSERT INTO words(word,pinyin,freq,pinned,blocked) SELECT word,pinyin,max(0,frequency),pinned,blocked FROM legacy_words; DROP TABLE legacy_words;")?;
        }
        tx.execute_batch("CREATE INDEX IF NOT EXISTS idx_words_pinyin ON words(pinyin);")?;
        tx.commit()?;
        Ok(Self {
            connection,
            version: AtomicU64::new(1),
            changes: RefCell::default(),
        })
    }

    pub fn learn(&self, word: &str, pinyin: &str, amount: i64) -> Result<()> {
        let (word, pinyin) = normalize(word, pinyin)?;
        if amount <= 0 {
            return Err(invalid("learning amount must be positive"));
        }
        self.connection.execute("INSERT INTO words(word,pinyin,freq,last_used_at) VALUES(?1,?2,?3,?4)
            ON CONFLICT(word,pinyin) DO UPDATE SET freq=words.freq+min(excluded.freq,9223372036854775807-words.freq),last_used_at=excluded.last_used_at", params![word,pinyin,amount,now()])?;
        self.changed(word, pinyin);
        Ok(())
    }

    pub fn set_pinned(&self, word: &str, pinyin: &str, pinned: bool) -> Result<()> {
        let (word, pinyin) = normalize(word, pinyin)?;
        self.connection.execute("INSERT INTO words(word,pinyin,pinned) VALUES(?1,?2,?3) ON CONFLICT(word,pinyin) DO UPDATE SET pinned=excluded.pinned", params![word,pinyin,pinned])?;
        self.changed(word, pinyin);
        Ok(())
    }

    pub fn set_blocked(&self, word: &str, pinyin: &str, blocked: bool) -> Result<()> {
        let (word, pinyin) = normalize(word, pinyin)?;
        self.connection.execute("INSERT INTO words(word,pinyin,blocked) VALUES(?1,?2,?3) ON CONFLICT(word,pinyin) DO UPDATE SET blocked=excluded.blocked", params![word,pinyin,blocked])?;
        self.changed(word, pinyin);
        Ok(())
    }

    pub fn remove(&self, word: &str, pinyin: &str) -> Result<bool> {
        let (word, pinyin) = normalize(word, pinyin)?;
        let removed = self.connection.execute(
            "DELETE FROM words WHERE word=?1 AND pinyin=?2",
            params![word, pinyin],
        )? != 0;
        if removed {
            self.changed(word, pinyin);
        }
        Ok(removed)
    }

    pub fn get_state(&self, word: &str, pinyin: &str) -> Result<Option<UserWord>> {
        let (word, pinyin) = normalize(word, pinyin)?;
        let mut query = self.connection.prepare_cached(&format!(
            "SELECT {COLUMNS} FROM words WHERE word=?1 AND pinyin=?2"
        ))?;
        Ok(query
            .query_row(params![word, pinyin], read_word)
            .optional()?)
    }

    pub fn lookup_prefix_or_exact(&self, pinyin: &str, prefix: bool) -> Result<Vec<UserWord>> {
        let pinyin = normalize_pinyin(pinyin)?;
        let sql = if prefix {
            format!("SELECT {COLUMNS} FROM words WHERE pinyin=?1 OR (pinyin>=?1||' ' AND pinyin<?1||'!') ORDER BY pinyin,word")
        } else {
            format!("SELECT {COLUMNS} FROM words WHERE pinyin=?1 ORDER BY word")
        };
        let mut query = self.connection.prepare_cached(&sql)?;
        let rows = query.query_map([pinyin], read_word)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub(crate) fn load_all_split(&self) -> Result<(GroupedUserWords, Vec<UserWord>)> {
        let mut grouped: HashMap<SyllableId, Vec<(UserWord, Vec<SyllableId>)>> = HashMap::new();
        let mut english = Vec::new();
        for row in self.all()? {
            if row.pinyin == ENGLISH_TAG {
                english.push(row);
                continue;
            }
            let ids: Vec<_> = row
                .pinyin
                .split_whitespace()
                .filter_map(SyllableId::parse)
                .collect();
            if let Some(&first) = ids.first() {
                grouped.entry(first).or_default().push((row, ids));
            }
        }
        Ok((grouped, english))
    }

    pub fn all(&self) -> Result<Vec<UserWord>> {
        let mut stmt = self
            .connection
            .prepare(&format!("SELECT {COLUMNS} FROM words ORDER BY word,pinyin"))?;
        let rows = stmt.query_map([], read_word)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn export_tsv(&self) -> Result<String> {
        let mut tsv = String::from(
            "# migala-userdict\t2\n# word\tpinyin\tfrequency\tpinned\tblocked\tlast_used_at\n",
        );
        for row in self.all()? {
            let (word, pinyin) = normalize(&row.word, &row.pinyin)?;
            writeln!(
                tsv,
                "{word}\t{pinyin}\t{}\t{}\t{}\t{}",
                row.frequency,
                u8::from(row.pinned),
                u8::from(row.blocked),
                row.last_used_at
            )
            .expect("writing to string");
        }
        Ok(tsv)
    }

    pub fn import_tsv(&mut self, text: &str) -> Result<()> {
        let rows = parse_tsv(text)?;
        self.write_tsv_rows(rows, true)
    }

    /// Restore missing rows while preserving all local state for matching words and readings.
    pub fn merge_tsv(&mut self, text: &str) -> Result<()> {
        let mut unique = BTreeMap::new();
        for row in parse_tsv(text)? {
            let key = (row.word.clone(), row.pinyin.clone());
            if unique.get(&key).is_some_and(|first| *first != row) {
                return Err(invalid("conflicting duplicate TSV row"));
            }
            unique.insert(key, row);
        }
        self.write_tsv_rows(unique.into_values(), false)
    }

    fn write_tsv_rows(
        &mut self,
        rows: impl IntoIterator<Item = UserWord>,
        replace: bool,
    ) -> Result<()> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        {
            let suffix = if replace {
                "DO UPDATE SET freq=excluded.freq,pinned=excluded.pinned,blocked=excluded.blocked,last_used_at=excluded.last_used_at"
            } else {
                "DO NOTHING"
            };
            let mut insert = tx.prepare_cached(&format!("INSERT INTO words(word,pinyin,freq,pinned,blocked,last_used_at) VALUES(?1,?2,?3,?4,?5,?6) ON CONFLICT(word,pinyin) {suffix}"))?;
            for row in rows {
                insert.execute(params![
                    row.word,
                    row.pinyin,
                    row.frequency,
                    row.pinned,
                    row.blocked,
                    row.last_used_at
                ])?;
            }
        }
        tx.commit()?;
        self.bump_version();
        Ok(())
    }
}

fn parse_tsv(text: &str) -> Result<Vec<UserWord>> {
    let mut lines = text.lines();
    let version = match lines.next() {
        Some("# migala-userdict\t1") => 1,
        Some("# migala-userdict\t2") => 2,
        _ => {
            return Err(invalid(
                "missing or unsupported migala-userdict TSV version",
            ))
        }
    };
    let mut rows = Vec::new();
    for (offset, line) in lines.enumerate() {
        if line.is_empty() || (line.starts_with("# ") && !line.starts_with("# migala-userdict")) {
            continue;
        }
        let number = offset + 2;
        let fields: Vec<_> = line.split('\t').collect();
        if fields.len() != version + 4 {
            return Err(invalid(format!("invalid TSV row {number}")));
        }
        let (word, pinyin) = normalize(fields[0], fields[1])?;
        let flag = |v| match v {
            "0" => Ok(false),
            "1" => Ok(true),
            _ => Err(invalid(format!("invalid TSV flag on row {number}"))),
        };
        let number_value = |v: &str| {
            v.parse::<i64>()
                .ok()
                .filter(|x| *x >= 0)
                .ok_or_else(|| invalid(format!("invalid TSV integer on row {number}")))
        };
        let time = if version == 2 {
            number_value(fields[5])?
        } else {
            0
        };
        rows.push(UserWord {
            word,
            pinyin,
            frequency: number_value(fields[2])?,
            pinned: flag(fields[3])?,
            blocked: flag(fields[4])?,
            last_used_at: time,
        });
    }
    Ok(rows)
}

fn normalize(word: &str, pinyin: &str) -> Result<(String, String)> {
    let word = word.replace(['\t', '\r', '\n'], " ");
    let word = word.trim();
    if word.is_empty() || word.starts_with("# ") || word.contains('\0') || word.len() > 4096 {
        return Err(invalid("invalid user dictionary word"));
    }
    if pinyin.trim() == ENGLISH_TAG {
        if word.len() > 64
            || !word.chars().any(|c| c.is_ascii_alphabetic())
            || !word
                .chars()
                .all(|c| c.is_ascii_alphabetic() || matches!(c, '\'' | '-' | '.' | '+'))
        {
            return Err(invalid("invalid English user dictionary word"));
        }
        return Ok((word.to_owned(), ENGLISH_TAG.to_owned()));
    }
    Ok((word.to_owned(), normalize_pinyin(pinyin)?))
}

fn normalize_pinyin(pinyin: &str) -> Result<String> {
    let ids = pinyin
        .split_whitespace()
        .take(MAX_SYLLABLES + 1)
        .map(|s| SyllableId::parse(s).ok_or_else(|| invalid(format!("unknown syllable {s}"))))
        .collect::<Result<Vec<_>>>()?;
    if ids.is_empty() || ids.len() > MAX_SYLLABLES {
        return Err(invalid("invalid user dictionary pinyin length"));
    }
    Ok(pinyin_text(ids))
}

fn read_word(row: &rusqlite::Row<'_>) -> rusqlite::Result<UserWord> {
    Ok(UserWord {
        word: row.get(0)?,
        pinyin: row.get(1)?,
        frequency: row.get(2)?,
        pinned: row.get(3)?,
        blocked: row.get(4)?,
        last_used_at: row.get(5)?,
    })
}

#[test]
fn incremental_cache_matches_reload() {
    let mut user = UserDict::in_memory().unwrap();
    let mut grouped = GroupedUserWords::new();
    let mut english = Vec::new();
    let mut version = 0;
    for batch in 0..5 {
        match batch {
            0 => user.learn("中国", "zhong guo", 1).unwrap(),
            1 => {
                user.learn("今天", "jin tian", 1).unwrap();
                user.set_pinned("中国", "zhong guo", true).unwrap();
                user.learn("hello", ENGLISH_TAG, 1).unwrap();
            }
            2 => {
                user.remove("中国", "zhong guo").unwrap();
                user.set_blocked("hello", ENGLISH_TAG, true).unwrap();
            }
            3 => user.import_tsv("# migala-userdict\t2\n你好\tni hao\t4\t1\t0\t0\n").unwrap(),
            _ => {
                for _ in 0..130 {
                    user.learn("明天", "ming tian", 1).unwrap();
                }
            }
        }
        user.update_cache(version, &mut grouped, &mut english).unwrap();
        version = user.version();
        let (expected, foreign) = user.load_all_split().unwrap();
        assert_eq!(grouped, expected);
        assert_eq!(english, foreign);
    }
}
