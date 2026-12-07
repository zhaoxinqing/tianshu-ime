"""Build the offline tone lookup from the project's pinned MIT pinyin sources."""

import argparse
from pathlib import Path
import struct
import unicodedata


TONES = {"\u0304": 1, "\u0301": 2, "\u030c": 3, "\u0300": 4}


def reading(value):
    normalized = unicodedata.normalize("NFD", value.lower())
    tone = next((TONES[mark] for mark in normalized if mark in TONES), 5)
    spelling = unicodedata.normalize("NFC", "".join(mark for mark in normalized if mark not in TONES)).replace("v", "ü")
    if spelling.startswith(("jü", "qü", "xü", "yü")):
        spelling = spelling.replace("ü", "u")
    return {"nue": "nüe", "lue": "lüe"}.get(spelling, spelling), tone


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("chars", "words", "pinyin", "phrase_pinyin", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--check", action="store_true", help="compare the result to the existing output without writing")
    args = parser.parse_args()
    keys = set()
    for file in (args.chars, args.words):
        with file.open(encoding="utf-8") as source:
            for line in source:
                if line.strip() and not line.startswith("#"):
                    word, pinyin, _ = line.strip().split("\t")
                    keys.add((word, " ".join(reading(syllable)[0] for syllable in pinyin.split())))

    tones = {}

    def record(word, syllables):
        if len(word) != len(syllables):
            return
        parsed = [reading(syllable) for syllable in syllables]
        key = word, " ".join(spelling for spelling, _ in parsed)
        if key not in keys:
            return
        masks = tones.setdefault(key, bytearray(len(word)))
        for index, (_, tone) in enumerate(parsed):
            masks[index] |= 1 << (tone - 1)

    with args.pinyin.open(encoding="utf-8") as source:
        for line in source:
            if line.startswith("U+"):
                scalar, values = line.split("#", 1)[0].strip().split(":", 1)
                for syllable in values.strip().split(","):
                    record(chr(int(scalar[2:], 16)), [syllable])
    with args.phrase_pinyin.open(encoding="utf-8") as source:
        for line in source:
            if not line.startswith("#") and ":" in line:
                word, values = line.split(":", 1)
                record(word, values.split())

    entries = sorted((f"{word}\t{pinyin}".encode(), masks) for (word, pinyin), masks in tones.items())
    offset_table = bytearray()
    records = bytearray()
    for key, masks in entries:
        offset_table.extend(struct.pack("<I", len(records)))
        records.extend(key + b"\0" + masks)
    offset_table.extend(struct.pack("<I", len(records)))
    index = struct.pack("<I", len(entries)) + offset_table + records
    if args.check:
        if args.output.read_bytes() != index:
            parser.exit(1, f"{args.output} differs from the generated tone index\n")
        print(f"{args.output}: verified byte-for-byte")
    else:
        args.output.write_bytes(index)
    print(f"{len(entries):,} annotated entries, {len(index):,} bytes")


if __name__ == "__main__":
    main()
