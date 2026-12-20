"""Build the offline character transition table from LCCC-base training data."""

import argparse
from collections import Counter
import gzip
import hashlib
import math
from pathlib import Path
import re
import struct

TRAIN_SHA256 = "2162e0ed923fba62329cabf7e1493fbe59248afc94a62508e4abdea61e624627"
SLOTS = 1 << 19
MULTIPLIER = 0x9E3779B97F4A7C15


def count_phrases(source):
    with source.open("rb") as raw:
        if hashlib.file_digest(raw, "sha256").hexdigest() != TRAIN_SHA256:
            raise ValueError("Expected the pinned LCCC-base train split")
    singles, pairs, triples = Counter(), Counter(), Counter()
    han = re.compile("[一-鿿]+")
    with gzip.open(source, "rt", encoding="utf-8") as lines:
        for number, line in enumerate(lines, 1):
            # JSON delimiters, punctuation and non-Han characters end a run.
            for run in han.findall(line.replace(" ", "")):
                singles.update(run)
                pairs.update(run[i:i + 2] for i in range(len(run) - 1))
                triples.update(run[i:i + 3] for i in range(len(run) - 2))
            if number % 250_000 == 0:
                triples = Counter({k: n for k, n in triples.items() if n >= 2})
    return singles, pairs, triples


def build(singles, pairs, triples):
    total = sum(singles.values())
    table = bytearray(SLOTS * 8)
    for counts in (pairs, triples):
        for text, count in counts.items():
            if count < 100:
                continue
            # Store only incremental evidence over the shorter history.
            if len(text) == 2:
                prior = singles[text[1]] / total
                history = singles[text[0]]
            else:
                prior = pairs[text[1:]] / singles[text[1]]
                history = pairs[text[:2]]
            lift = math.log(count / history / prior) * count / (count + 100)
            # Very frequent particles are weak predictors of topic. Keep
            # their collocations from overwhelming longer context.
            lift *= min(1, total / (200 * singles[text[0]]))
            value = round(1024 * max(-2, min(5, lift)))
            key = 0
            for char in text:
                key = (key << 16) | ord(char)
            slot = ((key * MULTIPLIER) & ((1 << 64) - 1)) >> 45
            while struct.unpack_from("<Q", table, slot * 8)[0]:
                slot = (slot + 1) % SLOTS
            struct.pack_into("<Q", table, slot * 8, (key << 16) | (value & 0xFFFF))
    return table


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("train", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    (root / "shared-assets/dict_src/typing.bin").write_bytes(build(*count_phrases(args.train)))
