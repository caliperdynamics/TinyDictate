# Hinglish transliteration lexicon

Hinglish (Romanized Hindi) dictation in Tiny Dictate — the `hi-Latn`
language code in the Settings → Language menu and `--selftest --lang hi-Latn` —
turns TinyASR's Devanagari output (from the Hindi `hi-mr-ur` model pack) into
natural, readable Latin Hinglish.

The runtime lives in `Sources/HinglishTransliteration.swift`
(`HinglishTransliteration.romanize`); the word tables come from vendored
upstream open-source projects under `scripts/hinglish/upstream/` and are
generated into `Sources/HinglishLexicon.swift`.

These files were ported from Cue's `helper-stt/hinglish/` and
`helper-stt/TinyASRSupport.swift` (same author, GPL-3.0-or-later); only the
transliteration code and data were reused, not Cue's TinyASR C API/worker.

## Upstream projects used

| Project | License | Pinned commit | Upstream files used | What Tiny Dictate uses |
|---|---|---|---|---|
| [OpenHinglish](https://github.com/shankarmishra/openhinglish) | MIT | `0019fe84d1e98c4eaaed6e3a8d21a63b21ab90ea` | `roman_hindi.tsv`, `english_tts.tsv`, `brands.tsv`, `names.tsv` | Devanagari→Roman word spellings (weighted), English/tech loanword spellings reversed to English, brand/name canonical casing |
| [uccharan](https://github.com/cB-Sigma/uccharan) | Apache-2.0 | `07a5136d1aad7685ec8df117e24b37475b944a3d` | `romanized.tsv` | Hand-written common romanised Hindi→Devanagari spellings (gap fill) |
| [LocalWhisper](https://github.com/Sterlites/LocalWhisper) | Apache-2.0 | `54d4fa671d1db5d465ea911970e537f587d8fea4` | `glossary.txt` (rule ported from `HiScriptTransliterator.cs`) | Devanagari tech/brand aliases → canonical form (गिटहब→GitHub, पीआर→PR, एंटीग्रेविटी→Antigravity), canonical ASCII casing (github→GitHub, pr→PR), fallback nasal assimilation (anusvara/chandrabindu before labial प/फ/ब/भ/म → `m`, else `n`) |
| [devanagari-aamhindi](https://github.com/devbali/devanagari-aamhindi) | BSD-2-Clause | `4bd7bf10ab2038026c2d44fb9ac7b83dd316dcfa` | `translit.py` (reference only) | Natural "Aam Hindi" rules ported to Swift: word-final आ/ा→`a`, ई/ी→`i`, ऊ/ू→`u`, terminal ए/े + anusvara → `ein` |

Each project's license text is kept next to its files in
`upstream/<project>/LICENSE`; attribution is also in the repository-root
`THIRD_PARTY_NOTICES.md` and in the generated `HinglishLexicon.swift` header.
The generator pins the SHA-256 of every consumed upstream file (including the
reference-only `translit.py`) and fails loud on drift.

## Evaluated and rejected (not integrated)

- **LIPI / yapper_transliterator** — model weights and the ~47 MB
  `yapper_map` carry CC BY-NC-SA / dataset obligations (non-commercial use,
  share-alike); not compatible with shipping this app.
- **Aksharamukha / Sanscript / indictranslit** — standard scholarly
  transliteration schemes with no natural Hinglish word dictionary; they
  produce mechanical transliteration, not how people type Hinglish.

No code, weights, or data under non-commercial licenses were used.

## Generator

```sh
python3 scripts/hinglish/generate_lexicon.py          # writes Sources/HinglishLexicon.swift
python3 scripts/hinglish/generate_lexicon.py --check  # fails if the Swift file is stale
```

Python standard library only, deterministic output (entries sorted by Unicode
scalar order, fixed header). `build.sh` compiles `Sources/HinglishLexicon.swift`
and `Sources/HinglishTransliteration.swift` into Tiny Dictate directly
(embedded TSV strings, lazily parsed once at runtime into dictionaries — no
extra bundle resources).

### Merge precedence for the Devanagari→Roman map

1. **OpenHinglish `roman_hindi.tsv`** — group by Devanagari, keep the highest
   weight; equal weights → the earliest line in the file wins.
   Selected examples: में→`me` (9500 vs mein 9000), है→`hai`, नहीं→`nahi`,
   पर→`par`, क्या→`kya`, क्यों→`kyun` (a curated manual override restores
   `kyon` at runtime).
2. **uccharan `romanized.tsv`** — add Devanagari entries not already present
   (e.g. कहो→kaho, कृपया→kripya, कैसा→kaisa).
3. **OpenHinglish `english_tts.tsv` reversed** (Devanagari→English) — add
   entries not already present, then force the explicit override
   **सर→sir** (rom_hindi already has सर→sar). Other Hindi collisions keep
   their Hindi spelling: पास→paas, बस→bas, मिनट→minute. New entries include
   ऑफिस→office, मीटिंग→meeting, प्रोजेक्ट→project, टीम→team,
   डेडलाइन→deadline, शेड्यूल→schedule, फ़ाइल→file.
4. **OpenHinglish `brands.tsv` then `names.tsv`** (Devanagari column →
   canonical English column) — add only Devanagari not already present, so
   सपना/दिया/रवि keep their earlier Hindi spellings (sapna/diya/ravi).
   Adds canonical casing: गूगल→Google, ज़ोमैटो→Zomato, पे-टी-एम→Paytm,
   व्हाट्सऐप→WhatsApp, etc.
5. **LocalWhisper `glossary.txt`** — alias rules `variant -> Canonical`
   whose left side contains Devanagari set/override `map[variant] =
   Canonical` (21 variants, e.g. गिटहब→GitHub, पीआर→PR,
   एंटीग्रेविटी→Antigravity, चैटजीपीटी→ChatGPT; multi-word variants such as
   क्लॉड कोड→Claude Code are included in the map but the runtime looks up
   single tokens only). Plain canonical terms and all single-token ASCII
   alias targets containing an uppercase letter populate the canonical-casing
   map (`canonicalCasingTSV`): antigravity→Antigravity, api→API,
   chatgpt→ChatGPT, ci→CI, claude→Claude, cli→CLI, codex→Codex,
   copilot→Copilot, cursor→Cursor, gemini→Gemini, github→GitHub, grok→Grok,
   groq→Groq, groqwhisper→GroqWhisper, localwhisper→LocalWhisper,
   openai→OpenAI, perplexity→Perplexity, powershell→PowerShell, pr→PR,
   windsurf→Windsurf.

### Generator output counts (current pinned inputs)

| Source | Entries inserted | Skipped (already present) |
|---|---:|---:|
| `openhinglish/roman_hindi.tsv` | 473 | — |
| `uccharan/romanized.tsv` | 86 | 284 |
| `openhinglish/english_tts.tsv` | 260 | 5 |
| `openhinglish/brands.tsv` | 98 | 1 |
| `openhinglish/names.tsv` | 201 | 3 |
| `localwhisper/glossary.txt` | 21 Devanagari alias overrides | 16 plain terms, 12 ASCII aliases also processed for metadata |
| **Total `overridesTSV`** | **1,139** | |
| **Total `canonicalCasingTSV`** | **20** | |

## Runtime lookup (`Sources/HinglishTransliteration.swift`)

Per whitespace-delimited token (surrounding punctuation stripped and
re-attached, danda→`.`, whitespace preserved):

1. curated manual `hinglishWordOverrides` (highest priority; also covers
   gaps and keeps fixture spellings such as यह→yah, हमें→hamein,
   होंगे→honge, मैंने→maine, भारत→bharat, महान→mahan, इंतज़ार/इंतजार→intezaar,
   बताएं→bataein, करें→karein);
2. generated `HinglishLexicon.overrides` (lazily parsed once from the
   embedded TSV; exact core match — Swift string equality/hashing handles
   precomposed vs combining nukta forms);
3. fallback transliteration: coalescing (`aa`+`i/ee`→`ai`), final-schwa
   deletion, LocalWhisper nasal assimilation (`m` before labials प/फ/ब/भ/म,
   else `n`), and Aam Hindi terminal vowels (final `aa`→`a`, `ee`→`i`,
   `oo`→`u`, `en`→`ein`); internal `aa` is kept (तापमान→taapmaan).

After the override/fallback, an output core that is ASCII letters is mapped
through `HinglishLexicon.canonicalCasing` (github→GitHub, pr→PR, claude→Claude)
— this also applies to Latin tokens inside a mixed-script sentence. Pure-Latin
input (no Devanagari at all) is returned byte-for-byte unchanged, so casing is
never forced in English text. Hindi (`--language hindi`) and Auto output never
call the romanizer.

## Example improvements (sample sentences, before → after)

| Devanagari input | Before | After |
|---|---|---|
| मैं आज ऑफिस जा रहा हूँ. | `main aaj ophis jaa raha hoon.` | `main aaj office ja raha hoon.` |
| हमें कल का शेड्यूल भेज दो. | `hamein kal kaa shedyool bhej do.` | `hamein kal ka schedule bhej do.` |
| गिटहब पर पुश करो और पीआर खोलो. | `gitahab par push karo aur peeaar kholo.` | `GitHub par push karo aur PR kholo.` |
| एंटीग्रेविटी खोलो. | `enteegrevitee kholo.` | `Antigravity kholo.` |
| मैंने कहा कि भारत महान है | `mainne kahaa ki bhaarat mahaan hai` | `maine kaha ki bharat mahan hai` |
| कृपया फ़ाइल सेव करें और फिर मुझे बताएं। | `kripayaa file sev karen aur phir mujhe bataaen.` | `kripya file save karein aur phir mujhe bataein.` |
| टीम को मैसेज भेजो कि डेडलाइन कल है। | `teem ko message bhejo ki dedalain kal hai.` | `team ko message bhejo ki deadline kal hai.` |
| नमस्ते दुनिया | `namaste duniyaa` | `namaste duniya` |
| आप कैसे हैं | `aap kaise hain` (unchanged) | `aap kaise hain` |
| मुझे थोड़ा इंतज़ार करना है. | `mujhe thoda intazaar karna hai.` | `mujhe thoda intezaar karna hai.` |

Rare unlisted fallback words exercise the ported rules:
`कंपन → kampan` (labial nasal), `कंटक → kantak` (non-labial nasal),
`हवा → hava`, `नदी → nadi`, `जादू → jaadu`, `बोलें → bolein`.
