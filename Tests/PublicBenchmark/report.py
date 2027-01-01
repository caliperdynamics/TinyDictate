"""Aggregate aligned results. Usage: python3 report.py paired.jsonl [more.jsonl ...]"""
import csv
from collections import defaultdict
from pathlib import Path
from statistics import mean, median
import json
import math
import sys

modes = ('plain',)


def metrics(name, rows):
    n = len(rows)
    result = dict(dataset=name, clips=n, seconds=round(sum(r['seconds'] for r in rows), 2),
                  words=sum(r['words'] for r in rows), chars=sum(r['chars'] for r in rows))
    for mode in modes:
        scores = [r[mode] for r in rows]
        times = sorted(s['ms'] for s in scores)
        errors = sum(s['errors'] for s in scores)
        result.update({
            mode+'_errors': errors,
            mode+'_wer': round(100 * errors / result['words'], 4),
            mode+'_cer': round(100 * sum(s['charErrors'] for s in scores) / result['chars'], 4),
            mode+'_perfect': sum(s['errors'] == 0 for s in scores),
            mode+'_mean_ms': round(mean(times), 1),
            mode+'_median_ms': round(median(times), 1),
            mode+'_p95_ms': round(times[math.ceil(.95 * n)-1], 1),
            mode+'_rtf': round(sum(times)/1000/result['seconds'], 4)
        })
    return result


def main(paths, output=None):
    grouped = defaultdict(list)
    seen = set()
    for path in paths:
        for line in path.read_text().splitlines():
            row = json.loads(line)
            key = row['category'], row['id']
            if key in seen:
                raise ValueError(f'Duplicate clip {key}')
            seen.add(key)
            grouped[row['category']].append(row)
    if not seen:
        raise ValueError("No recordings scored")
    general = [r for category in ('commonvoice-indian-v21','librispeech-test-clean','fleurs-en')
               for r in grouped.get(category, [])]
    results = [metrics(name, rows) for name, rows in grouped.items()]
    if general and len(general) > max(len(rows) for rows in grouped.values()):
        results.append(metrics('general', general))
    if len(grouped) > 1 and len(general) != len(seen):
        results.append(metrics('all', sum(grouped.values(), [])))
    with (output or paths[0].parent / 'summary.csv').open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=results[0].keys())
        writer.writeheader()
        writer.writerows(results)
    print('Dataset                 clips   WER     CER     mean ms   p95 ms')
    for r in results:
        print(f"{r['dataset']:23} {r['clips']:5} {r['plain_wer']:6.2f} {r['plain_cer']:6.2f}"
              f" {r['plain_mean_ms']:9.1f} {r['plain_p95_ms']:8.1f}")


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument('paths', type=Path, nargs='+')
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    main(args.paths, args.output)
