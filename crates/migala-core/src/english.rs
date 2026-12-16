use std::{
    collections::{HashMap, HashSet},
    sync::LazyLock,
};

use crate::{
    full_pinyin::spelling_to_t9,
    session::{Candidate, CandidateKind, CommittedSegment},
    user_dict::{now, UserWord, ENGLISH_TAG},
};

pub(crate) struct EnglishEntry {
    pub display: &'static str,
    pub lower: &'static str,
    pub score: f32,
    pub allow_inline_mix: bool,
}

/// Curated high-frequency English words, tech terms, and acronyms commonly mixed
/// into daily Chinese typing (both standalone and inline CJK+EN like `连接WiFi`, `看下Bug`).
const LEXICON: &[(&str, &str, f32, bool)] = &[
    // Ultra-common inline acronyms & tech/daily words (allow_inline_mix = true)
    ("WiFi", "wifi", -6.4, true),
    ("OK", "ok", -6.2, true),
    ("App", "app", -6.5, true),
    ("AI", "ai", -6.8, true),
    ("UI", "ui", -7.0, true),
    ("UX", "ux", -7.8, true),
    ("API", "api", -7.0, true),
    ("Bug", "bug", -6.6, true),
    ("PPT", "ppt", -6.6, true),
    ("PDF", "pdf", -6.6, true),
    ("VIP", "vip", -6.8, true),
    ("USB", "usb", -7.0, true),
    ("APK", "apk", -7.0, true),
    ("SDK", "sdk", -7.2, true),
    ("iOS", "ios", -6.8, true),
    ("Mac", "mac", -7.0, true),
    ("iPad", "ipad", -7.0, true),
    ("iPhone", "iphone", -6.6, true),
    ("AirPods", "airpods", -7.2, true),
    ("Android", "android", -6.8, true),
    ("Windows", "windows", -7.0, true),
    ("Linux", "linux", -7.2, true),
    ("Offer", "offer", -6.8, true),
    ("Demo", "demo", -7.0, true),
    ("Email", "email", -7.0, true),
    ("Excel", "excel", -7.0, true),
    ("Word", "word", -7.2, true),
    ("Git", "git", -7.2, true),
    ("GitHub", "github", -7.0, true),
    ("Docker", "docker", -7.4, true),
    ("Python", "python", -7.0, true),
    ("Rust", "rust", -7.2, true),
    ("Java", "java", -7.2, true),
    ("Kotlin", "kotlin", -7.4, true),
    ("Swift", "swift", -7.4, true),
    ("JSON", "json", -7.2, true),
    ("YAML", "yaml", -7.8, true),
    ("HTML", "html", -7.4, true),
    ("HTTP", "http", -7.4, true),
    ("HTTPS", "https", -7.4, true),
    ("SQL", "sql", -7.4, true),
    ("URL", "url", -7.4, true),
    ("ZIP", "zip", -7.3, true),
    ("CPU", "cpu", -7.1, true),
    ("GPU", "gpu", -7.1, true),
    ("NPU", "npu", -7.6, true),
    ("RAM", "ram", -7.6, true),
    ("SSD", "ssd", -7.4, true),
    ("FPS", "fps", -7.4, true),
    ("HDMI", "hdmi", -7.6, true),
    ("OTA", "ota", -7.6, true),
    ("SIM", "sim", -7.5, true),
    ("CEO", "ceo", -7.4, true),
    ("CTO", "cto", -7.6, true),
    ("KPI", "kpi", -7.2, true),
    ("OKR", "okr", -7.3, true),
    ("LLM", "llm", -7.3, true),
    ("GPT", "gpt", -7.1, true),
    ("ChatGPT", "chatgpt", -6.9, true),
    ("Claude", "claude", -7.2, true),
    ("Nova", "nova", -7.4, true),
    ("Orca", "orca", -7.4, true),
    // Common standalone conversational English words (allow_inline_mix = false for short collision-prone ones)
    ("Hello", "hello", -6.8, true),
    ("Hi", "hi", -7.5, false),
    ("Thanks", "thanks", -7.0, true),
    ("Sorry", "sorry", -7.0, true),
    ("Nice", "nice", -7.2, false),
    ("Cool", "cool", -7.2, true),
    ("Good", "good", -7.2, true),
    ("Great", "great", -7.4, true),
    ("Yes", "yes", -7.2, false),
    ("No", "no", -7.8, false),
    ("Bye", "bye", -7.2, false),
    ("Team", "team", -7.2, true),
    ("Code", "code", -7.3, true),
    ("Test", "test", -7.3, true),
    ("Link", "link", -7.4, true),
    ("File", "file", -7.5, true),
    ("Push", "push", -7.4, true),
    ("Pull", "pull", -7.5, true),
    ("Merge", "merge", -7.5, true),
    ("Build", "build", -7.5, true),
    ("Check", "check", -7.5, true),
    ("Review", "review", -7.4, true),
    ("Meeting", "meeting", -7.4, true),
    ("Online", "online", -7.4, true),
    ("Pro", "pro", -7.4, false),
    ("Max", "max", -7.4, false),
    ("Plus", "plus", -7.4, true),
    ("Mini", "mini", -7.5, false),
    ("Ultra", "ultra", -7.4, true),
    ("ID", "id", -7.5, false),
    ("IP", "ip", -7.5, false),
    ("PR", "pr", -7.6, false),
    ("HR", "hr", -7.5, false),
    ("PM", "pm", -7.6, false),
    ("VS", "vs", -7.5, false),
];

struct EnglishTables {
    entries: Vec<EnglishEntry>,
    by_lower: HashMap<&'static str, usize>,
    by_prefix: HashMap<String, Vec<usize>>,
    by_t9: HashMap<Vec<u8>, Vec<usize>>,
}

fn tables() -> &'static EnglishTables {
    static TABLES: LazyLock<EnglishTables> = LazyLock::new(|| {
        let mut entries = Vec::with_capacity(LEXICON.len());
        let mut by_lower = HashMap::new();
        let mut by_prefix: HashMap<String, Vec<usize>> = HashMap::new();
        let mut by_t9: HashMap<Vec<u8>, Vec<usize>> = HashMap::new();

        for (idx, &(display, lower, score, allow_inline_mix)) in LEXICON.iter().enumerate() {
            entries.push(EnglishEntry {
                display,
                lower,
                score,
                allow_inline_mix,
            });
            by_lower.insert(lower, idx);
            for len in 2..=lower.len() {
                by_prefix
                    .entry(lower[..len].to_owned())
                    .or_default()
                    .push(idx);
            }
            let t9 = spelling_to_t9(lower);
            if t9.len() >= 2 {
                by_t9.entry(t9).or_default().push(idx);
            }
        }
        EnglishTables {
            entries,
            by_lower,
            by_prefix,
            by_t9,
        }
    });
    &TABLES
}

// Only used on a terminal edge in 26-key full pinyin. Keep these
// abbreviations out of English completion and the digit index.
pub(crate) fn mixed_suffix(slice: &str) -> Option<(&'static str, f32)> {
    let value = match slice {
        "gps" => "GPS",
        "atm" => "ATM",
        "dna" => "DNA",
        "vpn" => "VPN",
        "sms" => "SMS",
        "faq" => "FAQ",
        "nfc" => "NFC",
        "pin" => "PIN",
        "id" => "ID",
        "ip" => "IP",
        "lcd" => "LCD",
        "led" => "LED",
        "gif" => "GIF",
        "jpg" => "JPG",
        "png" => "PNG",
        "csv" => "CSV",
        "xml" => "XML",
        "dvd" => "DVD",
        "simd" => "SIMD",
        "qr" => "QR",
        "vr" => "VR",
        "ar" => "AR",
        _ => return None,
    };
    // A syllable is usually Chinese. Short or vowel-bearing suffixes also
    // frequently coincide with a partially typed Chinese continuation.
    let has_vowel = slice.contains(['a', 'e', 'i', 'o', 'u']);
    let score = if crate::SyllableId::parse(slice).is_some() {
        -16.0
    } else if slice.len() == 2 && !has_vowel {
        // Two bare initials compete with common two-syllable words.
        -15.0
    } else if has_vowel {
        -12.0
    } else {
        -11.0
    };
    Some((value, score))
}

pub(crate) fn suffix_context_bonus(head: &str, head_score: f32, suffix: &str) -> f32 {
    const CREDENTIALS: &[&str] = &[
        "密码", "口令", "输入", "重置", "验证", "修改", "忘记", "设置", "更改", "绑定",
    ];
    // Context only adjusts a competing path. It never licenses or excludes
    // an abbreviation. Match the last word even inside a longer phrase.
    const TECHNICAL_ACTIONS: &[&str] = &[
        "连接", "断开", "检测", "测试", "扫描", "检查", "分析", "鉴定", "识别", "解析", "读取",
        "上传", "下载", "发送", "接收", "保存", "导入", "导出", "转换", "编辑", "插入",
    ];
    if suffix == "PIN" {
        return if CREDENTIALS.iter().any(|word| head.ends_with(word)) {
            9.0
        } else {
            0.0
        };
    }
    // A frequent lexical unit is stronger evidence of a boundary for
    // identifiers than a single syllable or a rare partial segmentation.
    let frequent_identifier =
        matches!(suffix, "ID" | "IP") && head_score >= -10.0 && head.chars().count() >= 2;
    if frequent_identifier || TECHNICAL_ACTIONS.contains(&head) {
        4.0
    } else {
        0.0
    }
}

/// Find inline English words starting at `slice` for mixed CJK+English Viterbi paths
/// (e.g. `lianjiewifi` -> `连接` + `WiFi`, `kanxiabug` -> `看下` + `Bug`).
pub(crate) fn inline_matches(
    slice: &str,
    at_start_of_input: bool,
) -> Vec<(usize, &'static EnglishEntry)> {
    let tbl = tables();
    let max_len = slice.len().min(10);
    let mut out = Vec::new();
    for len in 2..=max_len {
        let sub = &slice[..len];
        if let Some(&idx) = tbl.by_lower.get(sub) {
            let entry = &tbl.entries[idx];
            if entry.allow_inline_mix || (at_start_of_input && len == slice.len()) {
                out.push((len, entry));
            }
        }
    }
    out
}

/// Prefix completion candidates for standalone English words in 26-key Chinese mode (`iph` -> `iPhone`).
pub(crate) fn prefix_completions(lower_input: &str) -> Vec<&'static EnglishEntry> {
    if lower_input.len() < 3 {
        return Vec::new();
    }
    let tbl = tables();
    let Some(indices) = tbl.by_prefix.get(lower_input) else {
        return Vec::new();
    };
    let mut list: Vec<&'static EnglishEntry> = indices
        .iter()
        .map(|&i| &tbl.entries[i])
        .filter(|e| e.lower != lower_input)
        .collect();
    list.sort_by(|a, b| b.score.total_cmp(&a.score));
    list.truncate(3);
    list
}

/// Exact T9 digit matches for high-frequency English words (`9434` -> `WiFi`, `65` -> `OK`, `778` -> `PPT`).
pub(crate) fn t9_matches(digits: &[u8]) -> Vec<&'static EnglishEntry> {
    if digits.len() < 2 || digits.len() > 8 {
        return Vec::new();
    }
    let tbl = tables();
    let Some(indices) = tbl.by_t9.get(digits) else {
        return Vec::new();
    };
    let mut list: Vec<&'static EnglishEntry> = indices.iter().map(|&i| &tbl.entries[i]).collect();
    list.sort_by(|a, b| b.score.total_cmp(&a.score));
    list.truncate(3);
    list
}

// ============================================================================
// Offline 40k English Lexicon + Smart Completion, Contraction & Fuzzy Engine
// ============================================================================

const EN_DICT_BLOB: &[u8] = include_bytes!("../../../shared-assets/dicts/en_dict.bin");

#[derive(Clone, Copy)]
struct DictWord {
    lower_off: u32,
    lower_len: u8,
    disp_off: u32,
    disp_len: u8,
    case_tag: u8,
    weight: u16,
}

struct EnDict {
    pool: String,
    words: Vec<DictWord>,
}

impl EnDict {
    fn lower<'a>(&'a self, w: &DictWord) -> &'a str {
        let start = w.lower_off as usize;
        &self.pool[start..start + w.lower_len as usize]
    }

    fn display<'a>(&'a self, w: &DictWord) -> &'a str {
        let start = w.disp_off as usize;
        &self.pool[start..start + w.disp_len as usize]
    }

    fn exact(&self, lower: &str) -> Option<&DictWord> {
        let target = lower.as_bytes();
        let idx = self
            .words
            .binary_search_by(|w| self.lower(w).as_bytes().cmp(target))
            .ok()?;
        Some(&self.words[idx])
    }

    fn prefix_slice(&self, prefix: &str) -> &[DictWord] {
        if prefix.is_empty() {
            return &[];
        }
        let pb = prefix.as_bytes();
        let lo = self
            .words
            .partition_point(|w| self.lower(w).as_bytes() < pb);
        let hi = self.words[lo..].partition_point(|w| self.lower(w).as_bytes().starts_with(pb));
        &self.words[lo..lo + hi]
    }
}

fn en_dict() -> &'static EnDict {
    static DICT: LazyLock<EnDict> = LazyLock::new(|| {
        assert!(
            EN_DICT_BLOB.len() >= 12 && &EN_DICT_BLOB[..8] == b"MGLENDC\x01",
            "invalid en_dict.bin header"
        );
        let count = u32::from_le_bytes(EN_DICT_BLOB[8..12].try_into().unwrap()) as usize;
        let mut pool = String::with_capacity(count * 9);
        let mut words = Vec::with_capacity(count);
        let mut prev = String::with_capacity(32);
        let mut pos = 12usize;

        for _ in 0..count {
            let shared = EN_DICT_BLOB[pos] as usize;
            let suffix_len = EN_DICT_BLOB[pos + 1] as usize;
            let weight = u16::from_le_bytes([EN_DICT_BLOB[pos + 2], EN_DICT_BLOB[pos + 3]]);
            let case_tag = EN_DICT_BLOB[pos + 4];
            pos += 5;

            let suffix = std::str::from_utf8(&EN_DICT_BLOB[pos..pos + suffix_len])
                .expect("ASCII suffix in en_dict.bin");
            pos += suffix_len;

            prev.truncate(shared);
            prev.push_str(suffix);

            let lower_off = pool.len() as u32;
            let lower_len = prev.len() as u8;
            pool.push_str(&prev);

            let (disp_off, disp_len) = match case_tag {
                0 => (lower_off, lower_len),
                1 => {
                    let doff = pool.len() as u32;
                    let mut chars = prev.chars();
                    if let Some(first) = chars.next() {
                        pool.push(first.to_ascii_uppercase());
                        pool.push_str(chars.as_str());
                    }
                    (doff, prev.len() as u8)
                }
                2 => {
                    let doff = pool.len() as u32;
                    for ch in prev.chars() {
                        pool.push(ch.to_ascii_uppercase());
                    }
                    (doff, prev.len() as u8)
                }
                _ => {
                    let dlen = EN_DICT_BLOB[pos] as usize;
                    pos += 1;
                    let disp = std::str::from_utf8(&EN_DICT_BLOB[pos..pos + dlen])
                        .expect("UTF-8 display in en_dict.bin");
                    pos += dlen;
                    let doff = pool.len() as u32;
                    pool.push_str(disp);
                    (doff, dlen as u8)
                }
            };

            words.push(DictWord {
                lower_off,
                lower_len,
                disp_off,
                disp_len,
                case_tag,
                weight,
            });
        }
        EnDict { pool, words }
    });
    &DICT
}

/// `(key_without_apostrophe, canonical_contraction, lower_with_apostrophe, primary_override, weight)`
const CONTRACTIONS: &[(&str, &str, &str, bool, u16)] = &[
    ("im", "I'm", "i'm", true, 56000),
    ("ive", "I've", "i've", true, 53500),
    ("ill", "I'll", "i'll", false, 54000),
    ("id", "I'd", "i'd", false, 52000),
    ("dont", "don't", "don't", true, 57000),
    ("cant", "can't", "can't", true, 56000),
    ("wont", "won't", "won't", true, 54500),
    ("didnt", "didn't", "didn't", true, 55000),
    ("isnt", "isn't", "isn't", true, 54000),
    ("doesnt", "doesn't", "doesn't", true, 54800),
    ("hasnt", "hasn't", "hasn't", true, 51500),
    ("havent", "haven't", "haven't", true, 52500),
    ("hadnt", "hadn't", "hadn't", true, 50500),
    ("wasnt", "wasn't", "wasn't", true, 53000),
    ("werent", "weren't", "weren't", true, 51500),
    ("arent", "aren't", "aren't", true, 52500),
    ("wouldnt", "wouldn't", "wouldn't", true, 53000),
    ("couldnt", "couldn't", "couldn't", true, 53000),
    ("shouldnt", "shouldn't", "shouldn't", true, 52500),
    ("mustnt", "mustn't", "mustn't", true, 48500),
    ("neednt", "needn't", "needn't", true, 48000),
    ("aint", "ain't", "ain't", true, 49500),
    ("youre", "you're", "you're", true, 55500),
    ("youve", "you've", "you've", true, 52500),
    ("youd", "you'd", "you'd", true, 51000),
    ("youll", "you'll", "you'll", true, 52500),
    ("theyre", "they're", "they're", true, 54000),
    ("theyve", "they've", "they've", true, 51000),
    ("theyd", "they'd", "they'd", true, 50000),
    ("theyll", "they'll", "they'll", true, 51500),
    ("weve", "we've", "we've", true, 52500),
    ("were", "we're", "we're", false, 53500),
    ("well", "we'll", "we'll", false, 52500),
    ("wed", "we'd", "we'd", false, 50000),
    ("hes", "he's", "he's", true, 53500),
    ("hed", "he'd", "he'd", true, 50000),
    ("hell", "he'll", "he'll", false, 50500),
    ("shes", "she's", "she's", true, 53500),
    ("shed", "she'd", "she'd", false, 50000),
    ("shell", "she'll", "she'll", false, 50500),
    ("its", "it's", "it's", false, 55500),
    ("itll", "it'll", "it'll", true, 52500),
    ("itd", "it'd", "it'd", true, 49000),
    ("thats", "that's", "that's", true, 55500),
    ("thatll", "that'll", "that'll", true, 50000),
    ("thatd", "that'd", "that'd", true, 48500),
    ("whats", "what's", "what's", true, 54500),
    ("whatre", "what're", "what're", true, 49500),
    ("whatll", "what'll", "what'll", true, 49500),
    ("whos", "who's", "who's", true, 52000),
    ("whove", "who've", "who've", true, 48500),
    ("wholl", "who'll", "who'll", true, 48500),
    ("wheres", "where's", "where's", true, 52000),
    ("heres", "here's", "here's", true, 52500),
    ("theres", "there's", "there's", true, 53500),
    ("hows", "how's", "how's", true, 51000),
    ("whens", "when's", "when's", true, 49500),
    ("whys", "why's", "why's", true, 49500),
    ("lets", "let's", "let's", true, 54500),
    ("yall", "y'all", "y'all", true, 49500),
    ("oclock", "o'clock", "o'clock", true, 49500),
];

/// High-frequency common multi-edit / phonetic misspellings mapped in O(1).
const COMMON_TYPOS: &[(&str, &str)] = &[
    ("teh", "the"),
    ("hte", "the"),
    ("adn", "and"),
    ("nad", "and"),
    ("taht", "that"),
    ("wiht", "with"),
    ("waht", "what"),
    ("thier", "their"),
    ("recieve", "receive"),
    ("recieved", "received"),
    ("recieving", "receiving"),
    ("becuase", "because"),
    ("beacuse", "because"),
    ("becasue", "because"),
    ("seperate", "separate"),
    ("definately", "definitely"),
    ("definitly", "definitely"),
    ("occured", "occurred"),
    ("untill", "until"),
    ("wierd", "weird"),
    ("enviroment", "environment"),
    ("goverment", "government"),
    ("accomodate", "accommodate"),
    ("acheive", "achieve"),
    ("adress", "address"),
    ("calender", "calendar"),
    ("collegue", "colleague"),
    ("comming", "coming"),
    ("grammer", "grammar"),
    ("independant", "independent"),
    ("knowlege", "knowledge"),
    ("liason", "liaison"),
    ("maintenence", "maintenance"),
    ("neccessary", "necessary"),
    ("noticable", "noticeable"),
    ("occassion", "occasion"),
    ("priviledge", "privilege"),
    ("recomend", "recommend"),
    ("refered", "referred"),
    ("succesful", "successful"),
    ("tommorow", "tomorrow"),
    ("tomorow", "tomorrow"),
    ("tounge", "tongue"),
    ("truely", "truly"),
    ("writting", "writing"),
    ("freind", "friend"),
    ("beleive", "believe"),
];

#[derive(Clone, Copy, PartialEq, Eq)]
enum CaseStyle {
    Lower,
    Title,
    AllCaps,
}

fn detect_case_style(raw: &str) -> CaseStyle {
    let mut letters = raw.chars().filter(|c| c.is_ascii_alphabetic());
    let Some(first) = letters.next() else {
        return CaseStyle::Lower;
    };
    let mut total_letters = 1usize;
    let mut all_upper = first.is_ascii_uppercase();
    let mut rest_all_lower = true;
    for ch in letters {
        total_letters += 1;
        if !ch.is_ascii_uppercase() {
            all_upper = false;
        }
        if !ch.is_ascii_lowercase() {
            rest_all_lower = false;
        }
    }
    if total_letters >= 2 && all_upper {
        CaseStyle::AllCaps
    } else if first.is_ascii_uppercase() && rest_all_lower {
        CaseStyle::Title
    } else {
        CaseStyle::Lower
    }
}

fn apply_case_style(canonical: &str, case_tag: u8, style: CaseStyle) -> String {
    match style {
        CaseStyle::AllCaps => canonical.to_ascii_uppercase(),
        CaseStyle::Title => {
            if case_tag == 2 {
                // Keep ALL-CAPS acronyms (`API`, `OK`, `PDF`) intact
                return canonical.to_owned();
            }
            let mut chars = canonical.chars();
            let Some(first) = chars.next() else {
                return String::new();
            };
            let mut out = String::with_capacity(canonical.len());
            out.push(first.to_ascii_uppercase());
            out.push_str(chars.as_str());
            out
        }
        CaseStyle::Lower => canonical.to_owned(),
    }
}

fn qwerty_neighbors(ch: u8) -> &'static [u8] {
    match ch {
        b'a' => b"qwsze",
        b'b' => b"vghn",
        b'c' => b"xdfv",
        b'd' => b"serfcx",
        b'e' => b"wsdrai",
        b'f' => b"drtgvc",
        b'g' => b"ftyhbv",
        b'h' => b"gyujnb",
        b'i' => b"ujkoae",
        b'j' => b"huikmn",
        b'k' => b"jiolm",
        b'l' => b"kop",
        b'm' => b"njk",
        b'n' => b"bhjm",
        b'o' => b"iklpau",
        b'p' => b"ol",
        b'q' => b"wa",
        b'r' => b"edft",
        b's' => b"awedxz",
        b't' => b"rfgy",
        b'u' => b"yhji",
        b'v' => b"cfgb",
        b'w' => b"qase",
        b'x' => b"zsdc",
        b'y' => b"tghu",
        b'z' => b"asx",
        _ => b"",
    }
}

fn make_en_candidate(
    text: String,
    score: f32,
    kind: CandidateKind,
    pinned: bool,
    corrected: bool,
    user_boosted: bool,
) -> Candidate {
    Candidate {
        text,
        score,
        kind,
        consumed_syllables: 1,
        pinyin: ENGLISH_TAG.to_owned(),
        segment: CommittedSegment::default(),
        pinned,
        corrected,
        user_boosted,
    }
}

struct RankedEntry {
    text: String,
    score: f32,
    pinned: bool,
    corrected: bool,
    user_boosted: bool,
}

/// Generate smart offline English completions, contractions, case-preserving forms,
/// typo/transposition rescues, and `@en` personal user-dictionary boosts.
pub(crate) fn suggest_words(
    raw_input: &str,
    user_words: &[UserWord],
    limit: usize,
) -> Vec<Candidate> {
    let trimmed = raw_input.trim();
    if limit == 0 || trimmed.is_empty() || trimmed.len() > 48 {
        return Vec::new();
    }
    if !trimmed.chars().any(|c| c.is_ascii_alphabetic())
        || !trimmed
            .chars()
            .all(|c| c.is_ascii_alphabetic() || c == '\'' || c == '-')
    {
        return Vec::new();
    }

    let dict = en_dict();
    let style = detect_case_style(trimmed);
    let lower_input = trimmed.to_ascii_lowercase();
    let lower_alpha: String = lower_input
        .chars()
        .filter(|c| c.is_ascii_alphabetic())
        .collect();
    let now_ts = now();

    let mut blocked_lower: HashSet<String> = HashSet::new();
    let mut user_by_lower: HashMap<String, &UserWord> = HashMap::new();
    for u in user_words {
        let low = u.word.to_ascii_lowercase();
        if u.blocked {
            blocked_lower.insert(low);
        } else {
            user_by_lower.insert(low, u);
        }
    }

    let mut results: Vec<Candidate> = Vec::with_capacity(limit);
    let mut seen: HashSet<String> = HashSet::with_capacity(limit * 2);

    // Candidate 0: Always the exact literal typed by the user
    seen.insert(trimmed.to_owned());
    results.push(make_en_candidate(
        trimmed.to_owned(),
        100.0,
        CandidateKind::Prefix,
        false,
        false,
        false,
    ));
    if results.len() >= limit {
        return results;
    }

    let mut push_unique = |entry: RankedEntry, results: &mut Vec<Candidate>| {
        if results.len() >= limit {
            return;
        }
        if blocked_lower.contains(&entry.text.to_ascii_lowercase()) {
            return;
        }
        if seen.insert(entry.text.clone()) {
            results.push(make_en_candidate(
                entry.text,
                entry.score,
                CandidateKind::Word,
                entry.pinned,
                entry.corrected,
                entry.user_boosted,
            ));
        }
    };

    // 1. User-pinned `@en` words matching prefix
    let mut pinned_matches: Vec<RankedEntry> = user_words
        .iter()
        .filter(|u| !u.blocked && u.pinned)
        .filter(|u| {
            let u_low = u.word.to_ascii_lowercase();
            u_low.starts_with(&lower_input) || u_low.replace('\'', "").starts_with(&lower_alpha)
        })
        .map(|u| RankedEntry {
            text: apply_case_style(&u.word, 3, style),
            score: 95.0 + u.user_boost(now_ts),
            pinned: true,
            corrected: false,
            user_boosted: u.frequency > 0,
        })
        .collect();
    pinned_matches.sort_by(|a, b| b.score.total_cmp(&a.score));
    for item in pinned_matches {
        push_unique(item, &mut results);
    }

    // 2. Standalone `"i"` / `"I"` special rule: `"I"`, `"I'm"`, `"I'll"`, `"I've"`, `"I'd"`
    if lower_input == "i" {
        for &(cand, score) in &[
            ("I", 92.0_f32),
            ("I'm", 91.5),
            ("I'll", 91.0),
            ("I've", 90.5),
            ("I'd", 90.0),
        ] {
            let formatted = if style == CaseStyle::AllCaps {
                cand.to_ascii_uppercase()
            } else {
                cand.to_owned()
            };
            let u_boost = user_by_lower
                .get(&formatted.to_ascii_lowercase())
                .filter(|u| u.frequency > 0);
            push_unique(
                RankedEntry {
                    text: formatted,
                    score: score + u_boost.map_or(0.0, |u| u.user_boost(now_ts) * 2.0),
                    pinned: false,
                    corrected: false,
                    user_boosted: u_boost.is_some(),
                },
                &mut results,
            );
        }
    }

    // 3. Primary exact contraction mapping (`dont` -> `don't`, `im` -> `I'm`, `cant` -> `can't`, etc.)
    for &(key_plain, canonical, lower_apos, primary_override, weight) in CONTRACTIONS {
        if primary_override && (lower_input == key_plain || lower_input == lower_apos) {
            let c_tag = if canonical.starts_with("I'") { 3 } else { 0 };
            let text = apply_case_style(canonical, c_tag, style);
            let u_boost = user_by_lower.get(lower_apos).filter(|u| u.frequency > 0);
            push_unique(
                RankedEntry {
                    text,
                    score: 90.0
                        + (weight as f32 / 10000.0)
                        + u_boost.map_or(0.0, |u| u.user_boost(now_ts) * 4.0),
                    pinned: false,
                    corrected: false,
                    user_boosted: u_boost.is_some(),
                },
                &mut results,
            );
        }
    }

    // 4. Gather prefix completions (static 40k lexicon + contractions + learned `@en` user words)
    let mut prefix_pool: Vec<RankedEntry> = Vec::new();
    let mut best_static_prefix_weight: u16 = 0;

    if !lower_input.contains('\'') {
        for w in dict.prefix_slice(&lower_input) {
            best_static_prefix_weight = best_static_prefix_weight.max(w.weight);
            let w_low = dict.lower(w);
            let disp = dict.display(w);
            let text = apply_case_style(disp, w.case_tag, style);
            let excess = w_low.len().saturating_sub(lower_input.len());
            let len_penalty = (excess.saturating_sub(3) as f32) * 0.14;
            let exact_case_bonus = if w_low == lower_input && text != trimmed {
                2.5
            } else {
                0.0
            };
            let u_word = user_by_lower.get(w_low).filter(|u| u.frequency > 0);
            let u_bonus = u_word.map_or(0.0, |u| 8.5 + u.user_boost(now_ts) * 4.5);
            let score = (w.weight as f32 / 5800.0) - len_penalty + exact_case_bonus + u_bonus;
            prefix_pool.push(RankedEntry {
                text,
                score,
                pinned: false,
                corrected: false,
                user_boosted: u_word.is_some(),
            });
        }
    }

    // Prefix / secondary contractions (`don` -> `don't`, `don'` -> `don't`, `i'` -> `I'm`/`I'll`...)
    if lower_input.len() >= 2 {
        for &(key_plain, canonical, lower_apos, _, weight) in CONTRACTIONS {
            let matches_prefix = if lower_input.contains('\'') {
                lower_apos.starts_with(&lower_input)
            } else {
                key_plain.starts_with(&lower_input)
            };
            if matches_prefix {
                let c_tag = if canonical.starts_with("I'") { 3 } else { 0 };
                let text = apply_case_style(canonical, c_tag, style);
                let excess = key_plain.len().saturating_sub(lower_alpha.len());
                let len_penalty = (excess.saturating_sub(2) as f32) * 0.16;
                let exact_bonus = if key_plain == lower_input || lower_apos == lower_input {
                    1.2
                } else {
                    0.0
                };
                let u_word = user_by_lower.get(lower_apos).filter(|u| u.frequency > 0);
                let u_bonus = u_word.map_or(0.0, |u| 8.5 + u.user_boost(now_ts) * 4.5);
                prefix_pool.push(RankedEntry {
                    text,
                    score: (weight as f32 / 5800.0) - len_penalty + exact_bonus + u_bonus,
                    pinned: false,
                    corrected: false,
                    user_boosted: u_word.is_some(),
                });
            }
        }
    }

    // Custom `@en` user-learned words not present in static 40k lexicon
    for u in user_words {
        if u.blocked || u.pinned || u.frequency <= 0 {
            continue;
        }
        let u_low = u.word.to_ascii_lowercase();
        let in_static = !u_low.contains('\'') && dict.exact(&u_low).is_some();
        let in_contraction = CONTRACTIONS.iter().any(|c| c.2 == u_low);
        if !in_static
            && !in_contraction
            && (u_low.starts_with(&lower_input)
                || u_low.replace('\'', "").starts_with(&lower_alpha))
        {
            prefix_pool.push(RankedEntry {
                text: apply_case_style(&u.word, 3, style),
                score: 16.5 + u.user_boost(now_ts) * 4.5,
                pinned: false,
                corrected: false,
                user_boosted: true,
            });
        }
    }

    prefix_pool.sort_by(|a, b| b.score.total_cmp(&a.score));

    // 5. Gather Typo / Transposition / Adjacent-QWERTY / Missing-Letter fuzzy rescues
    let fuzzy_pool = collect_fuzzy_rescues(
        &lower_input,
        &lower_alpha,
        style,
        dict,
        &user_by_lower,
        now_ts,
    );

    // If input is a known typo / ultra-high-freq transposition (`teh`->`the`, `adn`->`and`,
    // `recieve`->`receive`, `becuase`->`because`) and exact/prefix matches are absent or rare,
    // surface the top fuzzy correction immediately at Candidate 1!
    let mut fuzzy_iter = fuzzy_pool.into_iter().peekable();
    if best_static_prefix_weight < 42000 {
        if let Some(top_fuzzy) = fuzzy_iter.peek() {
            if top_fuzzy.score >= 8.8 {
                let first_fuzzy = fuzzy_iter.next().unwrap();
                push_unique(first_fuzzy, &mut results);
            }
        }
    }

    // Emit top 4 prefix completions, then inject up to 2 high-confidence fuzzy rescues
    // (so `"hel"` surfaces `"health"` and `"deve"` surfaces `"device"` right in the strip!),
    // then fill remaining slots up to `limit`.
    let mut prefix_emitted = 0usize;
    let mut deferred_prefix: Vec<RankedEntry> = Vec::new();
    for item in prefix_pool {
        if prefix_emitted < 4 {
            let before = results.len();
            push_unique(item, &mut results);
            if results.len() > before {
                prefix_emitted += 1;
            }
        } else {
            deferred_prefix.push(item);
        }
    }

    let fuzzy_budget = if prefix_emitted < 3 { limit } else { 2 };
    let mut fuzzy_emitted = 0usize;
    let mut deferred_fuzzy: Vec<RankedEntry> = Vec::new();
    for f_item in fuzzy_iter {
        if fuzzy_emitted < fuzzy_budget {
            let before = results.len();
            push_unique(f_item, &mut results);
            if results.len() > before {
                fuzzy_emitted += 1;
            }
        } else {
            deferred_fuzzy.push(f_item);
        }
    }

    for item in deferred_prefix {
        push_unique(item, &mut results);
    }
    for f_item in deferred_fuzzy {
        push_unique(f_item, &mut results);
    }

    results
}

fn collect_fuzzy_rescues(
    lower_input: &str,
    lower_alpha: &str,
    style: CaseStyle,
    dict: &EnDict,
    user_by_lower: &HashMap<String, &UserWord>,
    now_ts: i64,
) -> Vec<RankedEntry> {
    if lower_input.contains('\'') || lower_alpha.len() < 3 || lower_alpha.len() > 16 {
        return Vec::new();
    }

    let mut best_by_word: HashMap<String, RankedEntry> = HashMap::new();
    let mut record = |disp: &str, case_tag: u8, w_low: &str, base_score: f32| {
        if w_low == lower_alpha {
            return;
        }
        let u_bonus = user_by_lower
            .get(w_low)
            .filter(|u| u.frequency > 0)
            .map_or(0.0, |u| 4.0 + u.user_boost(now_ts) * 3.0);
        let score = base_score + u_bonus;
        let text = apply_case_style(disp, case_tag, style);
        match best_by_word.get(&text) {
            Some(prev) if prev.score >= score => {}
            _ => {
                best_by_word.insert(
                    text.clone(),
                    RankedEntry {
                        text,
                        score,
                        pinned: false,
                        corrected: true,
                        user_boosted: u_bonus > 0.0,
                    },
                );
            }
        }
    };

    // A. Curated high-confidence common misspellings (`teh` -> `the`, `recieve` -> `receive`, `becuase` -> `because`)
    for &(typo, fixed) in COMMON_TYPOS {
        if lower_alpha == typo {
            let (disp, tag, weight) = dict
                .exact(fixed)
                .map(|w| (dict.display(w), w.case_tag, w.weight))
                .unwrap_or((fixed, 0, 52000));
            record(disp, tag, fixed, 10.5 + (weight as f32 / 10000.0));
        } else if typo.len() >= lower_alpha.len()
            && lower_alpha.len() >= 5
            && typo.starts_with(lower_alpha)
            && !fixed.starts_with(lower_alpha)
        {
            let (disp, tag, weight) = dict
                .exact(fixed)
                .map(|w| (dict.display(w), w.case_tag, w.weight))
                .unwrap_or((fixed, 0, 50000));
            record(disp, tag, fixed, 8.6 + (weight as f32 / 12000.0));
        }
    }

    let bytes = lower_alpha.as_bytes();
    let len = bytes.len();
    let mut buf = Vec::with_capacity(len + 1);

    // B. Adjacent character transposition (`teh` -> `the`, `adn` -> `and`, `thier` -> `their`)
    for i in 0..len - 1 {
        if bytes[i] == bytes[i + 1] {
            continue;
        }
        buf.clear();
        buf.extend_from_slice(bytes);
        buf.swap(i, i + 1);
        let Ok(probe) = std::str::from_utf8(&buf) else {
            continue;
        };
        if let Some(w) = dict.exact(probe) {
            if w.weight >= 38000 {
                record(
                    dict.display(w),
                    w.case_tag,
                    dict.lower(w),
                    (w.weight as f32 / 5800.0) + 0.8,
                );
            }
        }
        if len >= 4 {
            for w in dict.prefix_slice(probe) {
                let w_len = w.lower_len as usize;
                if w_len > len && w_len <= len + 4 && w.weight >= 45000 {
                    record(
                        dict.display(w),
                        w.case_tag,
                        dict.lower(w),
                        (w.weight as f32 / 5800.0) - 0.5,
                    );
                }
            }
        }
    }

    // C. Single missing letter insertion at pos 1..=len (`hel` -> `heal` -> `health`, `enviroment` -> `environment`)
    for pos in 1..=len {
        for ch in b'a'..=b'z' {
            buf.clear();
            buf.extend_from_slice(&bytes[..pos]);
            buf.push(ch);
            buf.extend_from_slice(&bytes[pos..]);
            let Ok(probe) = std::str::from_utf8(&buf) else {
                continue;
            };
            if let Some(w) = dict.exact(probe) {
                if w.weight >= 43000 {
                    record(
                        dict.display(w),
                        w.case_tag,
                        dict.lower(w),
                        (w.weight as f32 / 5800.0) - 0.35,
                    );
                }
            }
            if pos < len {
                for w in dict.prefix_slice(probe) {
                    let w_len = w.lower_len as usize;
                    if w_len > probe.len() && w_len <= len + 3 && w.weight >= 47500 {
                        record(
                            dict.display(w),
                            w.case_tag,
                            dict.lower(w),
                            (w.weight as f32 / 5800.0) - 0.65,
                        );
                    }
                }
            }
        }
    }

    // D. Single QWERTY-adjacent substitution at pos 1..len (`deve` -> `devi` -> `device`)
    for pos in 1..len {
        for &nbr in qwerty_neighbors(bytes[pos]) {
            buf.clear();
            buf.extend_from_slice(bytes);
            buf[pos] = nbr;
            let Ok(probe) = std::str::from_utf8(&buf) else {
                continue;
            };
            if let Some(w) = dict.exact(probe) {
                if w.weight >= 43500 {
                    record(
                        dict.display(w),
                        w.case_tag,
                        dict.lower(w),
                        (w.weight as f32 / 5800.0) - 0.45,
                    );
                }
            }
            if len >= 4 {
                for w in dict.prefix_slice(probe) {
                    let w_len = w.lower_len as usize;
                    if w_len > len && w_len <= len + 3 && w.weight >= 47000 {
                        record(
                            dict.display(w),
                            w.case_tag,
                            dict.lower(w),
                            (w.weight as f32 / 5800.0) - 0.70,
                        );
                    }
                }
            }
        }
    }

    // E. Single accidental extra letter deletion at pos 1..len (`helllo` -> `hello`, `thhe` -> `the`)
    if len >= 4 {
        for pos in 1..len {
            buf.clear();
            buf.extend_from_slice(&bytes[..pos]);
            buf.extend_from_slice(&bytes[pos + 1..]);
            let Ok(probe) = std::str::from_utf8(&buf) else {
                continue;
            };
            if let Some(w) = dict.exact(probe) {
                if w.weight >= 43000 {
                    record(
                        dict.display(w),
                        w.case_tag,
                        dict.lower(w),
                        (w.weight as f32 / 5800.0) - 0.30,
                    );
                }
            }
        }
    }

    let mut out: Vec<RankedEntry> = best_by_word.into_values().collect();
    out.sort_by(|a, b| b.score.total_cmp(&a.score));
    out.truncate(6);
    out
}
