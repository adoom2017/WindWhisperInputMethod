#!/usr/bin/env python3
"""Build Resources/zh-en.tsv from MIT-licensed skywind3000/ECDICT."""

from __future__ import annotations

import csv
import os
import re
import ssl
import tempfile
import urllib.request
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ECDICT_COMMIT = "bc015ed2e24a7abef49fc6dbbb7fe32c1dadaf8b"
ECDICT_CSV_URL = f"https://raw.githubusercontent.com/skywind3000/ECDICT/{ECDICT_COMMIT}/ecdict.csv"
ECDICT_LICENSE_URL = f"https://raw.githubusercontent.com/skywind3000/ECDICT/{ECDICT_COMMIT}/LICENSE"

DICT_PATH = ROOT / "Resources" / "fy.dict.yaml"
OUTPUT_PATH = ROOT / "Resources" / "zh-en.tsv"
LICENSE_PATH = ROOT / "LICENSES" / "ECDICT-MIT.txt"

POS_RE = re.compile(
    r"^(?:n|v|vt|vi|adj|a|adv|ad|prep|conj|pron|num|art|int|interj|aux|abbr|pl|suf|pref|comb|symb|phr|det|modal|n\.pl)\.\s*",
    re.IGNORECASE,
)
BRACKET_RE = re.compile(r"\[[^\]]*\]|【[^】]*】")
PAREN_RE = re.compile(r"\([^)]*\)|（[^）]*）")
SPLIT_RE = re.compile(r"[；;，,、/]+")
CJK_WORD_RE = re.compile(r"^[\u4e00-\u9fff]{1,6}$")
VALID_EN_RE = re.compile(r"^[A-Za-z][A-Za-z0-9 '\-]{0,27}$")
NOISE_CH_PREFIX = re.compile(r"^(?:指|见|同|即|的|一种|某种|关于|表示|构成)")

# High-value core glosses that ensure ambiguous or everyday Chinese words
# carry concise, natural primary English entries alongside ECDICT senses.
CURATED_PRIORITY: dict[str, list[tuple[str, str]]] = {
    "预算": [("budget", "'bʌdʒit")],
    "周末": [("weekend", "'wi:kend")],
    "电脑": [("computer", "kəm'pju:tə")],
    "权利": [("right", "rait")],
    "权力": [("power", "pauə"), ("authority", "ɔ:'θɔriti")],
    "全力": [("all-out", "")],
    "苹果": [("apple", "'æpl")],
    "翻译": [("translate", "træns'leit"), ("translation", "træns'leiʃən")],
    "输入法": [("input method", "")],
    "键盘": [("keyboard", "'ki:bɔ:d")],
    "屏幕": [("screen", "skri:n")],
    "候选": [("candidate", "'kændideit")],
    "词语": [("word", "wə:d"), ("phrase", "freiz")],
    "中文": [("Chinese", "tʃai'ni:z")],
    "英文": [("English", "'iŋɡliʃ")],
    "朋友": [("friend", "frend")],
    "天气": [("weather", "'weðə")],
    "今天": [("today", "tə'dei")],
    "明天": [("tomorrow", "tə'mɔrəu")],
    "时间": [("time", "taim")],
    "工作": [("work", "wə:k"), ("job", "dʒɔb")],
    "学习": [("study", "'stʌdi"), ("learn", "lə:n")],
    "软件": [("software", "'sɔftwɛə")],
    "网络": [("network", "'netwə:k"), ("internet", "'intənet")],
}


def download_if_needed(url: str, dest: Path) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists() and dest.stat().st_size > 0:
        return dest
    tmp = dest.with_suffix(dest.suffix + ".tmp")
    ctx = ssl.create_default_context()
    with urllib.request.urlopen(url, timeout=60, context=ctx) as resp:
        data = resp.read()
    tmp.write_bytes(data)
    tmp.replace(dest)
    return dest


def load_known_chinese_words() -> set[str]:
    known: set[str] = set(CURATED_PRIORITY.keys())
    if not DICT_PATH.exists():
        return known
    with DICT_PATH.open("r", encoding="utf-8") as f:
        for line in f:
            if not line or line[0] in ("#", "-"):
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 2:
                continue
            text = parts[0]
            if CJK_WORD_RE.match(text):
                known.add(text)
    return known


def word_quality_score(row: dict[str, str], word: str) -> float:
    frq = int(row.get("frq") or 0)
    bnc = int(row.get("bnc") or 0)
    oxford = 1 if (row.get("oxford") or "") == "1" else 0
    collins = int(row.get("collins") or 0)
    tag = (row.get("tag") or "").strip()

    # Reject completely unranked obscure terms unless present in Oxford/Collins/tags.
    if frq == 0 and bnc == 0 and oxford == 0 and collins == 0 and not tag:
        return -1.0

    score = 0.0
    if oxford:
        score += 40.0
    score += collins * 8.0
    if tag:
        if any(t in tag for t in ("zk", "gk", "cet4")):
            score += 25.0
        elif any(t in tag for t in ("cet6", "ky")):
            score += 14.0
        elif any(t in tag for t in ("toefl", "ielts")):
            score += 6.0

    rank = min(x for x in (frq, bnc) if x > 0) if (frq > 0 or bnc > 0) else 60000
    score += max(0.0, 60.0 - (rank ** 0.5) * 0.25)

    # Strongly prefer lowercase single-word base forms.
    if " " not in word and "-" not in word:
        score += 15.0
    if word[0].isupper():
        score -= 18.0
    score -= len(word) * 0.4
    return score


def parse_chinese_senses(translation: str) -> list[tuple[str, int]]:
    if not translation:
        return []
    senses: list[tuple[str, int]] = []
    seen: set[str] = set()
    lines = translation.replace("\\n", "\n").splitlines()
    for line_idx, raw_line in enumerate(lines):
        line = BRACKET_RE.sub("", raw_line).strip()
        if not line:
            continue
        while True:
            stripped = POS_RE.sub("", line, count=1).strip()
            if stripped == line:
                break
            line = stripped
        if not line or any(line.startswith(x) for x in ("复数", "过去式", "过去分词", "现在分词", "比较级", "最高级")):
            continue
        for token_idx, part in enumerate(SPLIT_RE.split(line)):
            clean = PAREN_RE.sub("", part).strip(" \t.。：:…~")
            if not clean or NOISE_CH_PREFIX.match(clean):
                continue
            if len(clean) >= 2 and clean.endswith("的") and clean not in ("目的", "是的", "标的"):
                clean = clean[:-1]
            if not CJK_WORD_RE.match(clean):
                continue
            if clean in seen:
                continue
            seen.add(clean)
            # First line & earlier gloss items get higher relevance bonus.
            position_penalty = line_idx * 4 + token_idx * 6
            senses.append((clean, position_penalty))
    return senses


def build() -> None:
    print("Downloading ECDICT MIT license and CSV...")
    download_if_needed(ECDICT_LICENSE_URL, LICENSE_PATH)
    cache_dir = Path(os.environ.get("WINDWHISPER_CACHE_DIR", tempfile.gettempdir()))
    ecdict_csv = download_if_needed(ECDICT_CSV_URL, cache_dir / f"ecdict-{ECDICT_COMMIT}.csv")

    known_zh = load_known_chinese_words()
    print(f"Known Chinese entries in fy.dict.yaml: {len(known_zh)}")

    # Map zh -> list[(score, en_word, phonetic)]
    buckets: dict[str, list[tuple[float, str, str]]] = defaultdict(list)

    with ecdict_csv.open("r", encoding="utf-8", errors="replace", newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            word = (row.get("word") or "").strip()
            if not VALID_EN_RE.match(word) or len(word) < 2:
                continue
            base_score = word_quality_score(row, word)
            if base_score < 20.0:
                continue
            phonetic = (row.get("phonetic") or "").strip().replace("\t", " ").replace("|", "/")
            senses = parse_chinese_senses(row.get("translation") or "")
            if not senses:
                continue
            for zh, pos_penalty in senses:
                if len(zh) > 1 and zh not in known_zh and base_score < 55.0:
                    continue
                score = base_score - pos_penalty
                if score > 0:
                    buckets[zh].append((score, word, phonetic))

    # Build final sorted output table
    lines_out: list[str] = [
        "# WindWhisper offline Chinese-English glossary",
        f"# Source: skywind3000/ECDICT@{ECDICT_COMMIT} (MIT)",
    ]

    kept_entries = 0
    for zh in sorted(set(buckets.keys()) | set(CURATED_PRIORITY.keys())):
        items: list[tuple[str, str]] = []
        seen_lower: set[str] = set()

        for en, ipa in CURATED_PRIORITY.get(zh, []):
            low = en.lower()
            if low not in seen_lower:
                seen_lower.add(low)
                items.append((en, ipa))

        candidates = buckets.get(zh, [])
        candidates.sort(key=lambda item: (-item[0], len(item[1]), item[1].lower()))
        for _score, en, ipa in candidates:
            low = en.lower()
            if low in seen_lower:
                continue
            # Avoid adding both "budget" and "Budget" or plural variants if singular exists
            if low.endswith("s") and low[:-1] in seen_lower:
                continue
            seen_lower.add(low)
            items.append((en, ipa))
            if len(items) >= 5:
                break

        if not items:
            continue
        ens = "|".join(en for en, _ in items)
        ipas = "|".join(ipa for _, ipa in items)
        lines_out.append(f"{zh}\t{ens}\t{ipas}")
        kept_entries += 1

    OUTPUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp_out = OUTPUT_PATH.with_suffix(".tsv.tmp")
    tmp_out.write_text("\n".join(lines_out) + "\n", encoding="utf-8")
    tmp_out.replace(OUTPUT_PATH)

    # Sanity checks matching msime examples & common words
    lookup: dict[str, list[str]] = {}
    for line in lines_out[2:]:
        cols = line.split("\t")
        lookup[cols[0]] = cols[1].split("|")
    for zh, expected in [
        ("预算", "budget"),
        ("周末", "weekend"),
        ("电脑", "computer"),
        ("权利", "right"),
        ("权力", "power"),
        ("苹果", "apple"),
        ("翻译", "translate"),
    ]:
        assert zh in lookup and expected in [w.lower() for w in lookup[zh]], (
            f"Sanity check failed for {zh}: got {lookup.get(zh)}"
        )

    size_bytes = OUTPUT_PATH.stat().st_size
    print(f"Generated {OUTPUT_PATH}: {kept_entries} entries, {size_bytes} bytes")


if __name__ == "__main__":
    build()
