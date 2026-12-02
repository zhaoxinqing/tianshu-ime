"""Generate the checked-in TSVs from the four pinned upstream inputs."""

import argparse
from pathlib import Path
import unicodedata
from zipfile import ZipFile


def syllable(text):
    value = ''.join(c for c in unicodedata.normalize('NFD', text.strip().lower())
                    if not unicodedata.combining(c) or c == '\u0308')
    value = unicodedata.normalize('NFC', value).replace('v', 'ü')
    if value.startswith(('jü', 'qü', 'xü', 'yü')):
        value = value.replace('ü', 'u')
    return {'nue': 'nüe', 'lue': 'lüe'}.get(value, value)


def word_rows(phrases, frequencies, inventory, seed):
    joined = {}
    for line in phrases.read_text(encoding='utf-8').splitlines():
        word, sep, values = line.partition(': ')
        if not sep or line.startswith('#') or word not in frequencies or not 2 <= len(word) <= 8:
            continue
        ids = tuple(syllable(s) for s in values.split())
        if len(ids) == len(word) and all(s in inventory for s in ids):
            joined.setdefault(word, ids)
    words = {(word, ' '.join(joined[word])): frequencies[word]
             for word in sorted(joined, key=lambda w: (-frequencies[w], w))[:120000]}
    for overlay_name in ('seed.tsv', 'modern_daily.tsv'):
        overlay = seed.parent / overlay_name
        if not overlay.is_file():
            continue
        for line in overlay.read_text(encoding='utf-8').splitlines():
            if line and not line.startswith('#'):
                word, pinyin, frequency = line.split('\t')
                key = (word, pinyin)
                words[key] = max(int(frequency), words.get(key, 0))
    return ((*key, frequency) for key, frequency in sorted(words.items()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pinyin', type=Path)
    parser.add_argument('phrases', type=Path)
    parser.add_argument('frequencies', type=Path)
    parser.add_argument('unihan', type=Path)
    args = parser.parse_args()
    assets = Path(__file__).resolve().parents[1] / 'shared-assets'
    output = assets / 'dict_src'
    inventory = set((assets / 'schemes/mandarin-syllables.txt').read_text().split())
    with ZipFile(args.unihan) as archive:
        mappings = archive.read('Unihan_OtherMappings.txt').decode().splitlines()
    tgh = {chr(int(row[0][2:], 16)) for line in mappings if not line.startswith('#')
           and len(row := line.split()) == 3 and row[1] == 'kTGH'}
    gb = set()
    for high in range(0xb0, 0xf8):
        for low in range(0xa1, 0xff):
            try:
                gb.add(bytes((high, low)).decode('gb2312'))
            except UnicodeDecodeError:
                pass
    assert len(tgh) == 8105 and len(gb) == 6763
    readings = {}
    by_syllable = {}
    for line in args.pinyin.read_text(encoding='utf-8').splitlines():
        if not line.startswith('U+'):
            continue
        code, values = line.split(':', 1)
        char = chr(int(code[2:], 16))
        ids = list(dict.fromkeys(syllable(s) for s in values.split('#')[0].split(',')))
        ids = [s for s in ids if s in inventory]
        readings[char] = ids
        for s in ids:
            by_syllable.setdefault(s, []).append(char)
    frequencies = {row[0]: int(row[1]) for line in args.frequencies.read_text(encoding='utf-8').splitlines()
                   if len(row := line.split()) >= 2}
    chars = tgh | gb
    # Also include real rare characters attested for every standard reading.
    for s in inventory:
        if not any(c in chars for c in by_syllable[s]):
            chars.add(min(by_syllable[s], key=lambda c: (-frequencies.get(c, 0), c)))
    missing = sorted(c for c in chars if not readings.get(c))
    if '嗯' in missing:
        readings['嗯'] = ['en']
        missing.remove('嗯')
    if missing:
        raise ValueError(f'missing standard readings for {missing}')
    def write(name, rows):
        (output / name).write_text(''.join('\t'.join(map(str, row)) + '\n' for row in rows), encoding='utf-8')

    write('chars.tsv', ((c, s, max(1, frequencies.get(c, 5) // (1 + 3 * i)))
                        for c in sorted(chars) for i, s in enumerate(readings[c])))
    write('words.tsv', word_rows(args.phrases, frequencies, inventory, output / 'seed.tsv'))
    write('coverage.tsv', [('GB2312', ''.join(sorted(gb))), ('8105', ''.join(sorted(tgh)))])


if __name__ == '__main__':
    main()
