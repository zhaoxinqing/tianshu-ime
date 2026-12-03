#!/usr/bin/env python3
"""Build compact front-coded offline English lexicon (`shared-assets/dicts/en_dict.bin`).

Binary format (`MGLENDC\\x01`):
- Header (12 bytes):
  - 0..8:  `b"MGLENDC\\x01"`
  - 8..12: `u32` little-endian entry count
- Entries sorted strictly by `lower` ASCII bytes:
  - `shared_len: u8` — shared prefix bytes with previous `lower`
  - `suffix_len: u8` — remaining bytes of `lower`
  - `weight: u16` LE — quantized frequency weight (`1..=65535`, higher = more frequent)
  - `case_tag: u8`:
      0 = lowercase (`display == lower`)
      1 = Titlecase (`display == lower[0].upper() + lower[1:]`)
      2 = ALL-CAPS (`display == lower.upper()`)
      3 = Mixed/custom (`display_len: u8` + `display` UTF-8 bytes)
  - `suffix_bytes: [u8; suffix_len]`
  - optional `display_len: u8` + `display_bytes` when `case_tag == 3`
"""

from __future__ import annotations

import argparse
import math
import struct
from pathlib import Path

MAGIC = b"MGLENDC\x01"

ALLOWED_LEN_1 = {"a": "a", "i": "I"}

ALLOWED_LEN_2 = {
    "am": "am",
    "an": "an",
    "as": "as",
    "at": "at",
    "be": "be",
    "by": "by",
    "do": "do",
    "go": "go",
    "he": "he",
    "hi": "hi",
    "if": "if",
    "in": "in",
    "is": "is",
    "it": "it",
    "me": "me",
    "my": "my",
    "no": "no",
    "of": "of",
    "oh": "oh",
    "ok": "OK",
    "on": "on",
    "or": "or",
    "so": "so",
    "to": "to",
    "up": "up",
    "us": "us",
    "we": "we",
    "ai": "AI",
    "ui": "UI",
    "ux": "UX",
    "id": "ID",
    "ip": "IP",
    "os": "OS",
    "pr": "PR",
    "qa": "QA",
    "hr": "HR",
    "pm": "PM",
    "vs": "VS",
    "tv": "TV",
    "pc": "PC",
    "uk": "UK",
}

# Un-apostrophized contraction keys & web-crawl misspellings/HTML noise excluded from base words
# (contractions are served by the engine's dedicated contraction table with proper apostrophes).
EXCLUDED_WORDS = {
    "dont",
    "cant",
    "wont",
    "didnt",
    "isnt",
    "doesnt",
    "hasnt",
    "havent",
    "hadnt",
    "wasnt",
    "werent",
    "arent",
    "wouldnt",
    "couldnt",
    "shouldnt",
    "mustnt",
    "neednt",
    "aint",
    "im",
    "ive",
    "youre",
    "youve",
    "youd",
    "youll",
    "theyre",
    "theyve",
    "theyd",
    "theyll",
    "weve",
    "hes",
    "shes",
    "itll",
    "itd",
    "thats",
    "thatll",
    "thatd",
    "whats",
    "whatre",
    "whatll",
    "whos",
    "whove",
    "wholl",
    "wheres",
    "heres",
    "theres",
    "hows",
    "whens",
    "whys",
    "lets",
    "yall",
    "oclock",
    # Common typos / web crawl artifacts that must NOT mask fuzzy correction
    "teh",
    "adn",
    "recieve",
    "recieved",
    "recieving",
    "becuase",
    "seperate",
    "definately",
    "occured",
    "untill",
    "wierd",
    "enviroment",
    "goverment",
    "accomodate",
    "acheive",
    "adress",
    "calender",
    "collegue",
    "comming",
    "grammer",
    "independant",
    "knowlege",
    "liason",
    "maintenence",
    "neccessary",
    "noticable",
    "occassion",
    "priviledge",
    "recomend",
    "refered",
    "succesful",
    "tommorow",
    "tomorow",
    "tounge",
    "truely",
    "writting",
    "nbsp",
    "href",
    "tbody",
    "thead",
    "nowrap",
    "valign",
    "colspan",
    "rowspan",
    "cellpadding",
    "cellspacing",
    "onclick",
    "eth",
}

# Canonical casing & frequency boosts for modern tech, office, days/months, and everyday chat words
CURATED_CANONICAL: dict[str, tuple[str, float]] = {
    "i": ("I", 3_500_000_000.0),
    "hello": ("hello", 450_000_000.0),
    "help": ("help", 420_000_000.0),
    "held": ("held", 190_000_000.0),
    "helpful": ("helpful", 95_000_000.0),
    "health": ("health", 380_000_000.0),
    "thanks": ("thanks", 380_000_000.0),
    "thank": ("thank", 340_000_000.0),
    "please": ("please", 420_000_000.0),
    "sorry": ("sorry", 260_000_000.0),
    "awesome": ("awesome", 90_000_000.0),
    "tomorrow": ("tomorrow", 160_000_000.0),
    "tonight": ("tonight", 140_000_000.0),
    "morning": ("morning", 220_000_000.0),
    "afternoon": ("afternoon", 110_000_000.0),
    "evening": ("evening", 120_000_000.0),
    "because": ("because", 950_000_000.0),
    "receive": ("receive", 180_000_000.0),
    "develop": ("develop", 190_000_000.0),
    "developer": ("developer", 165_000_000.0),
    "development": ("development", 360_000_000.0),
    "developers": ("developers", 95_000_000.0),
    "device": ("device", 180_000_000.0),
    "apple": ("apple", 220_000_000.0),
    "application": ("application", 260_000_000.0),
    "apply": ("apply", 210_000_000.0),
    "app": ("app", 240_000_000.0),
    "apps": ("apps", 110_000_000.0),
    # Modern tech / platforms / tools
    "wifi": ("WiFi", 120_000_000.0),
    "iphone": ("iPhone", 180_000_000.0),
    "ipad": ("iPad", 110_000_000.0),
    "ios": ("iOS", 140_000_000.0),
    "macos": ("macOS", 80_000_000.0),
    "airpods": ("AirPods", 55_000_000.0),
    "android": ("Android", 180_000_000.0),
    "windows": ("Windows", 220_000_000.0),
    "linux": ("Linux", 140_000_000.0),
    "github": ("GitHub", 130_000_000.0),
    "gitlab": ("GitLab", 40_000_000.0),
    "git": ("Git", 95_000_000.0),
    "docker": ("Docker", 75_000_000.0),
    "kubernetes": ("Kubernetes", 55_000_000.0),
    "python": ("Python", 130_000_000.0),
    "rust": ("Rust", 70_000_000.0),
    "kotlin": ("Kotlin", 65_000_000.0),
    "swift": ("Swift", 70_000_000.0),
    "java": ("Java", 120_000_000.0),
    "javascript": ("JavaScript", 125_000_000.0),
    "typescript": ("TypeScript", 85_000_000.0),
    "golang": ("Golang", 45_000_000.0),
    "chatgpt": ("ChatGPT", 120_000_000.0),
    "openai": ("OpenAI", 75_000_000.0),
    "claude": ("Claude", 65_000_000.0),
    "gemini": ("Gemini", 60_000_000.0),
    "youtube": ("YouTube", 160_000_000.0),
    "wechat": ("WeChat", 90_000_000.0),
    "google": ("Google", 350_000_000.0),
    "microsoft": ("Microsoft", 200_000_000.0),
    "amazon": ("Amazon", 190_000_000.0),
    "api": ("API", 130_000_000.0),
    "sdk": ("SDK", 85_000_000.0),
    "apk": ("APK", 70_000_000.0),
    "json": ("JSON", 95_000_000.0),
    "yaml": ("YAML", 55_000_000.0),
    "html": ("HTML", 140_000_000.0),
    "http": ("HTTP", 130_000_000.0),
    "https": ("HTTPS", 135_000_000.0),
    "sql": ("SQL", 95_000_000.0),
    "url": ("URL", 110_000_000.0),
    "pdf": ("PDF", 160_000_000.0),
    "ppt": ("PPT", 85_000_000.0),
    "cpu": ("CPU", 95_000_000.0),
    "gpu": ("GPU", 95_000_000.0),
    "ssd": ("SSD", 70_000_000.0),
    "usb": ("USB", 105_000_000.0),
    "llm": ("LLM", 75_000_000.0),
    "gpt": ("GPT", 85_000_000.0),
    "emoji": ("emoji", 65_000_000.0),
    "podcast": ("podcast", 70_000_000.0),
    "workflow": ("workflow", 75_000_000.0),
    "frontend": ("frontend", 65_000_000.0),
    "backend": ("backend", 70_000_000.0),
    "fullstack": ("fullstack", 35_000_000.0),
    "devops": ("DevOps", 45_000_000.0),
    "codebase": ("codebase", 45_000_000.0),
    "worktree": ("worktree", 25_000_000.0),
    "refactor": ("refactor", 45_000_000.0),
    "debugging": ("debugging", 55_000_000.0),
    "deployment": ("deployment", 75_000_000.0),
    "repository": ("repository", 80_000_000.0),
    "screenshot": ("screenshot", 70_000_000.0),
    "offline": ("offline", 85_000_000.0),
    "online": ("online", 350_000_000.0),
    "login": ("login", 140_000_000.0),
    "logout": ("logout", 65_000_000.0),
    "signup": ("signup", 55_000_000.0),
    "username": ("username", 95_000_000.0),
    "password": ("password", 150_000_000.0),
    # Days & Months
    "monday": ("Monday", 140_000_000.0),
    "tuesday": ("Tuesday", 130_000_000.0),
    "wednesday": ("Wednesday", 130_000_000.0),
    "thursday": ("Thursday", 130_000_000.0),
    "friday": ("Friday", 160_000_000.0),
    "saturday": ("Saturday", 150_000_000.0),
    "sunday": ("Sunday", 155_000_000.0),
    "january": ("January", 180_000_000.0),
    "february": ("February", 165_000_000.0),
    "march": ("March", 210_000_000.0),
    "april": ("April", 195_000_000.0),
    "june": ("June", 215_000_000.0),
    "july": ("July", 210_000_000.0),
    "august": ("August", 195_000_000.0),
    "september": ("September", 190_000_000.0),
    "october": ("October", 190_000_000.0),
    "november": ("November", 185_000_000.0),
    "december": ("December", 190_000_000.0),
    "english": ("English", 260_000_000.0),
    "chinese": ("Chinese", 185_000_000.0),
}


def load_word_set(path: Path) -> set[str]:
    out: set[str] = set()
    if not path.is_file():
        return out
    for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        w = line.strip().lower()
        if w and w.isascii() and w.isalpha():
            out.add(w)
    return out


def classify_case(lower: str, display: str) -> int:
    if display == lower:
        return 0
    if len(display) == len(lower) and display == lower[0].upper() + lower[1:]:
        return 1
    if len(display) == len(lower) and display == lower.upper():
        return 2
    return 3


def build_lexicon(
    freq_file: Path,
    alpha_file: Path,
    spell_file: Path | None,
    web2_file: Path,
    proper_file: Path,
    target_count: int,
) -> list[tuple[str, str, int]]:
    alpha = load_word_set(alpha_file)
    spell = load_word_set(spell_file) if spell_file else set()
    web2 = load_word_set(web2_file)
    proper_raw: dict[str, str] = {}
    if proper_file.is_file():
        for line in proper_file.read_text(encoding="utf-8", errors="ignore").splitlines():
            p = line.strip()
            if p and p.isascii() and p.isalpha() and len(p) >= 3:
                proper_raw[p.lower()] = p[0].upper() + p[1:].lower()

    valid_3 = (spell & web2) if spell else web2
    valid_general = alpha | web2 | spell | set(proper_raw.keys())

    candidates: dict[str, tuple[str, float]] = {}

    # Seed 1-char & 2-char curated entries
    for low, disp in ALLOWED_LEN_1.items():
        candidates[low] = (disp, 9_000_000_000.0 if low == "a" else 3_500_000_000.0)
    for low, disp in ALLOWED_LEN_2.items():
        candidates[low] = (disp, 80_000_000.0)

    # Stream frequency-ranked words from Norvig `count_1w.txt`
    for line in freq_file.read_text(encoding="utf-8").splitlines():
        parts = line.strip().split("\t")
        if len(parts) != 2:
            continue
        w, count_str = parts[0].strip().lower(), parts[1].strip()
        if not w or not w.isascii() or not w.isalpha() or len(w) > 22:
            continue
        if w in EXCLUDED_WORDS:
            continue
        count = float(count_str)
        if len(w) == 1:
            if w in ALLOWED_LEN_1:
                candidates[w] = (ALLOWED_LEN_1[w], max(count, candidates[w][1]))
            continue
        if len(w) == 2:
            if w in ALLOWED_LEN_2:
                candidates[w] = (ALLOWED_LEN_2[w], max(count, candidates[w][1]))
            continue
        if len(w) == 3:
            if w not in valid_3 and w not in CURATED_CANONICAL:
                continue
            # Require decent frequency for 3-letter words to avoid obscure 3-letter abbreviations
            if count < 2_500_000 and w not in CURATED_CANONICAL:
                continue
        else:
            if w not in valid_general and w not in CURATED_CANONICAL:
                continue
            # Reject consonant-only acronym noise >= 4 chars unless curated
            if w not in CURATED_CANONICAL and not any(v in w for v in "aeiouy"):
                continue

        if w in CURATED_CANONICAL:
            disp, boost_cnt = CURATED_CANONICAL[w]
            candidates[w] = (disp, max(count, boost_cnt))
        elif w in proper_raw and w not in web2 and w not in spell:
            candidates[w] = (proper_raw[w], count)
        else:
            candidates[w] = (w, count)

        if len(candidates) >= target_count:
            break

    # Ensure every curated canonical word is present even if beyond `target_count` cutoff
    for low, (disp, boost_cnt) in CURATED_CANONICAL.items():
        if low in EXCLUDED_WORDS:
            continue
        prev = candidates.get(low)
        if prev is None:
            candidates[low] = (disp, boost_cnt)
        else:
            candidates[low] = (disp, max(prev[1], boost_cnt))

    total = sum(cnt for _, cnt in candidates.values())
    entries: list[tuple[str, str, int]] = []
    for low, (disp, cnt) in candidates.items():
        prob = max(cnt / total, 1e-12)
        # Map log10(prob) in [-12.0, -1.0] -> [1, 65535]
        w_quant = int(round((math.log10(prob) + 12.0) * 5800.0))
        w_quant = max(1, min(65535, w_quant))
        entries.append((low, disp, w_quant))

    entries.sort(key=lambda item: item[0])
    return entries


def encode_binary(entries: list[tuple[str, str, int]]) -> bytes:
    buf = bytearray()
    buf.extend(MAGIC)
    buf.extend(struct.pack("<I", len(entries)))
    prev = b""
    for low, disp, weight in entries:
        low_b = low.encode("ascii")
        shared = 0
        max_shared = min(len(prev), len(low_b), 255)
        while shared < max_shared and prev[shared] == low_b[shared]:
            shared += 1
        suffix = low_b[shared:]
        if len(suffix) > 255:
            raise ValueError(f"Word too long: {low}")
        tag = classify_case(low, disp)
        buf.extend(struct.pack("<BBHB", shared, len(suffix), weight, tag))
        buf.extend(suffix)
        if tag == 3:
            disp_b = disp.encode("utf-8")
            buf.append(len(disp_b))
            buf.extend(disp_b)
        prev = low_b
    return bytes(buf)


def main() -> None:
    parser = argparse.ArgumentParser(description="Build compact offline English lexicon.")
    parser.add_argument("--freq", type=Path, required=True, help="Path to Norvig count_1w.txt")
    parser.add_argument("--alpha", type=Path, required=True, help="Path to words_alpha.txt")
    parser.add_argument("--spell", type=Path, default=None, help="Optional path to spellcheck en.txt")
    parser.add_argument("--web2", type=Path, default=Path("/usr/share/dict/web2"))
    parser.add_argument("--proper", type=Path, default=Path("/usr/share/dict/propernames"))
    parser.add_argument("--target", type=int, default=40000)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    entries = build_lexicon(args.freq, args.alpha, args.spell, args.web2, args.proper, args.target)
    blob = encode_binary(entries)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(blob)
    print(f"Wrote {len(entries)} English words to {args.output} ({len(blob):,} bytes, {len(blob)/1024:.1f} KiB)")


if __name__ == "__main__":
    main()
