"""Count exact normalized Trelis annotations recovered within each clip."""
from collections import Counter
import json
from pathlib import Path
import re
import sys


def tokens(text):
    return tuple(re.findall(r'[a-z0-9]+', text.lower()))


def count(phrase, transcript):
    return sum(transcript[i:i+len(phrase)] == phrase for i in range(len(transcript)-len(phrase)+1))


def main(path):
    base = Path('build/real-asr')
    data = {r['id']: r for r in json.loads((base/'trelis.json').read_text())}
    rows = [json.loads(line) for line in path.read_text().splitlines()]
    rows = [r for r in rows if r['category'] == 'trelis-ai-terms']
    assert len(rows) == len(data) == 12 and {r['id'] for r in rows} == set(data)
    totals = Counter()
    for row in rows:
        item = data[row['id']]
        annotations = Counter(tokens(e['text']) for e in item['entities'])
        for phrase, n in annotations.items():
            assert phrase and count(phrase, tokens(item['reference'])) >= n, (row['id'], phrase)
            totals.update(annotations=n, plain=min(n, count(phrase, tokens(row['plain']['text']))))
    print('all', dict(totals))


if __name__ == '__main__':
    main(Path(sys.argv[1]))
