"""Audit all supported character readings. Inputs are offline, pinned upstream files."""

import argparse
from collections import Counter
from hashlib import sha256
from pathlib import Path
from zipfile import ZipFile

from prepare_starter_corpus import syllable

ASSETS = Path(__file__).resolve().parents[1] / 'shared-assets'
UNIHAN = 'f7a48b2b545acfaa77b2d607ae28747404ce02baefee16396c5d2d7a8ef34b5e'
PINYIN = '5242bb4fb1efe352a9eeda8276c00cb6a503560f2c4a579382e9e2691e9846dc'
FIELDS = {'kMandarin', 'kTGHZ2013', 'kHanyuPinlu', 'kHanyuPinyin', 'kXHC1983'}


def records(archive, name):
    for row in archive.read('Unihan_' + name + '.txt').decode().splitlines():
        if row.startswith('U+'):
            code, field, value = row.split('\t')
            yield chr(int(code[2:], 16)), field, value


def reference(unihan, pinyin):
    for path, digest in [(unihan, UNIHAN), (pinyin, PINYIN)]:
        if sha256(path.read_bytes()).hexdigest() != digest:
            raise ValueError(f'Unexpected input digest for {path}')
    readings = {}
    with ZipFile(unihan) as archive:
        levels = {ch: int(value.split(':')[1])
                  for ch, field, value in records(archive, 'OtherMappings') if field == 'kTGH'}
        if sorted(levels.values()) != list(range(1, 8106)):
            raise ValueError('Invalid TGH repertoire')
        for ch, field, value in records(archive, 'Readings'):
            if field in FIELDS:
                for group in value.split():
                    for item in group.split(':')[-1].split(','):
                        key = ch, syllable(item.split('(')[0])
                        readings.setdefault(key, set()).add(field)
    for row in pinyin.read_text(encoding='utf8').splitlines():
        if row.startswith('U+'):
            code, value = row.split(':', 1)
            for item in value.split('#')[0].split(','):
                key = chr(int(code[2:], 16)), syllable(item)
                readings.setdefault(key, set()).add('pinyin-data')
    return levels, readings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('unihan', type=Path)
    parser.add_argument('pinyin', type=Path)
    parser.add_argument('--source', type=Path, default=ASSETS / 'dict_src/chars.tsv')
    parser.add_argument('--audit', type=Path, help='Write every pair, including unmatched old readings')
    action = parser.add_mutually_exclusive_group()
    action.add_argument('--write', action='store_true', help='Add missing pairs and regenerate the grading table')
    action.add_argument('--check', action='store_true', help='Fail on missing reference readings or stale grades')
    args = parser.parse_args()
    levels, readings = reference(args.unihan, args.pinyin)
    rows = {(ch, py): int(count) for ch, py, count in
            (line.split() for line in args.source.read_text(encoding='utf8').splitlines())}
    # The two complete glyphs excluded by the old scheme from the pinned
    # rime-frost 8105 and 41448 sources both have independent Mandarin readings.
    target = {ch for ch, py in rows} | levels.keys() | {'𰻝', '覅'}
    pairs = {key for key in readings if key[0] in target}
    print('characters', len(target), 'original pairs', len(rows), 'reference pairs', len(pairs))
    print('missing by syllable', Counter(py for ch, py in pairs - rows.keys()).most_common(10))
    print('unconfirmed', len(rows.keys() - pairs))
    if args.audit:
        with args.audit.open('w', encoding='utf8') as out:
            print('char\treading\tordinal\tweight\tsources', file=out)
            for key in sorted(pairs | rows.keys()):
                print(*key, levels.get(key[0], 0), rows.get(key, 0),
                      ','.join(sorted(readings.get(key, ()))), sep='\t', file=out)
    # Suffix -r marks erhua in kHanyuPinlu, not a stand-alone syllable.
    missing = {key for key in pairs - rows.keys() if key[1] != 'r'}
    grades = ASSETS / 'dict_src/standard_readings.tsv'
    table = []
    for ch, py in sorted(pairs):
        if 'kTGHZ2013' in readings[ch, py]:
            n = levels[ch]
            grade = 1 if n <= 3500 else 2 if n <= 6500 else 3
            table.append(f'{ch}\t{py}\t{grade}\n')
    if args.check:
        if missing or grades.read_text(encoding='utf8') != ''.join(table):
            raise SystemExit(f'{len(missing)} missing readings or stale grading table')
    if args.write:
        for key in missing:
            rows[key] = 1
        args.source.write_text(''.join(f'{ch}\t{py}\t{rows[ch, py]}\n' for ch, py in sorted(rows)),
                               encoding='utf8')
        grades.write_text(''.join(table), encoding='utf8')


if __name__ == '__main__':
    main()
