"""Prepare a reproducible Indian English comparison."""
from pathlib import Path
import hashlib
import json
import duckdb

root = Path('build/india')
test = root / 'monsoon-0.parquet'
assert hashlib.file_digest(test.open('rb'), 'sha256').hexdigest() == '846016798db9c9da90bcb363a42fabfd337151bdbd24a7e22c01e2adbe285ff7'
# Sample speakers by hash and one clip per speaker by a separate hash, independent of text.
rows = duckdb.sql(f"""
    SELECT audio.bytes, text, speaker_id, native_state, audio_length_s FROM '{test}'
    QUALIFY row_number() OVER (PARTITION BY speaker_id ORDER BY sha256('clip:' || id)) = 1
    ORDER BY sha256('speaker:' || CAST(speaker_id AS VARCHAR)) LIMIT 300
""").fetchall()
assert len(set(r[2] for r in rows)) == 300
manifest = []
for i, (data, text, _, _, _) in enumerate(rows):
    assert data[:4] == b'RIFF' and text.strip()
    uid = f'monsoon-{i:03}'
    (root / (uid + '.wav')).write_bytes(data)
    manifest.append(dict(id=uid, category='monsoon-en-in', language='en', audio=uid+'.wav', reference=text))
(root / 'manifest.json').write_text(json.dumps(manifest, indent=2))
print('Clips',len(rows),'native state labels', len(set(r[3] for r in rows)), 'seconds',sum(r[4] for r in rows))
