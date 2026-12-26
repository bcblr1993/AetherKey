#!/usr/bin/env python3
"""
Compile AetherKey's core Pinyin lexicon, statistical language model, and
precomputed weighted Jianpin (initial-letter abbreviation) index into a single
read-only, mmap-friendly SQLite database: `Resources/core_lexicon.sqlite`.

Replacing runtime JSON deserialization of `lexicon.json` (447K+ keys) and
`lm.json` (107K+ entries) plus runtime `wubi86.dict.yaml` scanning cuts live
RAM usage by >100 MB and eliminates cold-start CPU spikes.
"""

from __future__ import annotations

import json
import math
import os
import re
import sqlite3
import tempfile
import time
from pathlib import Path
from typing import Dict, List, Optional, Set, Tuple

ROOT = Path(__file__).resolve().parent.parent
RESOURCES = ROOT / "Resources"
LEXICON_JSON = RESOURCES / "lexicon.json"
LM_JSON = RESOURCES / "lm.json"
WUBI_YAML = RESOURCES / "Wubi86" / "wubi86.dict.yaml"
OUTPUT_SQLITE = RESOURCES / "core_lexicon.sqlite"

SWIFT_LEXICON_CANDIDATES = [
    ROOT / "Sources" / "AetherKey" / "Engine" / "PinyinLexiconData.swift",
    ROOT / "Sources" / "AetherKey" / "Engine" / "PinyinEngine.swift",
]
LANGUAGE_MODEL_SWIFT = ROOT / "Sources" / "AetherKey" / "Engine" / "LanguageModel.swift"


def read_swift_lexicon_source() -> str:
    for path in SWIFT_LEXICON_CANDIDATES:
        if path.exists():
            text = path.read_text(encoding="utf-8")
            if "builtinCorePhrases" in text and "allSyllables" in text:
                return text
    raise FileNotFoundError("Could not find Swift file defining PinyinLexicon static tables")


def extract_swift_string_set(source: str, symbol: str) -> Set[str]:
    m = re.search(rf"static let {symbol}\s*:[^=]+=\s*Set\(\[(.*?)\]\)", source, re.S)
    if not m:
        raise ValueError(f"Could not locate {symbol} in Swift source")
    return set(re.findall(r'"([^"]+)"', m.group(1)))


def extract_swift_dict_list(source: str, symbol: str) -> Dict[str, List[str]]:
    m = re.search(rf"static let {symbol}\s*:\s*\[String:\s*\[String\]\]\s*=\s*\[(.*?)\n    \]", source, re.S)
    if not m:
        raise ValueError(f"Could not locate {symbol} in Swift source")
    body = m.group(1)
    result: Dict[str, List[str]] = {}
    for line in body.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        km = re.match(r'^"([^"]+)"\s*:\s*\[(.*)\],?\s*(?://.*)?$', stripped)
        if not km:
            continue
        key = km.group(1)
        vals = re.findall(r'"([^"]+)"', km.group(2))
        if vals:
            result[key] = vals
    return result


def extract_fallback_unigrams(source: str) -> Dict[str, float]:
    m = re.search(r"static let fallbackUnigrams\s*:\s*\[String:\s*Double\]\s*=\s*\[(.*?)\n    \]", source, re.S)
    if not m:
        return {}
    result: Dict[str, float] = {}
    for k, v in re.findall(r'"([^"]+)"\s*:\s*(-?\d+(?:\.\d+)?)', m.group(1)):
        result[k] = float(v)
    return result


def load_wubi_weights(yaml_path: Path) -> Dict[str, int]:
    weights: Dict[str, int] = {}
    if not yaml_path.exists():
        return weights
    in_table = False
    with yaml_path.open("r", encoding="utf-8") as fh:
        for raw_line in fh:
            line = raw_line.rstrip("\n")
            if line == "...":
                in_table = True
                continue
            if not in_table or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3:
                continue
            word = parts[0]
            if not (2 <= len(word) <= 5):
                continue
            try:
                w = int(parts[2])
            except ValueError:
                continue
            if w > 0 and w > weights.get(word, 0):
                weights[word] = w
    return weights


def word_weight(word: str, unigrams: Dict[str, int], fallback_unigrams: Dict[str, float]) -> float:
    if not word:
        score = -800.0
    elif word in unigrams:
        score = float(unigrams[word])
    elif word in fallback_unigrams:
        score = fallback_unigrams[word]
    else:
        n = len(word)
        score = -620.0 if n == 1 else (-680.0 if n == 2 else (-730.0 if n == 3 else -780.0))
    return (score + 1000.0) if score > -999.0 else math.exp((score + 999.0) / 100.0)


def split_syllables(raw_key: str, target_count: int, valid_syllables: Set[str]) -> Optional[List[str]]:
    if "'" in raw_key:
        parts = [p for p in raw_key.split("'") if p]
        return parts if len(parts) == target_count and all(p in valid_syllables for p in parts) else None
    n = len(raw_key)
    if n < target_count:
        return None

    def dfs(idx: int, remaining: int) -> Optional[List[str]]:
        if remaining == 1:
            tail = raw_key[idx:]
            return [tail] if tail in valid_syllables else None
        max_len = min(6, (n - idx) - (remaining - 1))
        if max_len < 1:
            return None
        for length in range(max_len, 0, -1):
            sub = raw_key[idx : idx + length]
            if sub in valid_syllables:
                rest = dfs(idx + length, remaining - 1)
                if rest is not None:
                    return [sub] + rest
        return None

    return dfs(0, target_count)


def build_database() -> None:
    t0 = time.perf_counter()
    swift_src = read_swift_lexicon_source()
    lm_swift_src = LANGUAGE_MODEL_SWIFT.read_text(encoding="utf-8")

    all_syllables = extract_swift_string_set(swift_src, "allSyllables")
    builtin_places = extract_swift_dict_list(swift_src, "builtinPlacePhrases")
    builtin_core = extract_swift_dict_list(swift_src, "builtinCorePhrases")
    builtin_preferred = extract_swift_dict_list(swift_src, "builtinPreferredFirstPhrases")
    fallback_unigrams = extract_fallback_unigrams(lm_swift_src)

    print(
        f"Parsed Swift tables: {len(all_syllables)} syllables, "
        f"{len(builtin_places)} place keys, {len(builtin_core)} core keys, "
        f"{len(builtin_preferred)} preferred-first keys"
    )

    lexicon: Dict[str, List[str]] = json.loads(LEXICON_JSON.read_text(encoding="utf-8"))
    lm_raw = json.loads(LM_JSON.read_text(encoding="utf-8"))
    unigrams: Dict[str, int] = lm_raw.get("u") or {}
    bigrams: Dict[str, int] = lm_raw.get("b") or {}

    # 1. Merge builtinPlacePhrases (same logic as PinyinLexicon.loadLexicon)
    for key, words in builtin_places.items():
        existing = lexicon.get(key)
        if existing:
            seen = set(existing)
            for w in words:
                if w not in seen:
                    seen.add(w)
                    existing.append(w)
        else:
            lexicon[key] = list(words)

    # 2. Merge builtinCorePhrases
    for key, words in builtin_core.items():
        existing = lexicon.get(key)
        if existing and words:
            core_top = words[0]
            existing_top = existing[0]
            existing_top_w = word_weight(existing_top, unigrams, fallback_unigrams)
            core_top_w = word_weight(core_top, unigrams, fallback_unigrams)
            keep_existing_top = existing_top == core_top or (
                core_top in existing and existing_top_w > max(500.0, core_top_w)
            )
            if not keep_existing_top:
                for w in reversed(words):
                    existing = [x for x in existing if x != w]
                    existing.insert(0, w)
            else:
                for w in words:
                    if w not in existing:
                        w_weight = word_weight(w, unigrams, fallback_unigrams)
                        inserted = False
                        if len(w) >= 2:
                            for idx in range(1, len(existing)):
                                if word_weight(existing[idx], unigrams, fallback_unigrams) < w_weight:
                                    existing.insert(idx, w)
                                    inserted = True
                                    break
                        if not inserted:
                            existing.append(w)
            lexicon[key] = existing
        else:
            lexicon[key] = list(words)

    # 3. Apply builtinPreferredFirstPhrases
    for key, words in builtin_preferred.items():
        existing = list(lexicon.get(key, []))
        for w in reversed(words):
            existing = [x for x in existing if x != w]
            existing.insert(0, w)
        lexicon[key] = existing

    # 4. Normalize lve/nve -> lue/nue aliases (avoiding lver/nver)
    alias_additions: List[Tuple[str, List[str]]] = []
    for key, words in lexicon.items():
        if ("lve" in key and "lver" not in key) or ("nve" in key and "nver" not in key):
            alias = key.replace("lve", "lue").replace("nve", "nue")
            if alias != key:
                alias_additions.append((alias, words))
    for alias, words in alias_additions:
        existing = lexicon.setdefault(alias, [])
        seen = set(existing)
        for w in words:
            if w not in seen:
                seen.add(w)
                existing.append(w)

    # 5. Compute weighted abbreviation entries (exact parity with PinyinLexicon.loadWeightedAbbreviationEntries)
    wubi_weights = load_wubi_weights(WUBI_YAML)
    valid_syllables = set(all_syllables) | {"lue", "nue", "lve", "nve"}
    items: List[Tuple[int, int, str, str]] = []
    for key, words in lexicon.items():
        core_set = set(builtin_core.get(key, ()))
        place_set = set(builtin_places.get(key, ()))
        for idx, word in enumerate(words):
            if not (2 <= len(word) <= 5):
                continue
            w = wubi_weights.get(word, 0)
            if word in core_set:
                w = max(w, 50_000_000)
            elif word in place_set:
                w = max(w, 10_000_000)
            if w > 0:
                items.append((w, idx, key, word))

    items.sort(key=lambda it: (-it[0], it[1], it[3]))

    abbr_rows: Dict[str, List[str]] = {}
    seen_per_acronym: Dict[str, Set[str]] = {}
    for _, _, key, word in items:
        syls = split_syllables(key, len(word), valid_syllables)
        if not syls:
            continue
        acronym = "".join(s[0] for s in syls)
        bucket = abbr_rows.get(acronym)
        if bucket is not None and len(bucket) >= 12:
            continue
        seen = seen_per_acronym.setdefault(acronym, set())
        if word in seen:
            continue
        seen.add(word)
        abbr_rows.setdefault(acronym, []).append(f"{word}\t{','.join(syls)}")

    # 6. Write compact read-only SQLite database atomically
    fd, tmp_name = tempfile.mkstemp(prefix="core_lexicon_", suffix=".sqlite", dir=str(RESOURCES))
    os.close(fd)
    tmp_path = Path(tmp_name)
    try:
        conn = sqlite3.connect(str(tmp_path))
        cur = conn.cursor()
        cur.executescript(
            """
            PRAGMA page_size = 4096;
            PRAGMA journal_mode = OFF;
            PRAGMA synchronous = OFF;
            PRAGMA temp_store = MEMORY;

            CREATE TABLE phrases (
                pinyin TEXT PRIMARY KEY,
                words TEXT NOT NULL
            ) WITHOUT ROWID;

            CREATE TABLE abbreviations (
                acronym TEXT PRIMARY KEY,
                entries TEXT NOT NULL
            ) WITHOUT ROWID;

            CREATE TABLE unigrams (
                word TEXT PRIMARY KEY,
                score INTEGER NOT NULL
            ) WITHOUT ROWID;

            CREATE TABLE bigrams (
                pair TEXT PRIMARY KEY,
                bonus INTEGER NOT NULL
            ) WITHOUT ROWID;

            CREATE TABLE meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            ) WITHOUT ROWID;
            """
        )

        # Insert sorted by PK so B-tree pages are maximally dense
        phrase_count = 0
        phrase_batch = []
        for k in sorted(lexicon.keys()):
            words = [w.replace("\t", " ") for w in lexicon[k] if w]
            if not words:
                continue
            phrase_count += len(words)
            phrase_batch.append((k, "\t".join(words)))
        cur.executemany("INSERT INTO phrases (pinyin, words) VALUES (?, ?);", phrase_batch)

        abbr_batch = [(k, "\n".join(abbr_rows[k])) for k in sorted(abbr_rows.keys())]
        cur.executemany("INSERT INTO abbreviations (acronym, entries) VALUES (?, ?);", abbr_batch)

        uni_batch = [(k, int(unigrams[k])) for k in sorted(unigrams.keys())]
        cur.executemany("INSERT INTO unigrams (word, score) VALUES (?, ?);", uni_batch)

        bi_batch = [(k, int(bigrams[k])) for k in sorted(bigrams.keys())]
        cur.executemany("INSERT INTO bigrams (pair, bonus) VALUES (?, ?);", bi_batch)

        meta_rows = [
            ("schema_version", "1"),
            ("entry_count", str(phrase_count)),
            ("phrase_key_count", str(len(phrase_batch))),
            ("abbr_key_count", str(len(abbr_batch))),
            ("unigram_count", str(len(uni_batch))),
            ("bigram_count", str(len(bi_batch))),
        ]
        cur.executemany("INSERT INTO meta (key, value) VALUES (?, ?);", meta_rows)
        conn.commit()
        cur.execute("PRAGMA journal_mode = DELETE;")
        cur.execute("VACUUM;")
        cur.execute("ANALYZE;")
        conn.commit()
        conn.close()

        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, OUTPUT_SQLITE)
        size_mb = OUTPUT_SQLITE.stat().st_size / (1024 * 1024)
        elapsed = time.perf_counter() - t0
        print(
            f"Built {OUTPUT_SQLITE.name}: {size_mb:.2f} MB in {elapsed:.2f}s | "
            f"phrases={len(phrase_batch)} keys ({phrase_count} words), "
            f"abbrs={len(abbr_batch)}, unigrams={len(uni_batch)}, bigrams={len(bi_batch)}"
        )
    finally:
        if tmp_path.exists():
            tmp_path.unlink(missing_ok=True)


if __name__ == "__main__":
    build_database()
