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
        grouped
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
        profile
    }
}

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

    pub fn hints(self) -> &'static BTreeMap<String, BTreeMap<char, String>> {
        &self.profile().hints
    }
}
