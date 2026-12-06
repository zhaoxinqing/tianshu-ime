# `.migala-userdict.tsv`

Version 2 uses UTF-8 and starts with `# migala-userdict<TAB>2`. Data rows contain six tab-separated fields.

```
word<TAB>pinyin<TAB>frequency<TAB>pinned<TAB>blocked<TAB>last_used_at
```

`pinyin` contains canonical syllables separated by spaces, or `@en` for learned English words. Frequency and timestamp are nonnegative signed 64-bit integers. The timestamp is in Unix seconds and `0` means unknown. Flags are `0` or `1`. Words cannot be empty or begin with `# ` and are normalized by replacing tabs and line breaks with spaces and trimming outer whitespace. Lines beginning with `# ` after the header are comments, except for version declarations.

For Mandarin, `frequency` represents learning evidence, not necessarily the number of commits: an accepted default contributes at most one weak observation (repetition does not renew its timestamp), while a correction contributes a larger amount up to a scoring cap. Legacy rows and user pins/blocks remain readable without a format change. English frequency retains its existing behavior.

Import replaces rows with the same `(word, pinyin)` key, preserves other rows and applies all changes in one transaction. Export sorts by word and pinyin. Version 1 backups are accepted with five fields and migrate to timestamp `0`.
