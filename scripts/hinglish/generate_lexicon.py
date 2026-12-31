#!/usr/bin/env python3
"""Generate Sources/HinglishLexicon.swift from the vendored Hinglish
transliteration lexicons under scripts/hinglish/upstream/.

Usage:
    python3 scripts/hinglish/generate_lexicon.py          # write the Swift file
    python3 scripts/hinglish/generate_lexicon.py --check  # verify it is up to date

Python standard library only; deterministic output (entries sorted by Unicode
scalar order, fixed header). The script verifies the SHA-256 of every consumed
upstream file against the pinned hashes below and fails loud on any drift.

Upstream sources (pinned commits; licenses in scripts/hinglish/upstream/*/LICENSE):
  - OpenHinglish (MIT)       https://github.com/shankarmishra/openhinglish
                             commit 0019fe84d1e98c4eaaed6e3a8d21a63b21ab90ea
  - uccharan (Apache-2.0)    https://github.com/cB-Sigma/uccharan
                             commit 07a5136d1aad7685ec8df117e24b37475b944a3d
  - LocalWhisper (Apache-2.0) https://github.com/Sterlites/LocalWhisper
                             commit 54d4fa671d1db5d465ea911970e537f587d8fea4
  - devanagari-aamhindi (BSD-2-Clause) https://github.com/devbali/devanagari-aamhindi
                             commit 4bd7bf10ab2038026c2d44fb9ac7b83dd316dcfa
                             (reference only: translit.py hash-pinned here; its
                             nasal + terminal-vowel rules are ported in Swift,
                             no code/table is parsed or copied into the lexicon)

Merge precedence for the Devanagari -> Roman map (later steps only fill gaps
unless explicitly noted):
  1. OpenHinglish roman_hindi.tsv: group by Devanagari column, keep the
     highest weight; on equal weight the earliest line in the file wins.
  2. uccharan romanized.tsv: add Devanagari entries not already present.
  3. OpenHinglish english_tts.tsv, reversed (Devanagari -> English): add
     entries not already present, then force the explicit override
     सर -> sir (roman_hindi has सर -> sar; पास/बस/मिनट keep their Hindi
     spellings paas/bas/minute).
  4. OpenHinglish brands.tsv then names.tsv (Devanagari column -> canonical
     English column): add only Devanagari not already present (so
     सपना/दिया/रवि keep their earlier Hindi spellings).
  5. LocalWhisper glossary.txt alias rules (`variant -> Canonical`) whose
     left side contains Devanagari: set/override map[variant] = Canonical
     (e.g. गिटहब -> GitHub, पीआर -> PR, एंटीग्रेविटी -> Antigravity).
     Plain canonical terms and ASCII alias targets containing an uppercase
     ASCII letter contribute to canonicalCasingTSV (single-token ASCII-letter
     keys only, lowercased -> canonical, e.g. github -> GitHub, pr -> PR).
"""

import hashlib
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
UPSTREAM = os.path.join(HERE, "upstream")
OUT_PATH = os.path.normpath(os.path.join(HERE, "..", "..", "Sources", "HinglishLexicon.swift"))

UPSTREAM_PROVENANCE = [
    ("OpenHinglish", "MIT", "https://github.com/shankarmishra/openhinglish",
     "0019fe84d1e98c4eaaed6e3a8d21a63b21ab90ea"),
    ("uccharan", "Apache-2.0", "https://github.com/cB-Sigma/uccharan",
     "07a5136d1aad7685ec8df117e24b37475b944a3d"),
    ("LocalWhisper", "Apache-2.0", "https://github.com/Sterlites/LocalWhisper",
     "54d4fa671d1db5d465ea911970e537f587d8fea4"),
    ("devanagari-aamhindi", "BSD-2-Clause", "https://github.com/devbali/devanagari-aamhindi",
     "4bd7bf10ab2038026c2d44fb9ac7b83dd316dcfa"),
]

# Pinned SHA-256 of every upstream file read (or referenced) by this generator.
PINNED_SHA256 = {
    "openhinglish/roman_hindi.tsv":
        "babe9213c09bce051e7721ea2d69d4b4604f54a12f62aa4b8eff6f08f7a2e6fc",
    "openhinglish/english_tts.tsv":
        "ef573df5f4e72a56d08aeb6e2aaa4120e013961a278dc363cda0bfb24978d980",
    "openhinglish/brands.tsv":
        "976ebda42c20841b916b4bec4456ca736fd3ef3e90d28e23a116966738575532",
    "openhinglish/names.tsv":
        "7277ae398a3c79cae5467507bf7d740474e8b08043a04c6dc1f4d9127e2af708",
    "uccharan/romanized.tsv":
        "3e16711635e6142b04f24d8d93f14347498566ac99e79654ae0c6f909263df2a",
    "localwhisper/glossary.txt":
        "913991a69c8a9df62a9498fa520a7bc2032b181b92d4a36d274bc73fae01e24f",
    "devanagari-aamhindi/translit.py":
        "cdda0f4a3a2694ec0df1aa53adbfe2cb1d8143386a50f946e4b98bf8d26b3d16",
}

# Explicit overrides applied on top of the upstream tables (documented above).
EXPLICIT_OVERRIDES = {
    "सर": "sir",
}


def die(message):
    sys.stderr.write("generate_lexicon: ERROR: %s\n" % message)
    raise SystemExit(1)


def read_verified(rel_path):
    """Read an upstream file as UTF-8 text after checking its pinned SHA-256."""
    full = os.path.join(UPSTREAM, rel_path)
    try:
        with open(full, "rb") as handle:
            raw = handle.read()
    except OSError as error:
        die("cannot read upstream file %s: %s" % (rel_path, error))
    digest = hashlib.sha256(raw).hexdigest()
    expected = PINNED_SHA256.get(rel_path)
    if expected is None:
        die("no pinned SHA-256 for %s" % rel_path)
    if digest != expected:
        die("sha256 mismatch for %s: got %s, expected %s" % (rel_path, digest, expected))
    return raw.decode("utf-8"), digest


def data_rows(text):
    """Yield (1-based line number, raw line) for non-empty, non-comment lines."""
    rows = []
    for number, raw in enumerate(text.splitlines(), 1):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        rows.append((number, raw))
    return rows


def has_devanagari(text):
    return any(0x0900 <= ord(ch) <= 0x097F for ch in text)


def scalar_key(text):
    """Unicode scalar order (matches Swift String < and Python str ordering)."""
    return tuple(ord(ch) for ch in text)


def parse_tsv(text, rel_path, expected_columns):
    rows = []
    for number, raw in data_rows(text):
        parts = raw.split("\t")
        if len(parts) != expected_columns:
            die("%s:%d: expected %d tab-separated columns, got %d"
                % (rel_path, number, expected_columns, len(parts)))
        if any(part == "" for part in parts):
            die("%s:%d: empty field" % (rel_path, number))
        rows.append((number, parts))
    return rows


def build():
    counts = {}
    skipped = {}
    hashes = {}

    # 1. OpenHinglish roman_hindi.tsv: highest weight wins; tie -> earliest line.
    text, hashes["openhinglish/roman_hindi.tsv"] = read_verified("openhinglish/roman_hindi.tsv")
    best = {}  # dev -> (weight, line_number, roman)
    for number, parts in parse_tsv(text, "openhinglish/roman_hindi.tsv", 3):
        roman, dev, weight_raw = parts
        try:
            weight = float(weight_raw)
        except ValueError:
            die("openhinglish/roman_hindi.tsv:%d: bad weight %r" % (number, weight_raw))
        current = best.get(dev)
        if current is None or weight > current[0] or (weight == current[0] and number < current[1]):
            best[dev] = (weight, number, roman)
    lex = {}
    for dev, (_weight, _number, roman) in best.items():
        lex[dev] = [roman, "openhinglish/roman_hindi.tsv"]
    counts["openhinglish/roman_hindi.tsv"] = len(best)

    # 2. uccharan romanized.tsv: fill Devanagari gaps only.
    text, hashes["uccharan/romanized.tsv"] = read_verified("uccharan/romanized.tsv")
    added = 0
    skipped_count = 0
    for _number, parts in parse_tsv(text, "uccharan/romanized.tsv", 2):
        roman, dev = parts
        if dev in lex:
            skipped_count += 1
            continue
        lex[dev] = [roman, "uccharan/romanized.tsv"]
        added += 1
    counts["uccharan/romanized.tsv"] = added
    skipped["uccharan/romanized.tsv"] = skipped_count

    # 3. OpenHinglish english_tts.tsv reversed: fill gaps, then explicit override.
    text, hashes["openhinglish/english_tts.tsv"] = read_verified("openhinglish/english_tts.tsv")
    added = 0
    skipped_count = 0
    for _number, parts in parse_tsv(text, "openhinglish/english_tts.tsv", 2):
        english, dev = parts
        if dev in lex:
            skipped_count += 1
            continue
        lex[dev] = [english, "openhinglish/english_tts.tsv"]
        added += 1
    counts["openhinglish/english_tts.tsv"] = added
    skipped["openhinglish/english_tts.tsv"] = skipped_count
    for dev, value in EXPLICIT_OVERRIDES.items():
        lex[dev] = [value, "explicit override"]

    # 4. OpenHinglish brands.tsv then names.tsv: Devanagari -> canonical English.
    for rel_path in ("openhinglish/brands.tsv", "openhinglish/names.tsv"):
        text, hashes[rel_path] = read_verified(rel_path)
        added = 0
        skipped_count = 0
        for _number, parts in parse_tsv(text, rel_path, 3):
            _roman, canonical, dev = parts
            if dev in lex:
                skipped_count += 1
                continue
            lex[dev] = [canonical, rel_path]
            added += 1
        counts[rel_path] = added
        skipped[rel_path] = skipped_count

    # 5. LocalWhisper glossary.txt: Devanagari aliases override the map;
    #    plain canonical terms + ASCII alias targets feed canonical casing.
    glossary_text, hashes["localwhisper/glossary.txt"] = read_verified("localwhisper/glossary.txt")
    casing = {}
    glossary_overrides = 0
    glossary_plain = 0
    glossary_ascii_aliases = 0

    def add_casing(token):
        # Single-token ASCII-letter canonical terms containing an uppercase letter.
        if not token or any(ch.isspace() for ch in token):
            return
        if not token.isascii() or not token.isalpha():
            return
        if not any("A" <= ch <= "Z" for ch in token):
            return
        key = token.lower()
        if key not in casing:
            casing[key] = token

    for _number, raw in data_rows(glossary_text):
        line = raw.strip()
        if "->" in line:
            left, right = [part.strip() for part in line.split("->", 1)]
            if not left or not right:
                die("localwhisper/glossary.txt: malformed alias line %r" % line)
            if has_devanagari(left):
                lex[left] = [right, "localwhisper/glossary.txt"]
                glossary_overrides += 1
            else:
                glossary_ascii_aliases += 1
            # Every alias target (ASCII or Devanagari variant, e.g.
            # पीआर -> PR, एपीआई -> API) can contribute canonical casing when it
            # is a single-token ASCII term with an uppercase letter.
            add_casing(right)
        else:
            glossary_plain += 1
            add_casing(line)
    counts["localwhisper/glossary.txt"] = glossary_overrides
    # translit.py is reference-only; verify its pinned hash for provenance.
    _ref_text, hashes["devanagari-aamhindi/translit.py"] = read_verified(
        "devanagari-aamhindi/translit.py")

    overrides = {dev: value for dev, (value, _source) in lex.items()}
    override_lines = ["%s\t%s" % (dev, overrides[dev])
                      for dev in sorted(overrides, key=scalar_key)]
    casing_lines = ["%s\t%s" % (key, casing[key])
                    for key in sorted(casing, key=scalar_key)]

    for label, lines in (("overrides", override_lines), ("canonicalCasing", casing_lines)):
        for line in lines:
            if "\\#(" in line or '"""#' in line:
                die("%s entry would terminate/interpolate the Swift raw string: %r"
                    % (label, line))

    stats = {
        "counts": counts,
        "skipped": skipped,
        "total": len(overrides),
        "casing": len(casing),
        "glossary_overrides": glossary_overrides,
        "glossary_plain": glossary_plain,
        "glossary_ascii_aliases": glossary_ascii_aliases,
        "hashes": hashes,
    }
    return override_lines, casing_lines, stats


def render_swift(override_lines, casing_lines, stats):
    counts = stats["counts"]
    skipped = stats["skipped"]
    hashes = stats["hashes"]
    lines = []
    add = lines.append
    add("// HinglishLexicon.swift")
    add("// AUTO-GENERATED by scripts/hinglish/generate_lexicon.py — DO NOT EDIT BY HAND.")
    add("// Regenerate: python3 scripts/hinglish/generate_lexicon.py")
    add("// Verify up to date: python3 scripts/hinglish/generate_lexicon.py --check")
    add("//")
    add("// Hinglish (Devanagari -> Latin) word lexicon for explicit Hinglish mode,")
    add("// merged from vendored upstream open-source projects under")
    add("// scripts/hinglish/upstream/ (licenses in each project's LICENSE):")
    for name, license_name, url, commit in UPSTREAM_PROVENANCE:
        add("//   - %s — %s — %s @ %s" % (name, license_name, url, commit))
    add("//")
    add("// Upstream files consumed (pinned SHA-256; generator verifies each):")
    for rel_path in sorted(hashes):
        add("//   %s  %s" % (hashes[rel_path], rel_path))
    add("// devanagari-aamhindi/translit.py is reference-only: its nasal")
    add("// assimilation + terminal-vowel rules are ported in HinglishTransliteration.swift;")
    add("// nothing from it is embedded in this file.")
    add("//")
    add("// Merge precedence for overridesTSV (later steps only fill gaps unless noted):")
    add("//   1. OpenHinglish roman_hindi.tsv: group by Devanagari, highest weight;")
    add("//      equal weights -> earliest line in the file wins.")
    add("//   2. uccharan romanized.tsv: Devanagari not already present.")
    add("//   3. OpenHinglish english_tts.tsv reversed: Devanagari not already present;")
    add("//      explicit override सर -> sir (पास/बस/मिनट keep paas/bas/minute).")
    add("//   4. OpenHinglish brands.tsv then names.tsv (Devanagari -> canonical English):")
    add("//      only Devanagari not already present (सपना/दिया/रवि keep earlier spellings).")
    add("//   5. LocalWhisper glossary.txt: Devanagari variants set/override")
    add("//      map[variant] = Canonical. Plain canonical terms and ASCII alias targets")
    add("//      with an uppercase letter feed canonicalCasingTSV (single-token")
    add("//      ASCII-letter keys only, lowercased -> canonical).")
    add("//")
    add("// Counts by source (entries inserted; skipped = already present):")
    add("//   openhinglish/roman_hindi.tsv  +%d" % counts["openhinglish/roman_hindi.tsv"])
    add("//   uccharan/romanized.tsv        +%d (skipped %d)" % (
        counts["uccharan/romanized.tsv"], skipped["uccharan/romanized.tsv"]))
    add("//   openhinglish/english_tts.tsv  +%d (skipped %d; explicit override सर -> sir)" % (
        counts["openhinglish/english_tts.tsv"], skipped["openhinglish/english_tts.tsv"]))
    add("//   openhinglish/brands.tsv       +%d (skipped %d)" % (
        counts["openhinglish/brands.tsv"], skipped["openhinglish/brands.tsv"]))
    add("//   openhinglish/names.tsv        +%d (skipped %d)" % (
        counts["openhinglish/names.tsv"], skipped["openhinglish/names.tsv"]))
    add("//   localwhisper/glossary.txt     %d Devanagari alias overrides (%d plain terms, %d ASCII aliases)" % (
        stats["glossary_overrides"], stats["glossary_plain"], stats["glossary_ascii_aliases"]))
    add("// Total overrides: %d (sorted by Unicode scalar order)" % stats["total"])
    add("// Total canonicalCasing entries: %d (sorted by Unicode scalar order)" % stats["casing"])
    add("//")
    add("// Runtime precedence in HinglishTransliteration.swift: manual overrides (curated)")
    add("// > these generated overrides > fallback transliteration; canonicalCasing")
    add("// is applied to ASCII-letter word cores after override/fallback (never to")
    add("// pure-Latin input, which is returned byte-for-byte unchanged).")
    add("")
    add("enum HinglishLexicon {")
    add("    /// Devanagari word -> Hinglish/English replacement, one `key\\tvalue` per line.")
    add("    static let overridesTSV: String = #\"\"\"")
    lines.extend(override_lines)
    add("\"\"\"#")
    add("")
    add("    /// Lowercased ASCII token -> canonical mixed-case spelling, one `key\\tvalue` per line.")
    add("    static let canonicalCasingTSV: String = #\"\"\"")
    lines.extend(casing_lines)
    add("\"\"\"#")
    add("")
    add("    /// Lazily parsed once on first Hinglish override lookup.")
    add("    static let overrides: [String: String] = parseTSV(overridesTSV)")
    add("    /// Lazily parsed once on first Hinglish canonical-casing lookup.")
    add("    static let canonicalCasing: [String: String] = parseTSV(canonicalCasingTSV)")
    add("")
    add("    private static func parseTSV(_ tsv: String) -> [String: String] {")
    add("        var out: [String: String] = [:]")
    add("        for line in tsv.split(separator: \"\\n\", omittingEmptySubsequences: true) {")
    add("            guard let tab = line.firstIndex(of: \"\\t\") else { continue }")
    add("            let key = String(line[..<tab])")
    add("            let value = String(line[line.index(after: tab)...])")
    add("            if !key.isEmpty, !value.isEmpty { out[key] = value }")
    add("        }")
    add("        return out")
    add("    }")
    add("}")
    return "\n".join(lines) + "\n"


def main():
    check_only = False
    args = sys.argv[1:]
    if args == ["--check"]:
        check_only = True
    elif args:
        die("usage: generate_lexicon.py [--check]")

    override_lines, casing_lines, stats = build()
    swift = render_swift(override_lines, casing_lines, stats)

    if check_only:
        try:
            with open(OUT_PATH, "r", encoding="utf-8") as handle:
                existing = handle.read()
        except OSError as error:
            die("cannot read %s: %s" % (OUT_PATH, error))
        if existing != swift:
            die("%s is out of date; run generate_lexicon.py" % OUT_PATH)
        print("HinglishLexicon.swift is up to date")
    else:
        with open(OUT_PATH, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(swift)

    counts = stats["counts"]
    print("counts by source (entries inserted):")
    for key in ("openhinglish/roman_hindi.tsv", "uccharan/romanized.tsv",
                "openhinglish/english_tts.tsv", "openhinglish/brands.tsv",
                "openhinglish/names.tsv", "localwhisper/glossary.txt"):
        extra = ""
        if key in stats["skipped"]:
            extra = " (skipped %d already present)" % stats["skipped"][key]
        if key == "localwhisper/glossary.txt":
            extra = " (%d plain terms, %d ASCII aliases)" % (
                stats["glossary_plain"], stats["glossary_ascii_aliases"])
        print("  %-32s +%d%s" % (key, counts[key], extra))
    print("total overrides: %d" % stats["total"])
    print("canonicalCasing entries: %d" % stats["casing"])
    print("wrote %s" % OUT_PATH)


if __name__ == "__main__":
    main()
