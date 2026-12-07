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

## Tone index

The Rust library embeds `shared-assets/dicts/tones.bin` (2,772,028 bytes in this revision). Android packages both MIT notices as assets. The iOS build script stages the combined notice for the host app and keyboard extension. The index stores dictionary tones for exact candidate text and pinyin, including neutral tone where the source supplies it. It has no frequency data.

In expanded T9 Shuangpin candidates, known matches appear first and candidates with unknown readings follow in their original order. Partial and prefix candidates remain available for segmented input in the second group. Extension candidates stay outside the filtered list. A missing multi-character reading stays unknown, including `说服 / shui fu`. Tone sandhi is outside the index, and unsupported readings such as unindexed syllabic nasals and mismatched erhua syllable counts remain unknown. Clearing resets the tone and returns to the first character. Changing the character while filtered keeps the selected tone.

Use the pinned upstream inputs below to verify the checked-in index whenever updating the dictionary TSVs or the tone sources. Normal builds embed the checked-in index directly.

```sh
work=$(mktemp -d)
curl -fL https://raw.githubusercontent.com/mozillazg/pinyin-data/056e333e26926c3f532519264ec32a6c71aafed2/pinyin.txt -o "$work/pinyin.txt"
curl -fL https://raw.githubusercontent.com/mozillazg/phrase-pinyin-data/99b9fa87503f6598c94dd7c083c170b71675410b/large_pinyin.txt -o "$work/large_pinyin.txt"
(cd "$work" && shasum -a 256 -c <<'CHECKSUMS'
57f110a03bf8f67a445fc3be2f61dad87bef172f2e9a73ebc3519a2e938d6d0f  pinyin.txt
6d88cd05ad11fcd4f855eea2a5a9c639a3c2edc3ea754d2ab402ba128dbe3d2b  large_pinyin.txt
CHECKSUMS
)
python3 scripts/build_tone_index.py --check shared-assets/dict_src/chars.tsv \
  shared-assets/dict_src/words.tsv "$work/pinyin.txt" "$work/large_pinyin.txt" \
  shared-assets/dicts/tones.bin
```

Omit `--check` to write a new index with the same inputs. The `u32` count is followed by `count + 1` little-endian `u32` offsets into the records. Records sort by `word\tpinyin` in UTF-8 and end the key with NUL, followed by one five-bit tone mask per syllable.

## Binary format

All integers are little-endian. The 64-byte header has magic `MGLDICT\0` at offset 0, version at 8, entry and bigram counts at 12 and 16, four `(offset, byte length)` pairs for the entry index, syllable pool, word pool, and bigrams from offset 20, CRC32 at 52, syllable inventory CRC32 at 56, and reserved zero at 60. All fields after magic are `u32`. The CRC32 covers the entire file with its own slot zeroed.

Each 14-byte index record contains a `u32` syllable-pool byte offset, `u8` syllable count, `u8` reserved flags, `u16` unigram weight, `u32` word-pool byte offset, and `u16` UTF-8 byte length. Records sort by lexicographic `u16` syllable ID sequence, descending weight and ascending UTF-8 text. The syllable IDs index the sorted inventory. Bigram records are `(u32 from, u32 to, u16 weight)` sorted by the pair of entry indices. Weights encode `65535 - round(-ln(p) * 1024)` with saturation. Unigram probabilities use the input total. Bigram probabilities use each predecessor's outgoing total.

Keep dictionary files in private storage. Replace files with atomic rename so existing read-only mappings continue to refer to stable inodes.
