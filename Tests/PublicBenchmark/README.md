# Public English ASR evaluation

Run from the repository root after building the app. The benchmark uses the
app’s TinyASR library and models with beam 16 and four threads. Each clip is
decoded once without hints, microphone capture, live streaming or paste.
It reads no personal preferences. The resulting JSONL includes transcripts.
Keep private audio and transcripts local.

The runner measures plain recognition only.
Use a separate BENCH_DIR for each build to preserve earlier results.

Use a JSON array with one object per clip. Supply a unique id within its
category, an audio file path relative to the manifest, an English reference,
a category and language "en". See the benchmark section of the project README.
With no arguments, run.sh uses the three existing local public manifests.
The datasets are not shipped with this repository.

```sh
Tests/PublicBenchmark/run.sh path/to/manifest.json [more-manifests.json ...]
```

To include the complete Trelis test split, use the following commands.
The Parquet conversion requires DuckDB. The runner itself uses Swift and Python 3.

```sh
mkdir -p build/real-asr
curl -fLsS https://huggingface.co/datasets/Trelis/ai-terms-public/resolve/915efc056342fe4566e07b88b909b17acb9bb479/data/test-00000-of-00001.parquet -o build/real-asr/ai.parquet
uv run --no-project --with duckdb python Tests/PublicBenchmark/trelis.py
Tests/PublicBenchmark/run.sh build/public-bench/cv/manifest-300.json \
    build/public-bench/librispeech/manifest-300.json \
    build/public-bench/fleurs/en_us/manifest-250.json build/real-asr/trelis.json
```

The runner overwrites paired.jsonl and summary.csv in BENCH_DIR (default build/real-asr). Results
contain hypotheses. Keep them local when testing private audio. To aggregate
one or more completed output files, run
`python3 Tests/PublicBenchmark/report.py build/real-asr/paired.jsonl`
with any additional JSONL paths appended. WER and CER are summed edit
distances divided by total reference words or characters. Lower is better.
The scorer uses the project's number expansion, lowercasing, punctuation
splitting and o'clock filter. CER omits spaces. These sample results use project-specific normalization.

## Data used in the local comparison

- [LibriSpeech](https://www.openslr.org/12), Panayotov et al., test-clean subset, 300 recordings.
- [FLEURS](https://huggingface.co/datasets/google/fleurs), Conneau et al., en_us test subset, 250 recordings.
- Common Voice English v21, Indian accent training subset, 300 recordings.
  This is a diagnostic sample only. Its source archive is cv-indian-train-00000.parquet.
- [Trelis AI Terms](https://huggingface.co/datasets/Trelis/ai-terms-public), Ronan McGovern,
  CC BY 4.0, complete 12-clip test split, one speaker. Audio extracted unchanged.

The three local manifest SHA-256 values in the order used by run.sh are
```
38a9cc85cc624d3b42f066fc32a504a56bdfa52ba52ac68cc10e8a7db6072621  cv/manifest-300.json
f83d08e1ece325b8d96a16015b50eb75a93c1e194ebe56df614fd6aff9b619f5  librispeech/manifest-300.json
ef65a01d0fcb98c100bf90415a546cbf84084082c9fe4dd7aca17d78e70cb42e  fleurs/en_us/manifest-250.json
```

For a supplementary term check, run
`python3 Tests/PublicBenchmark/entities.py build/real-asr/paired.jsonl`
on output containing Trelis. This counts complete contiguous matches of each
annotated term in its clip, capped at the number of annotated occurrences.
Matching ignores case and splits on punctuation. This diagnostic measures exact matches.

## Indian English sample

Test speech is from [Voice Arena Monsoon en-IN](https://huggingface.co/datasets/VoiceArena/MonsoonASR-Open-ASR-leaderboard-en-IN),
CC BY 4.0. The test is a speaker sample of the first test shard. It is not a
leaderboard submission. The preparation script verifies the test shard hash and requires DuckDB and Python 3.11+.

```sh
mkdir -p build/india build/public-bench/cv
curl -fLsS https://huggingface.co/datasets/VoiceArena/MonsoonASR-Open-ASR-leaderboard-en-IN/resolve/bc1da7b42ef6e2853123c97bf6d22067e4802d11/data/test-00000-of-00004.parquet -o build/india/monsoon-0.parquet
uv run --no-project --python 3.13 --with duckdb python Tests/PublicBenchmark/india.py
BENCH_DIR=build/india Tests/PublicBenchmark/run.sh build/india/manifest.json
```

The sample uses one recording per speaker. Hashing clip and speaker IDs
selects 300 clips independently of transcript content.
