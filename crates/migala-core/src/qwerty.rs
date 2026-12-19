use std::{collections::BTreeMap, sync::LazyLock};

use serde::Deserialize;

use crate::{
    scheme::{split_syllable, ZERO_INITIALS},
    syllables, SyllableId,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, Deserialize)]
#[serde(try_from = "i32", into = "i32")]
pub struct QwertyScheme(usize);

impl TryFrom<i32> for QwertyScheme {
    type Error = &'static str;

    fn try_from(mode: i32) -> Result<Self, Self::Error> {
        match mode {
            3..=8 | 13..=18 => Ok(Self((mode - 3) as usize)),
            _ => Err("invalid QWERTY scheme"),
        }
    }
}

impl From<QwertyScheme> for i32 {
    fn from(scheme: QwertyScheme) -> Self {
        scheme.0 as i32 + 3
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Definition {
    name: String,
    zh: char,
    ch: char,
    sh: char,
    zero: String,
    zero_alias: Option<String>,
    finals: BTreeMap<char, String>,
}

#[derive(Default)]
struct Profile {
    extended: BTreeMap<String, Vec<SyllableId>>,
    codes: BTreeMap<String, Vec<SyllableId>>,
    hints: BTreeMap<String, BTreeMap<char, String>>,
}

pub(crate) const GROUPS: [&str; 14] = [
    "qw", "er", "ty", "ui", "op", "as", "df", "gh", "jk", "l;", "zx", "cv", "bn", "m",
];

pub(crate) fn group(key: char) -> char {
    GROUPS
        .iter()
        .find(|pair| pair.contains(key))
        .unwrap()
        .as_bytes()[0]
        .to_ascii_uppercase() as char
}

impl Profile {
    fn grouped(&self) -> Self {
        let mut grouped = Self::default();
        let mut idle = BTreeMap::new();
        for pair in GROUPS {
            let labels = pair
                .chars()
                .filter_map(|key| self.hints[""].get(&key))
                .map(|hint| hint.replace('\n', "·"))
                .collect::<Vec<_>>();
            idle.insert(
                pair.as_bytes()[0].to_ascii_uppercase() as char,
                labels.join("\n"),
            );
        }
        grouped.hints.insert(String::new(), idle);
        for (code, ids) in self.codes.iter().filter(|(code, _)| code.len() == 2) {
            let first = code.as_bytes()[0] as char;
            let last = code.as_bytes()[1] as char;
            for initial in [first, group(first)] {
                for final_key in [last, group(last)] {
                    for &id in ids {
                        for hint in self.hints[&code[..1]][&last].split('/') {
                            grouped.insert(&format!("{initial}{final_key}"), id, hint);
                        }
                    }
                }
            }
        }
        for (code, ids) in &self.extended {
            // Fourteen-key layouts disambiguate with the existing sidebar.
            if code.len() != 2 || EXACT_CODES.iter().any(|(exact, _)| exact == code) {
                continue;
            }
            let first = code.as_bytes()[0] as char;
            let last = code.as_bytes()[1] as char;
            for initial in [first, group(first)] {
                for final_key in [last, group(last)] {
                    for &id in ids.iter().filter(|id| id.is_supplement()) {
                        grouped.extend_code(format!("{initial}{final_key}"), id);
                    }
                }
            }
        }
        grouped
    }

    // Retain the classic keycap/decode contract. For each extended code store
    // the complete options, so every input slot uses the same lookup.
    fn extend_code(&mut self, code: String, id: SyllableId) {
        // A live initial can complete to any regular syllable, including
        // supplemental readings. Precision aliases require both keys.
        let precise = EXACT_CODES.iter().any(|(alias, _)| *alias == code);
        for piece in std::iter::once(code.as_str()).chain((!precise).then_some(&code[..1])) {
            let ids = self
                .extended
                .entry(piece.to_owned())
                .or_insert_with(|| self.codes.get(piece).cloned().unwrap_or_default());
            if !ids.contains(&id) {
                ids.push(id);
            }
        }
    }

    fn insert(&mut self, code: &str, id: SyllableId, hint: &str) {
        assert_eq!(code.len(), 2);
        let initial = &code[..1];
        let key = code.as_bytes()[1] as char;
        for prefix in [initial, code] {
            let ids = self.codes.entry(prefix.to_owned()).or_default();
            if !ids.contains(&id) {
                ids.push(id);
            }
        }
        let label = self
            .hints
            .entry(initial.to_owned())
            .or_default()
            .entry(key)
            .or_default();
        if !label.split('/').any(|item| item == hint) {
            if !label.is_empty() {
                label.push('/');
            }
            label.push_str(hint);
        }
    }

    fn build(def: Definition) -> Self {
        let mut profile = Self::default();
        let mut finals = BTreeMap::new();
        let mut idle = BTreeMap::new();
        for (&key, values) in &def.finals {
            for value in values.split_whitespace() {
                assert!(finals.insert(value, key).is_none());
            }
            idle.insert(key, values.replace("ue üe", "üe").replace(' ', "/"));
        }
        for row in std::iter::once(&def.zero).chain(def.zero_alias.iter()) {
            assert_eq!(row.split_whitespace().count(), ZERO_INITIALS.len());
            for (code, spelling) in row.split_whitespace().zip(ZERO_INITIALS) {
                profile.insert(code, SyllableId::parse(spelling).unwrap(), spelling);
                let label = idle.get_mut(&code.chars().next().unwrap()).unwrap();
                if !label.starts_with('零') {
                    label.insert_str(0, "零\n");
                }
            }
        }
        for (key, onset) in [(def.zh, "zh"), (def.ch, "ch"), (def.sh, "sh")] {
            idle.get_mut(&key)
                .unwrap()
                .insert_str(0, &format!("{onset}\n"));
        }
        profile.hints.insert(String::new(), idle);
        for &spelling in syllables() {
            let (initial, _) = split_syllable(spelling).unwrap();
            let first = match initial {
                "" => continue,
                "zh" => def.zh,
                "ch" => def.ch,
                "sh" => def.sh,
                _ => initial.chars().next().unwrap(),
            };
            let rhyme = &spelling[initial.len()..];
            let id = SyllableId::parse(spelling).unwrap();
            let second = finals
                .get(rhyme)
                .unwrap_or_else(|| panic!("{}: {spelling}", def.name));
            profile.insert(&format!("{first}{second}"), id, rhyme);
            if matches!(initial, "j" | "q" | "x" | "y") && rhyme == "u" {
                profile.insert(&format!("{first}{}", finals["ü"]), id, "ü");
            }
        }
        for spelling in crate::scheme::EXTRA {
            let compatible = crate::scheme::double_spelling(spelling);
            let (initial, rhyme) = split_syllable(compatible).unwrap();
            let id = SyllableId::parse(spelling).unwrap();
            if initial.is_empty() {
                let i = ZERO_INITIALS.iter().position(|s| *s == compatible).unwrap();
                for row in std::iter::once(&def.zero).chain(def.zero_alias.iter()) {
                    profile.extend_code(row.split_whitespace().nth(i).unwrap().to_owned(), id);
                }
            } else {
                profile.extend_code(format!("{initial}{}", finals[rhyme]), id);
            }
        }
        for (code, spelling) in EXACT_CODES {
            assert!(profile.codes.contains_key(&code[..1]));
            assert!(!profile.codes.contains_key(code) && !profile.extended.contains_key(code));
            profile.extend_code(code.to_owned(), SyllableId::parse(spelling).unwrap());
        }
        profile
    }
}

// Unused pairs common to all six layouts. Unlike the compatible main codes,
// these always identify exactly one reading and require no new UI surface.
const EXACT_CODES: [(&str, &str); 12] = [
    ("om", "m"),
    ("on", "n"),
    ("oc", "ng"),
    ("ov", "hm"),
    ("ox", "hng"),
    ("wm", "mu"),
    ("wn", "en"),
    ("wc", "eng"),
    ("wv", "hen"),
    ("wx", "heng"),
    ("qo", "lo"),
    ("xo", "luo"),
];

impl QwertyScheme {
    pub fn is_fourteen(self) -> bool {
        self.0 >= 10
    }

    fn profile(self) -> &'static Profile {
        static PROFILES: LazyLock<[Profile; 6]> = LazyLock::new(|| {
            let definitions: [Definition; 6] = serde_json::from_str(include_str!(
                "../../../shared-assets/schemes/qwerty-shuangpin.json"
            ))
            .unwrap();
            definitions.map(Profile::build)
        });
        static GROUPED: LazyLock<[Profile; 6]> =
            LazyLock::new(|| std::array::from_fn(|index| PROFILES[index].grouped()));
        if self.is_fourteen() {
            &GROUPED[self.0 - 10]
        } else {
            &PROFILES[self.0]
        }
    }

    pub fn decode(self, code: &str) -> &'static [SyllableId] {
        self.profile().codes.get(code).map_or(&[], Vec::as_slice)
    }

    pub(crate) fn is_exact_alias(self, code: &str) -> bool {
        !self.is_fourteen() && EXACT_CODES.iter().any(|&(alias, _)| alias == code)
    }

    pub(crate) fn input_options(self, code: &str) -> &'static [SyllableId] {
        self.profile()
            .extended
            .get(code)
            .map_or_else(|| self.decode(code), Vec::as_slice)
    }

    pub fn hints(self) -> &'static BTreeMap<String, BTreeMap<char, String>> {
        &self.profile().hints
    }
}
