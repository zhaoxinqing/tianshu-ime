#!/usr/bin/env python3
"""Import and normalize gaboolic/rime-frost (GPL-3.0) into shared-assets/dict_src TSVs.

Preserves:
- 100% character coverage for Tongyong Guifan Hanzi (8,105) + GB2312 (6,763)
- 100% syllable coverage across all 413 Mandarin syllables
- 100% bigram endpoint integrity for shared-assets/dict_src/bigrams.tsv
- Authentic 740M-corpus relative character & word frequencies from rime-frost
"""

import argparse
from pathlib import Path
import unicodedata


def norm_syllable(raw: str) -> str:
    value = "".join(
        c
        for c in unicodedata.normalize("NFD", raw.strip().lower())
        if not unicodedata.combining(c) or c == "\u0308"
    )
    value = unicodedata.normalize("NFC", value).replace("v", "ü")
    if value.startswith(("jü", "qü", "xü", "yü")):
        value = value.replace("ü", "u")
    return {"nue": "nüe", "lue": "lüe"}.get(value, value)


def iter_rime_dict(path: Path):
    in_header = False
    for line in path.read_text(encoding="utf-8").splitlines():
        if line == "---":
            in_header = True
            continue
        if line == "...":
            in_header = False
            continue
        if in_header or not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        word = parts[0].strip()
        code = parts[1].strip()
        weight = 0
        if len(parts) >= 3 and parts[2].strip().isdigit():
            weight = int(parts[2].strip())
        if word and code:
            yield word, code, weight


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rime_frost_dir", type=Path, help="Path to cloned gaboolic/rime-frost root")
    parser.add_argument("--max-words", type=int, default=280_000, help="Max multi-char word entries")
    args = parser.parse_args()

    cn_dicts = args.rime_frost_dir / "cn_dicts"
    if not cn_dicts.is_dir():
        raise SystemExit(f"cn_dicts directory not found under {args.rime_frost_dir}")

    repo_root = Path(__file__).resolve().parents[1]
    dict_src = repo_root / "shared-assets/dict_src"
    inventory = set((repo_root / "shared-assets/schemes/mandarin-syllables.txt").read_text(encoding="utf-8").split())

    # 1. Load existing fallback chars so GB2312 / TGH / 413-syllable coverage stays 100% complete
    fallback_chars: dict[tuple[str, str], int] = {}
    for line in (dict_src / "chars.tsv").read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        ch, py, freq = line.split("\t")
        # Keep supplemental solo readings through refreshes. The dictionary
        # builder validates each ID against the engine inventory.
        if len(ch) == 1:
            fallback_chars[(ch, py)] = int(freq)

    # 2. Load bigram endpoints so every bigram predecessor/successor remains valid
    bigram_chars: set[tuple[str, str]] = set()
    bigram_words: set[tuple[str, str]] = set()
    for line in (dict_src / "bigrams.tsv").read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        w1, p1, w2, p2, _ = line.split("\t")
        for w, p in ((w1, p1), (w2, p2)):
            syls = p.split()
            if len(syls) == 1:
                bigram_chars.add((w, p))
            else:
                bigram_words.add((w, p))

    # 3. Build modern character table from rime-frost 8105 + 41448 + GB2312/TGH fallback
    chars: dict[tuple[str, str], int] = {}
    for fn, floor_w in (("8105.dict.yaml", 2), ("41448.dict.yaml", 1)):
        p = cn_dicts / fn
        if not p.is_file():
            continue
        for word, code, weight in iter_rime_dict(p):
            if len(word) != 1 or " " in code:
                continue
            syl = norm_syllable(code)
            if syl not in inventory:
                continue
            eff = max(weight, floor_w)
            key = (word, syl)
            chars[key] = max(eff, chars.get(key, 0))

    # Ensure 100% coverage of previous chars.tsv & bigram single-char endpoints (at minimal weight 1 if absent)
    for key in fallback_chars:
        if key not in chars:
            chars[key] = 1
    for key in bigram_chars:
        if key not in chars:
            chars[key] = 2

    # Boost colloquial particle `嗯 (en)` since rime-frost uses `ng` which is outside 413-syllable Mandarin table
    chars[("嗯", "en")] = max(chars.get(("嗯", "en"), 0), 18_000)

    # 4. Build modern multi-char phrase table from rime-frost base + ext + others + positive-weight tencent
    words: dict[tuple[str, str], int] = {}

    def ingest_words(filename: str, default_zero_weight: int, min_keep_weight: int, max_len: int = 8) -> None:
        path = cn_dicts / filename
        if not path.is_file():
            return
        for word, code, weight in iter_rime_dict(path):
            raw_syls = code.split()
            if not (2 <= len(raw_syls) <= max_len) or len(word) != len(raw_syls):
                continue
            syls = tuple(norm_syllable(s) for s in raw_syls)
            if not all(s in inventory for s in syls):
                continue
            eff = weight if weight > 0 else default_zero_weight
            if eff < min_keep_weight:
                continue
            key = (word, " ".join(syls))
            words[key] = max(eff, words.get(key, 0))

    # Core 740M-corpus vocabulary
    ingest_words("base.dict.yaml", default_zero_weight=8, min_keep_weight=3, max_len=8)
    # Extended modern phrases (keep meaningful >= 8 weight entries so tail noise stays low)
    ingest_words("ext.dict.yaml", default_zero_weight=0, min_keep_weight=8, max_len=8)
    # Colloquialisms, reduplications, chat expressions & common verse
    ingest_words("others.dict.yaml", default_zero_weight=45, min_keep_weight=15, max_len=8)
    # Positive-weight Tencent modern neologisms + short 2~4 char everyday proper nouns/terms
    ingest_words("tencent.dict.yaml", default_zero_weight=0, min_keep_weight=1, max_len=6)
    # Common pronunciation habit compatibility (e.g. 角色 jiao se, 模样 mo yang) at gentle fallback weight
    ingest_words("corrections.dict.yaml", default_zero_weight=35, min_keep_weight=35, max_len=6)

    # 5. Apply project seed.tsv & modern_daily.tsv overlays (calibrated to rime-frost's 240M scale)
    must_keep: set[tuple[str, str]] = set(bigram_words)
    for overlay_name, div, max_l in (("seed.tsv", 1, 12), ("modern_daily.tsv", 8, 8)):
        overlay_path = dict_src / overlay_name
        if not overlay_path.is_file():
            continue
        for line in overlay_path.read_text(encoding="utf-8").splitlines():
            if not line or line.startswith("#"):
                continue
            word, py, freq_str = line.split("\t")
            syls = tuple(norm_syllable(s) for s in py.split())
            if not (2 <= len(syls) <= max_l) or not all(s in inventory for s in syls):
                continue
            key = (word, " ".join(syls))
            calibrated = max(80, int(freq_str) // div)
            words[key] = max(calibrated, words.get(key, 0))
            must_keep.add(key)

    # Ensure all bigram word endpoints exist
    for key in bigram_words:
        if key not in words:
            words[key] = 50

    # Trim to top `max_words` by weight while keeping all `must_keep` entries
    ranked = sorted(words.items(), key=lambda kv: (-kv[1], len(kv[0][0]), kv[0][0], kv[0][1]))
    selected: dict[tuple[str, str], int] = {}
    for key in must_keep:
        selected[key] = words[key]
    for key, w in ranked:
        if len(selected) >= args.max_words:
            break
        if key not in selected:
            selected[key] = w

    # Write deterministic sorted TSVs
    chars_out = "".join(f"{w}\t{p}\t{c}\n" for (w, p), c in sorted(chars.items()))
    words_out = "".join(f"{w}\t{p}\t{c}\n" for (w, p), c in sorted(selected.items()))
    (dict_src / "chars.tsv").write_text(chars_out, encoding="utf-8")
    (dict_src / "words.tsv").write_text(words_out, encoding="utf-8")
    print(f"Wrote chars.tsv ({len(chars):,} entries) and words.tsv ({len(selected):,} entries)")


if __name__ == "__main__":
    main()
