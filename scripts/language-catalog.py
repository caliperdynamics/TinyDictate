"""Regenerate the signed app's download metadata after reviewing a TinyASR update."""
import gzip
import hashlib
import json
import os
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parent.parent
src = Path(os.environ.get('TINYASR', root.parent / 'tinyasr'))
revision = (root / 'scripts/tinyasr.rev').read_text().strip()


def pinned(name):
    return subprocess.check_output(['git', '-C', src, 'show', revision + ':' + name])


packs = []
for item in json.loads(pinned('models.json')):
    filename = item['model'].split('/')[-1]
    if not filename.endswith('.tzf.gz'):
        continue
    data = pinned('models/' + filename)
    packs.append(dict(id=filename[:-7], version=item['version'], languages=item['languages'],
                      bytes=len(data), archive=hashlib.sha256(data).hexdigest(),
                      digest=hashlib.sha256(gzip.decompress(data)).hexdigest()))
(root / 'Resources/LanguagePacks.json').write_text(json.dumps(
    dict(revision=revision, packs=packs), ensure_ascii=False, indent=2) + '\n')
