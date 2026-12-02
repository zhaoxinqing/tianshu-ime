use std::{collections::HashMap, sync::LazyLock};

use crate::full_pinyin::spelling_to_t9;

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

/// Prefix completion candidates for standalone English words in 26-key mode (e.g. `iph` -> `iPhone`).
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
