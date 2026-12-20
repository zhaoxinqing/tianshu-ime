# Offline starter corpus

The checked-in TSVs build without external data or network access once Cargo dependencies are cached. `chars.tsv` includes the union of the 8,105 Tongyong Guifan Hanzi and 6,763 GB2312 Hanzi, plus rare characters from the pronunciation source. Additional character readings, including syllabic nasals, are audited separately below. The `en` spelling for `嗯` is a local compatibility entry. `words.tsv` takes the 120,000 highest-frequency compatible terms from the join of phrase-pinyin-data and jieba, plus local entries from `seed.tsv`. `bigrams.tsv` contains project-authored relative transition counts.

Run from the repository root.

```sh
cargo run --locked -p dict-builder -- \
  --chars shared-assets/dict_src/chars.tsv \
  --words shared-assets/dict_src/words.tsv \
  --bigrams shared-assets/dict_src/bigrams.tsv \
  --coverage shared-assets/dict_src/coverage.tsv \
  --output shared-assets/dicts/sys_dict.bin
```

To regenerate TSVs, pass the four original data files to `scripts/prepare_starter_corpus.py` in the table order. Upstream notices are included here.

| Source | Revision | File |
| --- | --- | --- |
| [gaboolic/rime-frost](https://github.com/gaboolic/rime-frost) | `2475577b85148c012a50305d2bd040179dccb283` | `cn_dicts/*.dict.yaml` (GPL-3.0) |
| [mozillazg/pinyin-data](https://github.com/mozillazg/pinyin-data) | `056e333e26926c3f532519264ec32a6c71aafed2` | `pinyin.txt` |
| [mozillazg/phrase-pinyin-data](https://github.com/mozillazg/phrase-pinyin-data) | `99b9fa87503f6598c94dd7c083c170b71675410b` | `large_pinyin.txt` |
| [fxsjy/jieba](https://github.com/fxsjy/jieba) | `67fa2e36e72f69d9134b8a1037b83fbb070b9775` | `jieba/dict.txt` |
| [Unicode Unihan](https://www.unicode.org/Public/17.0.0/ucd/Unihan.zip) | 17.0.0 | `Unihan.zip`, `kTGH` property |
| [Peter Norvig `count_1w.txt`](https://norvig.com/ngrams/) + [`dwyl/english-words`](https://github.com/dwyl/english-words) | MIT / Unlicense | `shared-assets/dicts/en_dict.bin` (40k offline English lexicon, see `LICENSE-english-lexicon`) |

## Offline typing model

The bundled `typing.bin` table adjusts transitions across word boundaries using character pairs and triples. It stores signed Q10 log-lifts with full keys in a read-only hash table. The source is the [LCCC-base training split](https://huggingface.co/datasets/silver/lccc/resolve/5bd582fa28cd7143f2f9c852e08e23089d677c44/lccc_base_train.jsonl.gz) under the [MIT license](LICENSE-lccc). Only runs of Han characters within one message count. The generator periodically discards singleton triples and keeps counts of at least 100. The validation and test splits are reserved for evaluation.

To regenerate from the repository root, run `python3 -B scripts/build_typing_lm.py lccc_base_train.jsonl.gz` with Python 3.11 or newer. The generator verifies the compressed file digest before reading it.

## Single-character coverage

Use the pinned [Unihan 17.0 archive](https://www.unicode.org/Public/17.0.0/ucd/Unihan.zip) and [pinyin-data 0.16.2](https://github.com/mozillazg/pinyin-data/blob/5294a278fbb187bd8fe966b7e83151e0416f22b3/pinyin.txt) for this step. The script verifies their SHA-256 digests. The Unicode and MIT notices are distributed with the dictionary. Run after a Rime refresh and before building the binary. Use `--write` in place of `--check` to add missing pairs at weight 1 and rebuild `standard_readings.tsv`. Keep prior weights and unmatched historical readings for review. Audit columns give the character, normalized syllable, TGH ordinal (0 outside the list), prior count (0 if absent), and matching sources. Erhua suffix -r is excluded from solo input.

```sh
python3 -B scripts/supplement_readings.py Unihan.zip pinyin.txt --audit /tmp/readings.tsv --check
python3 -B scripts/character_codes.py > /tmp/codes.tsv
AUDIT_CODES=/tmp/codes.tsv AUDIT_OUTPUT=/tmp/results.tsv cargo test --release --locked -p migala-core --lib all_character_codes -- --ignored --nocapture
AUDIT_CODES=/tmp/codes.tsv cargo test --release --locked -p migala-core --lib all_character_prefixes -- --ignored --nocapture
```

Unihan kTGH ordinals 1–3500, 3501–6500 and 6501–8105 define the grades. Only kTGHZ2013 pairs earn grade bonuses. The union also includes kMandarin, kHanyuPinlu, kHanyuPinyin, kXHC1983 and pinyin-data readings. These sources overlap. Spellings are tone-free and normalize v to ü, j/q/x/y + ü to u, and nue/lue to nüe/lüe. Double-pinyin uses the existing mu, en, eng, hen, heng keys for m, n, ng, hm, hng respectively. Their stored readings retain the original forms. All ten supplemental syllables work in continuous input. For exact aliases on 26-key double-pinyin see [the keyboard guide](../../docs/qwerty-shuangpin.md). The prefix audit appends wo to each code and checks every first character, then selects new syllables and aliases in initial, medial and final positions with engine locks.

The audit expands 16 modes from the layout files, including aliases. Pass `--gestures` to the code generator to also test mixed group taps and exact key slides. It checks full-code consumption, unlocked text reachability, exact locked readings and commits. Columns give mode, code, optional reading lock, validity, full list length, available readings and one-based index:text:reading triples for uncorrected full-span characters. A character sharing a code across multiple readings has a single unlocked slot.

## Transition scores and evaluation

With `--bigrams`, the builder preserves the authored pairs and interpolates their conditional weights with a 0.13 floor. It fills up to 70,000 pairs from existing three- to eight-character phrases. Each inferred split requires matching text and pronunciation on both sides. Prefer multi-character parts and rank by phrase and part frequencies, with at most 24 derived continuations per prefix. These are weaker decoding hints (0.08–0.12), not observed usage counts or standalone next-word suggestions. The unknown transition is exp(-2.6). Neither training nor ranking consumes the evaluation data.

Run `cargo run --release --locked -p migala-core --example accuracy` for the 5,000-word cold-start panel (T9 and Xiaohe, exact text and span, no user learning or LM). See `crates/accuracy-bench/data/README.md` for attribution. The real model test is separate: set `MIGALA_RERANKER_ZIP` to the verified v1.2.8 model and run `cargo test --release --locked -p migala-core --test neural_lm_e2e -- --ignored --nocapture`. The model validation workflow checks the pinned archive before testing.

## Binary format

All integers are little-endian. The 64-byte header has magic `MGLDICT\0` at offset 0, version at 8, entry and bigram counts at 12 and 16, four `(offset, byte length)` pairs for the entry index, syllable pool, word pool, and bigrams from offset 20, CRC32 at 52, syllable inventory CRC32 at 56, and reserved zero at 60. All fields after magic are `u32`. The CRC32 covers the entire file with its own slot zeroed.

Each 14-byte index record contains a `u32` syllable-pool byte offset, `u8` syllable count, `u8` reserved flags, `u16` unigram weight, `u32` word-pool byte offset, and `u16` UTF-8 byte length. Records sort by lexicographic `u16` syllable ID sequence, descending weight and ascending UTF-8 text. The first 413 IDs index the sorted original inventory. Dictionaries with additional readings append biang, cei, fiao, hm, hng, len, m, n, ng, wong in that order and include their newline-terminated spellings in the inventory CRC32. The reader accepts both inventories. Bigram records are `(u32 from, u32 to, u16 weight)` sorted by the pair of entry indices. Weights encode `65535 - round(-ln(p) * 1024)` with saturation. Unigram probabilities use the input total. Bigram probabilities use each predecessor's outgoing total.

Keep dictionary files in private storage. Replace files with atomic rename so existing read-only mappings continue to refer to stable inodes.
