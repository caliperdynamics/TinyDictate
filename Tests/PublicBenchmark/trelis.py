"""Extract Trelis/ai-terms-public (Ronan McGovern, CC BY 4.0) into an English manifest."""
import hashlib
import json
from pathlib import Path
import duckdb

base = Path('build/real-asr')
source = base / 'ai.parquet'
if hashlib.sha256(source.read_bytes()).hexdigest() != 'fa0cc5c03e4772afb7a92478fbf36d270ca199c66753030a48f2a36afad9bd1a':
    raise ValueError('Unexpected Trelis dataset revision')
rows = duckdb.sql("SELECT audio.bytes, text, entities FROM 'build/real-asr/ai.parquet'").fetchall()
manifest = []
for i, (audio, ref, entities) in enumerate(rows):
    label = f'trelis-{i:02}'
    ext = {b'RIFF': '.wav', b'fLaC': '.flac'}[audio[:4]]
    (base / (label+ext)).write_bytes(audio)
    manifest.append(dict(id=label, audio=label+ext, reference=ref, category='trelis-ai-terms', language='en',
                         entities=json.loads(entities)))
(base / 'trelis.json').write_text(json.dumps(manifest, indent=2))
