use std::path::Path;

use rusqlite::{params, Connection};

use crate::{invalid, Result};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UserWord {
    pub word: String,
    pub pinyin: String,
    pub frequency: i64,
    pub pinned: bool,
    pub blocked: bool,
}
pub struct UserDict {
    connection: Connection,
}
impl UserDict {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let connection = Connection::open(path)?;
        let dict = Self { connection };
        dict.init()?;
        Ok(dict)
    }
    pub fn in_memory() -> Result<Self> {
        let connection = Connection::open_in_memory()?;
        let dict = Self { connection };
        dict.init()?;
        Ok(dict)
    }
    fn init(&self) -> Result<()> {
        self.connection.execute_batch("CREATE TABLE IF NOT EXISTS words(word TEXT PRIMARY KEY,pinyin TEXT NOT NULL,frequency INTEGER NOT NULL DEFAULT 0,pinned INTEGER NOT NULL DEFAULT 0,blocked INTEGER NOT NULL DEFAULT 0);")?;
        Ok(())
    }
    pub fn learn(&self, word: &str, pinyin: &str, amount: i64) -> Result<()> {
        self.connection.execute("INSERT INTO words(word,pinyin,frequency) VALUES(?1,?2,?3) ON CONFLICT(word) DO UPDATE SET frequency=frequency+excluded.frequency,pinyin=excluded.pinyin", params![word,pinyin,amount])?;
        Ok(())
    }
    pub fn set_pinned(&self, word: &str, pinned: bool) -> Result<()> {
        self.connection.execute(
            "UPDATE words SET pinned=?2 WHERE word=?1",
            params![word, pinned as i32],
        )?;
        Ok(())
    }
    pub fn set_blocked(&self, word: &str, blocked: bool) -> Result<()> {
        self.connection.execute(
            "UPDATE words SET blocked=?2 WHERE word=?1",
            params![word, blocked as i32],
        )?;
        Ok(())
    }
    pub fn all(&self) -> Result<Vec<UserWord>> {
        let mut stmt = self
            .connection
            .prepare("SELECT word,pinyin,frequency,pinned,blocked FROM words ORDER BY word")?;
        let rows = stmt.query_map([], |row| {
            Ok(UserWord {
                word: row.get(0)?,
                pinyin: row.get(1)?,
                frequency: row.get(2)?,
                pinned: row.get::<_, i32>(3)? != 0,
                blocked: row.get::<_, i32>(4)? != 0,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }
    pub fn export_tsv(&self) -> Result<String> {
        let mut text =
            String::from("# migala-userdict\t1\n# word\tpinyin\tfrequency\tpinned\tblocked\n");
        for item in self.all()? {
            text.push_str(&format!(
                "{}\t{}\t{}\t{}\t{}\n",
                item.word.replace('\t', " "),
                item.pinyin.replace('\t', " "),
                item.frequency,
                item.pinned as u8,
                item.blocked as u8
            ));
        }
        Ok(text)
    }
    pub fn import_tsv(&self, text: &str) -> Result<()> {
        let tx = self.connection.unchecked_transaction()?;
        for line in text
            .lines()
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
        {
            let fields: Vec<_> = line.split('\t').collect();
            if fields.len() != 5 {
                return Err(invalid("invalid user dictionary TSV row"));
            }
            tx.execute("INSERT INTO words(word,pinyin,frequency,pinned,blocked) VALUES(?1,?2,?3,?4,?5) ON CONFLICT(word) DO UPDATE SET pinyin=excluded.pinyin,frequency=excluded.frequency,pinned=excluded.pinned,blocked=excluded.blocked", params![fields[0], fields[1], fields[2].parse::<i64>().map_err(|_| invalid("invalid frequency"))?, fields[3] == "1", fields[4] == "1"])?;
        }
        tx.commit()?;
        Ok(())
    }
}
