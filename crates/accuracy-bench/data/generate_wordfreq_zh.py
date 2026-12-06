"""Generate the offline wordfreq 3.1.1 / pypinyin 0.55.0 benchmark panel."""
import re
from itertools import islice

from pypinyin import lazy_pinyin
from wordfreq import get_frequency_dict


def main():
    words = (
        (word, frequency)
        for word, frequency in get_frequency_dict("zh").items()
        if re.fullmatch(r"[\u3400-\u4dbf\u4e00-\u9fff]{2,3}", word)
    )
    for word, frequency in islice(words, 5000):
        print(word, " ".join(lazy_pinyin(word)), f"{frequency:.12g}", sep="\t")


if __name__ == "__main__":
    main()
