#!/usr/bin/env python3
# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Read stored collector aggregates into independent dashboard history."""
import argparse
import json
import sqlite3
import subprocess
from pathlib import Path
from store import Store, iso, timestamp


def read_webhooks_and_attribution(path):
    # No journal cursors, delivery IDs, request data or webhook payloads are read.
    connection = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=10)
    try:
        connection.execute('PRAGMA query_only=ON')
        connection.execute('BEGIN')
        deliveries = [{'at': row[0], 'status': 'accepted'} for row in connection.execute(
            'SELECT received_at FROM webhook_events ORDER BY seq DESC LIMIT 30')]
        if connection.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='admin_webhook_health'").fetchone():
            recent = [{'at': row[0], 'status': row[1]} for row in connection.execute(
                'SELECT received_at, status FROM admin_webhook_health ORDER BY seq DESC LIMIT 30')]
            if recent:
                deliveries = recent
        tagged = dict(connection.execute("SELECT version, COUNT(*) FROM events WHERE kind='download' AND source='homebrew_tagged' GROUP BY version"))
        return deliveries, tagged
    finally:
        connection.close()


def adapt(report, latest_version=None, deliveries=None, tagged=None, webhook_active=None):
    generated = report['generated_at']
    timestamp(generated)
    downloads = report.get('downloads', {})
    tagged = report.get('homebrew_tagged_by_version', tagged)
    community = report.get('github_community', {})
    # Legacy website counters include every direct request, including Homebrew.
    # Preserve that total and classify only events carrying an explicit URL tag.
    metrics = {
        'downloads_total': downloads.get('total'), 'downloads_github': downloads.get('github'),
        'downloads_direct': downloads.get('website'),
        'downloads_homebrew': sum(tagged.values()) if tagged is not None else None,
        'sparkle_checks': report.get('sparkle_update_checks'),
        'release_requests': report.get('release_api_requests'),
    }
    for target, key in (('stars', 'stars'), ('forks', 'forks'), ('issues_open', 'open_issues'),
                        ('issues_closed', 'closed_issues'), ('prs_open', 'open_prs'),
                        ('prs_merged', 'merged_prs'), ('prs_closed', 'closed_unmerged_prs')):
        metrics[target] = community.get(key)
    releases = []
    for version, row in report.get('versions', {}).items():
        releases.append({'version': version, 'github': row.get('github') if downloads.get('github') is not None else None,
                         'direct': row.get('website'), 'homebrew': tagged.get(version, 0) if tagged is not None else None,
                         'total': row.get('total') if downloads.get('github') is not None else None})
    # Put the current release first, then semantic versions in descending order.
    def order(row):
        parts = row['version'].split('.')
        return (row['version'] == latest_version, tuple(int(part) for part in parts) if len(parts) == 3 and all(part.isdigit() for part in parts) else (-1,))
    releases.sort(key=order, reverse=True)
    github_ok = report.get('github_updated_at') is not None
    github_stale = report.get('github_stale') or community.get('stale')
    github_time = report.get('github_updated_at')
    if github_time and (timestamp(generated) - timestamp(github_time)).total_seconds() > 7200:
        github_stale = True
    community_time = community.get('reconciled_at')
    if community_time and (timestamp(generated) - timestamp(community_time)).total_seconds() > 26 * 3600:
        github_stale = True
    last_webhook = next((item['at'] for item in deliveries or [] if item['status'] == 'accepted'), community.get('last_webhook_at'))
    return {
        'generated_at': generated, 'latest_version': latest_version, 'metrics': metrics,
        'releases': releases, 'daily_direct': report.get('daily_website_downloads', {}),
        'health': {
            'collector': {'status': 'healthy', 'last_success': generated},
            'github': {'status': 'stale' if github_stale else 'healthy' if github_ok else 'unknown',
                       'last_success': github_time},
            'webhook': {'status': 'healthy' if webhook_active is True else 'error' if webhook_active is False else 'unknown',
                        'last_success': last_webhook},
        },
        'rate_limit': report.get('github_rate_limit', {}), 'deliveries': deliveries or [],
    }


def sync(database, report_path, release_path=None, collector_database=None, webhook_active=None):
    if report_path.stat().st_size > 2 * 1024 * 1024:
        raise ValueError('Collector report exceeds 2 MiB')
    report = json.loads(report_path.read_text())
    version = json.loads(release_path.read_text()).get('version') if release_path else None
    deliveries, tagged = read_webhooks_and_attribution(collector_database) if collector_database else (None, None)
    store = Store(database)
    store.initialize()
    # A collector timestamp identifies one immutable snapshot. Webhooks may arrive
    # between sync runs; they are included with the next collector timestamp.
    with store.connect() as connection:
        existing = connection.execute('SELECT 1 FROM admin_snapshots WHERE generated_at=?',
                                      (iso(timestamp(report['generated_at'])),)).fetchone()
    if existing:
        return False
    store.append(adapt(report, version, deliveries, tagged, webhook_active))
    return True


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--database', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--release', type=Path)
    parser.add_argument('--collector-database', type=Path)
    parser.add_argument('--check-webhook-service', action='store_true')
    args = parser.parse_args()
    active = None
    if args.check_webhook_service:
        result = subprocess.run(['systemctl', 'is-active', 'moth-webhook.service'], capture_output=True, text=True, timeout=5)
        active = result.returncode == 0
    added = sync(args.database, args.report, args.release, args.collector_database, active)
    print('Snapshot imported' if added else 'Snapshot already imported')
