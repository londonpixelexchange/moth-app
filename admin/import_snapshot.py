#!/usr/bin/env python3
# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Import an aggregate snapshot without altering the collector database."""
import argparse
import json
from pathlib import Path
from store import Store

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--database', type=Path, required=True)
    parser.add_argument('--snapshot', type=Path, required=True)
    args = parser.parse_args()
    if args.snapshot.stat().st_size > 2 * 1024 * 1024:
        parser.error('Snapshot exceeds 2 MiB')
    store = Store(args.database)
    store.initialize()
    store.append(json.loads(args.snapshot.read_text()))
    print('Snapshot imported')
