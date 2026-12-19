use std::{collections::BTreeMap, path::Path, sync::LazyLock};

use serde::{de, Deserialize, Deserializer};

use crate::{invalid, Result};

const BUILTIN: &str = include_str!("../../../shared-assets/schemes/migala3.json");
pub(crate) const INVENTORY: &str =
    include_str!("../../../shared-assets/schemes/mandarin-syllables.txt");
// Append-only supplement. Old dictionary IDs and the 413-key scheme contract stay stable.
// Syllabic nasals have no independent final in the existing double-pinyin layouts.
pub(crate) const EXTRA: [&str; 10] = [
    "biang", "cei", "fiao", "hm", "hng", "len", "m", "n", "ng", "wong",
];

pub(crate) fn double_spelling(spelling: &str) -> &str {
    match spelling {
        "hm" => "hen",
        "hng" => "heng",
        "m" => "mu",
        "n" => "en",
        "ng" => "eng",
        other => other,
    }
}

pub(crate) fn inventory_hash() -> u32 {
    let mut hash = crc32fast::Hasher::new();
    hash.update(INVENTORY.as_bytes());
    for s in EXTRA {
        hash.update(s.as_bytes());
        hash.update(b"\n");
    }
    hash.finalize()
}

const INITIALS: [&str; 23] = [
    "b", "c", "ch", "d", "f", "g", "h", "j", "k", "l", "m", "n", "p", "q", "r", "s", "sh", "t",
    "w", "x", "y", "z", "zh",
];
const FINALS: [&str; 34] = [
    "a", "ai", "an", "ang", "ao", "e", "ei", "en", "eng", "er", "i", "ia", "ian", "iang", "iao",
    "ie", "in", "ing", "iong", "iu", "o", "ong", "ou", "u", "ua", "uai", "uan", "uang", "ue", "ui",
    "un", "uo", "v", "ve",
];
pub(crate) const ZERO_INITIALS: [&str; 12] = [
    "a", "ai", "an", "ang", "ao", "e", "ei", "en", "eng", "er", "o", "ou",
];

pub fn syllables() -> &'static [&'static str] {
    static SYLLABLES: LazyLock<Vec<&str>> = LazyLock::new(|| {
        let syllables: Vec<_> = INVENTORY.lines().collect();
        debug_assert!(syllables.windows(2).all(|pair| pair[0] < pair[1]));
        syllables
    });
    &SYLLABLES
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SyllableId(u16);

impl SyllableId {
    pub fn parse(spelling: &str) -> Option<Self> {
        let spelling = spelling.trim();
        let normalized;
        let spelling = if spelling
            .bytes()
            .any(|b| b.is_ascii_uppercase() || matches!(b, b'v' | b':'))
            || spelling.contains('Ü')
        {
            normalized = spelling
                .to_ascii_lowercase()
                .replace(['v', 'Ü'], "ü")
                .replace("u:", "ü");
            normalized.as_str()
        } else {
            spelling
        };
        let spelling = match spelling {
            "nue" => "nüe",
            "lue" => "lüe",
            "jü" => "ju",
            "qü" => "qu",
            "xü" => "xu",
            "yü" => "yu",
            "jüe" => "jue",
            "qüe" => "que",
            "xüe" => "xue",
            "yüe" => "yue",
            "jüan" => "juan",
            "qüan" => "quan",
            "xüan" => "xuan",
            "yüan" => "yuan",
            "jün" => "jun",
            "qün" => "qun",
            "xün" => "xun",
            "yün" => "yun",
            other => other,
        };
        syllables()
            .binary_search(&spelling)
            .ok()
            .or_else(|| {
                EXTRA
                    .binary_search(&spelling)
                    .ok()
                    .map(|i| i + syllables().len())
            })
            .map(|id| Self(id as u16))
    }

    pub fn from_raw(id: u16) -> Option<Self> {
        (usize::from(id) < syllables().len() + EXTRA.len()).then_some(Self(id))
    }

    pub(crate) fn is_supplement(self) -> bool {
        usize::from(self.0) >= syllables().len()
    }

    pub const fn raw(self) -> u16 {
        self.0
    }

    pub fn spelling(self) -> &'static str {
        let i = usize::from(self.0);
        syllables()
            .get(i)
            .copied()
            .unwrap_or_else(|| EXTRA[i - syllables().len()])
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DigitPair([u8; 2]);

impl DigitPair {
    pub fn new(initial: u8, final_: u8) -> Option<Self> {
        ((2..=9).contains(&initial) && final_ <= 9).then_some(Self([initial, final_]))
    }

    pub const fn digits(self) -> [u8; 2] {
        self.0
    }

    fn index(self) -> usize {
        usize::from(self.0[0]) * 10 + usize::from(self.0[1])
    }
}

pub fn digit(key: char) -> Option<u8> {
    key.is_ascii_digit().then(|| key as u8 - b'0')
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SchemeFile {
    scheme_id: String,
    display_name: String,
    version: u32,
    zero_initial_key: String,
    #[serde(deserialize_with = "unique_rows")]
    initials: BTreeMap<String, Vec<String>>,
    #[serde(deserialize_with = "unique_rows")]
    finals: BTreeMap<String, Vec<String>>,
}

fn unique_rows<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<BTreeMap<String, Vec<String>>, D::Error> {
    struct Rows;
    impl<'de> de::Visitor<'de> for Rows {
        type Value = BTreeMap<String, Vec<String>>;

        fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            formatter.write_str("a map of unique digits to arrays of spellings")
        }

        fn visit_map<M: de::MapAccess<'de>>(
            self,
            mut map: M,
        ) -> std::result::Result<Self::Value, M::Error> {
            let mut rows = BTreeMap::new();
            while let Some((key, values)) = map.next_entry::<String, Vec<String>>()? {
                if rows.insert(key.clone(), values).is_some() {
                    return Err(de::Error::custom(format!("duplicate key {key}")));
                }
            }
            Ok(rows)
        }
    }
    deserializer.deserialize_map(Rows)
}

pub struct ShuangpinScheme {
    pub scheme_id: String,
    pub display_name: String,
    pub zero_initial_key: u8,
    final_keys: [bool; 10],
    syllable_to_pair: Vec<DigitPair>,
    pair_to_syllables: [Vec<SyllableId>; 100],
    initial_to_syllables: [Vec<SyllableId>; 10],
}

impl ShuangpinScheme {
    pub fn has_finals(&self, key: u8) -> bool {
        self.final_keys
            .get(usize::from(key))
            .copied()
            .unwrap_or(false)
    }

    pub fn encode(&self, syllable: SyllableId) -> DigitPair {
        self.syllable_to_pair[usize::from(syllable.raw())]
    }

    pub fn decode(&self, pair: DigitPair) -> &[SyllableId] {
        &self.pair_to_syllables[pair.index()]
    }

    pub fn prefix(&self, initial: u8) -> &[SyllableId] {
        self.initial_to_syllables
            .get(usize::from(initial))
            .map_or(&[], Vec::as_slice)
    }
}

pub struct ShuangpinSchemeLoader;

impl ShuangpinSchemeLoader {
    pub fn builtin() -> Result<ShuangpinScheme> {
        Self::from_json(BUILTIN)
    }

    pub fn from_file(path: &Path) -> Result<ShuangpinScheme> {
        Self::from_json(&std::fs::read_to_string(path)?)
    }

    pub fn from_json(json: &str) -> Result<ShuangpinScheme> {
        let scheme: SchemeFile = serde_json::from_str(json)?;
        if scheme.version != 1
            || scheme.scheme_id.trim().is_empty()
            || scheme.display_name.trim().is_empty()
        {
            return Err(invalid(
                "scheme requires version 1, schemeId and displayName",
            ));
        }
        let zero_initial_key = parse_key(&scheme.zero_initial_key, 2)?;
        let initials = invert(&scheme.initials, &INITIALS, 2, "initial")?;
        let finals = invert(&scheme.finals, &FINALS, 0, "final")?;
        let mut final_keys = [false; 10];
        for &key in finals.values() {
            final_keys[usize::from(key)] = true;
        }
        let mut result = ShuangpinScheme {
            scheme_id: scheme.scheme_id,
            display_name: scheme.display_name,
            zero_initial_key,
            final_keys,
            syllable_to_pair: Vec::with_capacity(syllables().len()),
            pair_to_syllables: std::array::from_fn(|_| Vec::new()),
            initial_to_syllables: std::array::from_fn(|_| Vec::new()),
        };
        for (index, &spelling) in syllables().iter().chain(EXTRA.iter()).enumerate() {
            let (initial, final_) = split_syllable(double_spelling(spelling))?;
            let first = if initial.is_empty() {
                Some(zero_initial_key)
            } else {
                initials.get(initial).copied()
            };
            let pair = first
                .zip(finals.get(final_).copied())
                .and_then(|(a, b)| DigitPair::new(a, b))
                .ok_or_else(|| {
                    invalid(format!(
                        "scheme cannot encode {spelling} (missing {initial:?} or {final_:?})"
                    ))
                })?;
            let syllable = SyllableId(index as u16);
            result.syllable_to_pair.push(pair);
            result.pair_to_syllables[pair.index()].push(syllable);
            result.initial_to_syllables[usize::from(pair.0[0])].push(syllable);
        }
        Ok(result)
    }
}

fn parse_key(value: &str, minimum: u8) -> Result<u8> {
    match value.as_bytes() {
        [key] if key.is_ascii_digit() && key - b'0' >= minimum => Ok(key - b'0'),
        _ => Err(invalid(format!(
            "invalid scheme key {value:?}, expected {minimum}–9"
        ))),
    }
}

fn invert<'a>(
    rows: &'a BTreeMap<String, Vec<String>>,
    inventory: &[&str],
    minimum: u8,
    kind: &str,
) -> Result<BTreeMap<&'a str, u8>> {
    let mut result = BTreeMap::new();
    for (key, row) in rows {
        let key = parse_key(key, minimum)?;
        for spelling in row {
            if !inventory.contains(&spelling.as_str()) {
                return Err(invalid(format!("unknown {kind} {spelling:?}")));
            }
            if result.insert(spelling.as_str(), key).is_some() {
                return Err(invalid(format!("duplicate {kind} {spelling:?}")));
            }
        }
    }
    Ok(result)
}

pub(crate) fn split_syllable(spelling: &str) -> Result<(&str, &str)> {
    if ZERO_INITIALS.contains(&spelling) {
        return Ok(("", spelling));
    }
    let initial = INITIALS
        .iter()
        .copied()
        .filter(|initial| spelling.starts_with(initial))
        .max_by_key(|initial| initial.len())
        .ok_or_else(|| invalid(format!("inventory has no initial for {spelling}")))?;
    let final_ = &spelling[initial.len()..];
    let final_ = match (initial, final_) {
        ("j" | "q" | "x" | "y", "u") | ("n" | "l", "ü") => "v",
        ("n" | "l", "üe") => "ve",
        _ => final_,
    };
    Ok((initial, final_))
}
