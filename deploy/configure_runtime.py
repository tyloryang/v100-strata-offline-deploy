#!/usr/bin/env python3
"""Create the 262144-context Compose config from the unpacked offline bundle."""
import argparse
import json
import os
import secrets
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--source', type=Path, default=Path('/data/strata-v100-runtime/config-mtp.json'))
parser.add_argument('--output', type=Path, default=Path('/data/strata-v100-runtime/config-compose.json'))
args = parser.parse_args()
data = json.loads(args.source.read_text(encoding='utf-8'))
values = data.get('args')
if not isinstance(values, list) or values.count('--max-context') != 1:
    raise SystemExit('Expected exactly one --max-context in source configuration')
index = values.index('--max-context')
if index + 1 >= len(values):
    raise SystemExit('Missing --max-context value')
values[index + 1] = '262144'
data['host'] = '0.0.0.0'
data['port'] = 8800
data['gpu'] = 0
data['parallel'] = 1
data['api_key'] = secrets.token_urlsafe(32)
flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
fd = os.open(args.output, flags, 0o600)
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write('\n')
except Exception:
    try:
        args.output.unlink()
    except FileNotFoundError:
        pass
    raise
print('Created private configuration; the API key is stored in its api_key field.')
