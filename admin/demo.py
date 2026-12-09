#!/usr/bin/env python3
# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Create a new, synthetic dashboard database for local UI validation."""
import argparse
import datetime as dt
from pathlib import Path
from store import Store, UTC, iso

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--database', type=Path, required=True)
    args = parser.parse_args()
    if args.database.exists():
        parser.error('Demo database must not already exist')
    store = Store(args.database)
    store.initialize()
    now = dt.datetime.now(UTC).replace(microsecond=0)
    for index in range(35):
        at = iso(now - dt.timedelta(days=34-index))
        github, website = 20 + index * 2, 8 + index
        metrics = {'downloads_total': github + website, 'downloads_github': github,
                   'downloads_website': website, 'downloads_homebrew': 0, 'stars': 3 + index // 8,
                   'forks': 1 + index // 20, 'issues_open': 2, 'issues_closed': 4,
                   'prs_open': 1, 'prs_merged': 20 + index // 4, 'prs_closed': 2,
                   'sparkle_checks': 30 + index * 3, 'release_requests': 60 + index * 4}
        store.append({'generated_at': at, 'latest_version': '0.1.1', 'metrics': metrics,
                      'releases': [{'version': '0.1.1', 'github': github-12, 'website': website-6, 'homebrew': 0},
                                   {'version': '0.1.0', 'github': 12, 'website': 6, 'homebrew': 0}],
                      'health': {key: {'status': 'healthy', 'last_success': at}
                                 for key in ('collector', 'github', 'webhook')},
                      'rate_limit': {'remaining': 4920, 'limit': 5000,
                                     'reset_at': iso(now + dt.timedelta(minutes=42))},
                      'deliveries': [{'at': at, 'status': 'accepted'}]})
    print('Synthetic demo database created. These are not production statistics.')
