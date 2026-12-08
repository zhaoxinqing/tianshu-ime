#!/usr/bin/env python3
"""Build the first-stroke index from the pinned Rime stroke dictionary."""
import argparse
import hashlib
from pathlib import Path
import struct

SOURCE_SHA256 = "b3e93dce89c185f45c3d6e189b86b3a8626913352cc85e1094c786579a665791"
STROKE_MASKS = {code: 1 << index for index, code in enumerate("hspnz")}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dictionary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    source = args.dictionary.read_bytes()
    if hashlib.sha256(source).hexdigest() != SOURCE_SHA256:
        parser.error("the Rime dictionary does not match the pinned input")
    _, rows = source.decode("utf-8").split("\n...\n", 1)
    masks = {}
    for row in rows.splitlines():
        fields = row.split("\t")
        if len(fields) < 2:
            continue
        char, strokes = fields[:2]
        if len(char) == 1 and strokes and all(stroke in STROKE_MASKS for stroke in strokes):
            codepoint = ord(char)
            masks[codepoint] = masks.get(codepoint, 0) | STROKE_MASKS[strokes[0]]
    # Each packed u32 holds the Unicode scalar followed by its five-bit stroke mask.
    data = b"".join(struct.pack("<I", c << 5 | masks[c]) for c in sorted(masks))
    if args.check:
        if args.output.read_bytes() != data:
            parser.error("the checked-in first-stroke index differs")
    else:
        args.output.write_bytes(data)
    print(f"{len(masks)} characters, {len(data)} bytes, SHA-256 {hashlib.sha256(data).hexdigest()}")


if __name__ == "__main__":
    main()
