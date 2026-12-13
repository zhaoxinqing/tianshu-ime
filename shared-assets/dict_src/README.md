# Offline starter corpus

The checked-in TSVs build without external data or network access once Cargo dependencies are cached. `chars.tsv` includes the union of the 8,105 Tongyong Guifan Hanzi and 6,763 GB2312 Hanzi, plus rare characters from the pronunciation source. Syllabic nasal interjections outside the scheme inventory are excluded. The `en` spelling for `嗯` is a local compatibility entry. `words.tsv` takes the 120,000 highest-frequency compatible terms from the join of phrase-pinyin-data and jieba, plus local entries from `seed.tsv`. `bigrams.tsv` contains project-authored relative transition counts.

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

## Transition scores and evaluation

With `--bigrams`, the builder preserves the authored pairs and interpolates their conditional weights with a 0.13 floor. It fills up to 70,000 pairs from existing three- to eight-character phrases. Each inferred split requires matching text and pronunciation on both sides. Prefer multi-character parts and rank by phrase and part frequencies, with at most 24 derived continuations per prefix. These are weaker decoding hints (0.08–0.12), not observed usage counts or standalone next-word suggestions. The unknown transition is exp(-2.6). Neither training nor ranking consumes the evaluation data.

Run `cargo run --release --locked -p migala-core --example accuracy` for the 5,000-word cold-start panel (T9 and Xiaohe, exact text and span, no user learning or LM). See `crates/accuracy-bench/data/README.md` for attribution. The real model test is separate: set `MIGALA_RERANKER_ZIP` to the verified v1.2.8 model and run `cargo test --release --locked -p migala-core --test neural_lm_e2e -- --ignored --nocapture`. The model validation workflow checks the pinned archive before testing.

## First-stroke index

Expanded T9 Shuangpin candidates can be narrowed by one first stroke for each character, from left to right. The picker uses the candidate text. Matching complete candidates appear in engine order, followed by complete candidates with unknown strokes and then segmented input entries. Known mismatches are hidden. The original candidate index is kept for selection.

The source is [Rime Stroke v2.0](https://github.com/rime/rime-stroke/blob/1e8fff9b9494ddec23b0cbc526bcfd8171a6fd48/stroke.dict.yaml), revision `1e8fff9b9494ddec23b0cbc526bcfd8171a6fd48`. See `AUTHORS-rime-stroke` and `LICENSE-rime-stroke` for upstream attribution and license. `first_strokes.bin` is a derivative containing only the first-stroke classes of each Unicode character. All variants contribute to the mask. The runtime embeds the checked-in file and requires no download.

```sh
stroke_src=$(mktemp)
curl -fL https://raw.githubusercontent.com/rime/rime-stroke/1e8fff9b9494ddec23b0cbc526bcfd8171a6fd48/stroke.dict.yaml -o "$stroke_src"
python3 scripts/build_first_stroke_index.py --check "$stroke_src" shared-assets/dicts/first_strokes.bin
```

Omit `--check` to regenerate. The sorted little-endian `u32` records store `(codepoint << 5) | mask`, with the low bits corresponding to 横、竖、撇、点（含捺）、折. A missing codepoint yields zero.

## Binary format

All integers are little-endian. The 64-byte header has magic `MGLDICT\0` at offset 0, version at 8, entry and bigram counts at 12 and 16, four `(offset, byte length)` pairs for the entry index, syllable pool, word pool, and bigrams from offset 20, CRC32 at 52, syllable inventory CRC32 at 56, and reserved zero at 60. All fields after magic are `u32`. The CRC32 covers the entire file with its own slot zeroed.

Each 14-byte index record contains a `u32` syllable-pool byte offset, `u8` syllable count, `u8` reserved flags, `u16` unigram weight, `u32` word-pool byte offset, and `u16` UTF-8 byte length. Records sort by lexicographic `u16` syllable ID sequence, descending weight and ascending UTF-8 text. The syllable IDs index the sorted inventory. Bigram records are `(u32 from, u32 to, u16 weight)` sorted by the pair of entry indices. Weights encode `65535 - round(-ln(p) * 1024)` with saturation. Unigram probabilities use the input total. Bigram probabilities use each predecessor's outgoing total.

Keep dictionary files in private storage. Replace files with atomic rename so existing read-only mappings continue to refer to stable inodes.
