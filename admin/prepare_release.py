#!/usr/bin/env python3
# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Prepare a deterministic local dashboard archive without deploying it."""
import argparse
import hashlib
import io
import json
import tarfile
from pathlib import Path

FILES = ('server.py', 'store.py', 'import_snapshot.py', 'sync.py', 'collector.py', 'webhook.py', 'README.md',
         'static/index.html', 'static/app.js', 'static/style.css',
         'static/IBMPlexSans-Variable.woff2', 'static/IBM-Plex-Sans-OFL.txt',
         'deploy/Caddyfile.example', 'deploy/caddy-admin.conf', 'deploy/moth-admin.service', 'deploy/moth-admin-sync.service',
         'deploy/moth-admin-sync.timer')


def prepare(output):
    root = Path(__file__).resolve().parent
    content = {name: (root / name).read_bytes() for name in FILES}
    content['LICENSE'] = (root.parent / 'LICENSE').read_bytes()
    manifest = {name: hashlib.sha256(data).hexdigest() for name, data in content.items()}
    content['manifest.json'] = (json.dumps(manifest, sort_keys=True, indent=2) + '\n').encode()
    # Exclusive creation avoids overwriting an earlier review artifact.
    with output.open('xb') as destination:
        with tarfile.open(fileobj=destination, mode='w') as archive:
            for name, data in sorted(content.items()):
                info = tarfile.TarInfo(name)
                info.size = len(data)
                info.mode = 0o644
                info.mtime = 0
                archive.addfile(info, io.BytesIO(data))
    return hashlib.sha256(output.read_bytes()).hexdigest()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    print('Prepared local dashboard archive')
    print('SHA-256: ' + prepare(args.output))
