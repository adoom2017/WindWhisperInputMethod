#!/usr/bin/env python3
"""Update the full-pinyin and essay (phrase) rows of Resources/fy.dict.yaml
from the Wanxiang dictionary (amzxyz/rime-wanxiang-data, CC BY 4.0) as
curated in metasequoiaime/msime-dictionary, while preserving all existing
flypy (Xiaohe shape-code) rows verbatim.
"""

from __future__ import annotations

import collections
import os
import sys
import unicodedata
import urllib.request

WANXIANG_BASE = (
    "https://raw.githubusercontent.com/metasequoiaime/"
    "msime-dictionary/main/sources/pinyin/wanxiang"
)

ZERO_INITIALS = {
    "a", "ai", "an", "ang", "ao",
    "e", "ei", "en", "eng", "er",
    "o", "ou",
}

VALID_INITIALS = {
    "b", "p", "m", "f", "d", "t", "n", "l",
    "g", "k", "h", "j", "q", "x",
    "zh", "ch", "sh", "r", "z", "c", "s",
    "y", "w",
}

VALID_FINALS = {
    "a", "o", "e", "i", "u", "v",
    "iu", "ei", "uan", "ue", "ve", "un", "uo", "ie",
    "iong", "ong", "ing", "uai", "ai", "en", "eng",
    "iang", "uang", "ang", "ian", "an", "ou", "ua",
    "ia", "iao", "ao", "ui", "in",
}

ESSAY_JICHU_MIN_WEIGHT = 650


def is_han_char(ch: str) -> bool:
    cp = ord(ch)
    return (
        0x4E00 <= cp <= 0x9FFF
        or 0x3400 <= cp <= 0x4DBF
        or 0x20000 <= cp <= 0x2A6DF
        or 0x2A700 <= cp <= 0x2B73F
        or 0x2B740 <= cp <= 0x2B81F
        or 0x2B820 <= cp <= 0x2CEAF
        or 0x2CEB0 <= cp <= 0x2EBEF
        or 0x30000 <= cp <= 0x3134F
        or 0xF900 <= cp <= 0xFAFF
        or 0x2F800 <= cp <= 0x2FA1F
    )


def strip_tones(raw: str) -> str:
    out: list[str] = []
    for ch in raw.strip().lower():
        if ch in "üǖǘǚǜ":
            out.append("v")
            continue
        if ch in "êếềê̌ề":
            out.append("e")
            continue
        decomp = unicodedata.normalize("NFD", ch)
        for c in decomp:
            if unicodedata.category(c) != "Mn":
                out.append(c)
    s = "".join(out)
    # Standardize j/q/x/y + v* -> u* to match flypy_syllable
    if len(s) >= 2 and s[0] in ("j", "q", "x", "y") and s[1] == "v":
        s = s[0] + "u" + s[2:]
    return s


def is_valid_syllable(syl: str) -> bool:
    if not syl or not syl.isascii() or not syl.isalpha():
        return False
    if syl in ZERO_INITIALS:
        return True
    if syl.startswith(("zh", "ch", "sh")):
        initial, final = syl[:2], syl[2:]
    else:
        initial, final = syl[:1], syl[1:]
    return initial in VALID_INITIALS and final in VALID_FINALS


def fetch_lines(filename: str, cache_dir: str) -> list[str]:
    os.makedirs(cache_dir, exist_ok=True)
    cached = os.path.join(cache_dir, filename)
    if os.path.exists(cached):
        with open(cached, "r", encoding="utf-8") as f:
            return f.read().splitlines()
    url = f"{WANXIANG_BASE}/{filename}"
    print(f"Downloading {url} ...", file=sys.stderr)
    data = urllib.request.urlopen(url, timeout=60).read().decode("utf-8")
    with open(cached, "w", encoding="utf-8") as f:
        f.write(data)
    return data.splitlines()


def parse_dict_rows(lines: list[str]) -> list[tuple[str, str, int]]:
    rows: list[tuple[str, str, int]] = []
    started = False
    for line in lines:
        if line == "...":
            started = True
            continue
        if not started or not line or line.startswith("#") or line.startswith("-"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        text = parts[0].strip()
        reading = parts[1].strip()
        if not text or not reading:
            continue
        weight = 0
        if len(parts) >= 3 and parts[2].strip():
            try:
                weight = int(parts[2].strip())
            except ValueError:
                continue
        rows.append((text, reading, weight))
    return rows


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    dict_path = os.path.join(repo_root, "Resources", "fy.dict.yaml")
    cache_dir = os.path.join("/tmp", "windwhisper-wanxiang-cache")

    with open(dict_path, "r", encoding="utf-8") as f:
        existing_lines = f.read().splitlines()

    header: list[str] = []
    flypy_lines: list[str] = []
    in_data = False
    for line in existing_lines:
        if not in_data:
            header.append(line)
            if line == "...":
                in_data = True
            continue
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) >= 5 and fields[3] == "flypy":
            flypy_lines.append(line)

    if not in_data or not flypy_lines:
        print("Error: could not read header or flypy rows from Resources/fy.dict.yaml", file=sys.stderr)
        return 1

    # 1. Single-character pinyin rows from wanxiang/zi.dict.yaml
    zi_rows = parse_dict_rows(fetch_lines("zi.dict.yaml", cache_dir))
    pinyin_weights: dict[tuple[str, str], int] = collections.defaultdict(int)
    n_char_en_weights: dict[str, int] = collections.defaultdict(int)

    for text, reading, weight in zi_rows:
        if len(text) != 1 or not is_han_char(text):
            continue
        syl = strip_tones(reading)
        if syl == "n" and text == "嗯":
            n_char_en_weights[text] += max(weight, 0)
            continue
        if syl in ("m", "n"):
            # Skip bare 1-letter consonants so trailing 'n'/'m' won't match 嗯/呒
            continue
        if not is_valid_syllable(syl):
            continue
        pinyin_weights[(text, syl)] += max(weight, 0)

    # Map 嗯's 'n' reading weight onto 'en' and 'eng' (matching msime single-chars)
    for text, w in n_char_en_weights.items():
        if w > 0:
            pinyin_weights[(text, "en")] += w
            pinyin_weights[(text, "eng")] += w

    sorted_pinyin = sorted(
        pinyin_weights.items(),
        key=lambda item: (-item[1], item[0][1], item[0][0]),
    )
    pinyin_lines: list[str] = []
    for order, ((text, code), weight) in enumerate(sorted_pinyin):
        pinyin_lines.append(f"{text}\t{code}\t{weight}\tpinyin\t{order}")

    # 2. Phrase (essay) rows from wanxiang/jichu.dict.yaml & duoyin.dict.yaml
    jichu_rows = parse_dict_rows(fetch_lines("jichu.dict.yaml", cache_dir))
    duoyin_rows = parse_dict_rows(fetch_lines("duoyin.dict.yaml", cache_dir))

    essay_weights: dict[tuple[str, str], int] = {}

    def ingest_phrases(rows: list[tuple[str, str, int]], min_weight: int, floor_weight: int) -> None:
        for text, reading, weight in rows:
            if not (2 <= len(text) <= 8) or not all(is_han_char(c) for c in text):
                continue
            if weight < min_weight:
                continue
            eff_weight = max(weight, floor_weight)
            raw_syllables = reading.replace("'", " ").split()
            if len(raw_syllables) != len(text):
                continue
            syllables = [strip_tones(s) for s in raw_syllables]
            if not all(is_valid_syllable(s) for s in syllables):
                continue
            code = "'".join(syllables)
            key = (text, code)
            prev = essay_weights.get(key)
            if prev is None or eff_weight > prev:
                essay_weights[key] = eff_weight

    ingest_phrases(jichu_rows, min_weight=ESSAY_JICHU_MIN_WEIGHT, floor_weight=1)
    ingest_phrases(duoyin_rows, min_weight=1, floor_weight=50)

    sorted_essay = sorted(
        essay_weights.items(),
        key=lambda item: (-item[1], item[0][1], item[0][0]),
    )
    base_order = len(pinyin_lines)
    essay_lines: list[str] = []
    for idx, ((text, code), weight) in enumerate(sorted_essay):
        essay_lines.append(f"{text}\t{code}\t{weight}\tessay\t{base_order + idx}")

    output = "\n".join(header + flypy_lines + pinyin_lines + essay_lines) + "\n"
    with open(dict_path, "w", encoding="utf-8") as f:
        f.write(output)

    print(
        f"Updated {dict_path}: flypy={len(flypy_lines)}, "
        f"pinyin={len(pinyin_lines)}, essay={len(essay_lines)}, "
        f"bytes={len(output.encode('utf-8'))}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
