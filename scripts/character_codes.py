"""Expand each built-in scheme independently of the native encoders for the offline audit."""

import argparse
import json
from itertools import product
from pathlib import Path

ASSETS = Path(__file__).resolve().parents[1] / 'shared-assets'
GROUPS = 'qw er ty ui op as df gh jk l; zx cv bn m'.split()
T9 = 'abc def ghi jkl mno pqrs tuv wxyz'.split()
ZERO = 'a ai an ang ao e ei en eng er o ou'.split()
COMPATIBLE = {'m': 'mu', 'n': 'en', 'ng': 'eng', 'hm': 'hen', 'hng': 'heng'}


EXACT = dict(zip('m n ng hm hng mu en eng hen heng lo luo'.split(),
                 'om on oc ov ox wm wn wc wv wx qo xo'.split()))


def group(code):
    return ''.join(next(pair[0].upper() for pair in GROUPS if letter in pair) for letter in code)


def invert(rows):
    return {sound: key for key, sounds in rows.items() for sound in sounds}


def expand(spelling, numeric, profiles):
    letters = spelling.replace('ü', 'v')
    digits = ''.join(str(next(i for i, row in enumerate(T9, 2) if c in row)) for c in letters)
    yield 1, digits
    forms = [letters]
    if spelling in ('nüe', 'lüe'):
        forms.append(letters.replace('v', 'u'))
    if spelling[:2] in ('ju', 'qu', 'xu', 'yu'):
        forms.append(letters.replace('u', 'v', 1))
    for form in forms:
        yield 2, form
        yield 12, group(form)

    sound = COMPATIBLE.get(spelling, spelling)
    initial = '' if sound in ZERO else sound[0]
    if sound[:2] in ('zh', 'ch', 'sh'):
        initial = sound[:2]
    rhyme = sound[len(initial):]
    palatal = initial in ('j', 'q', 'x', 'y') and rhyme == 'u'
    first = invert(numeric['initials'])[initial] if initial else numeric['zeroInitialKey']
    final = 'v' if palatal else rhyme.replace('ü', 'v')
    yield 0, first + invert(numeric['finals'])[final]
    for mode, profile in enumerate(profiles, 3):
        if initial:
            table = invert({key: value.split() for key, value in profile['finals'].items()})
            onset = profile.get(initial, initial)
            codes = [onset + table[rhyme]]
            if palatal:
                codes.append(onset + table['ü'])
        else:
            index = ZERO.index(sound)
            codes = [profile['zero'].split()[index]]
            if 'zero_alias' in profile:
                codes.append(profile['zero_alias'].split()[index])
        for code in codes:
            yield mode, code
            yield mode + 10, group(code)
        if spelling in EXACT:
            yield mode, EXACT[spelling]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--gestures', action='store_true', help='Include mixed taps and exact slides on 14 keys')
    args = parser.parse_args()
    schemes = ASSETS / 'schemes'
    numeric = json.loads((schemes / 'migala3.json').read_text(encoding='utf8'))
    profiles = json.loads((schemes / 'qwerty-shuangpin.json').read_text(encoding='utf8'))
    sounds = set((schemes / 'mandarin-syllables.txt').read_text(encoding='utf8').split())
    sounds.update('biang cei fiao hm hng len m n ng wong'.split())
    for sound in sorted(sounds):
        codes = dict.fromkeys(expand(sound, numeric, profiles))
        if args.gestures:
            for mode, code in list(codes):
                if 2 <= mode <= 8 and (mode == 2 or code != EXACT.get(sound)):
                    for keys in product(*zip(group(code), code)):
                        codes[mode + 10, ''.join(keys)] = None
        if len({mode for mode, _ in codes}) != 16:
            raise ValueError(f'Incomplete mode coverage for {sound}')
        for mode, code in codes:
            print(mode, sound, code, sep='\t')
