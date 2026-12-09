# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Append-only, aggregate-only dashboard history, separate from collector storage."""
import datetime as dt
import json
import sqlite3
from contextlib import contextmanager

UTC = dt.timezone.utc
METRICS = (
    'downloads_total', 'downloads_github', 'downloads_website', 'downloads_homebrew', 'downloads_direct',
    'stars', 'forks', 'issues_open', 'issues_closed', 'prs_open', 'prs_merged',
    'prs_closed', 'sparkle_checks', 'release_requests',
)


def timestamp(value):
    if not isinstance(value, str):
        raise ValueError('An ISO 8601 timestamp is required')
    result = dt.datetime.fromisoformat(value.replace('Z', '+00:00'))
    if result.tzinfo is None:
        raise ValueError('Timestamp requires a timezone')
    return result.astimezone(UTC)


def iso(value):
    return value.astimezone(UTC).isoformat(timespec='seconds').replace('+00:00', 'Z')


def count(value):
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise ValueError('Counters must be nonnegative integers or null')
    return value


def label(value):
    if not isinstance(value, str) or len(value) > 100 or any(ord(c) < 32 for c in value):
        raise ValueError('Invalid label')
    return value


def normalize(source):
    """Allowlist fields; never store arbitrary collector payloads or request data."""
    generated = iso(timestamp(source['generated_at']))
    metrics = {key: count(source.get('metrics', {}).get(key)) for key in METRICS}
    channels = [metrics[key] for key in ('downloads_github', 'downloads_website', 'downloads_homebrew')]
    if all(value is not None for value in channels) and metrics['downloads_total'] is not None:
        if sum(channels) != metrics['downloads_total']:
            raise ValueError('Distribution channels must be disjoint and sum to the total')
    direct = metrics['downloads_direct']
    if direct is not None and metrics['downloads_github'] is not None and metrics['downloads_total'] is not None:
        if direct + metrics['downloads_github'] != metrics['downloads_total']:
            raise ValueError('GitHub and direct counts must sum to the total')
    if direct is not None and metrics['downloads_homebrew'] is not None and metrics['downloads_homebrew'] > direct:
        raise ValueError('Tagged Homebrew must be a subset of direct downloads')
    releases = []
    for release in source.get('releases', []):
        channels = {key: count(release.get(key)) for key in ('github', 'website', 'homebrew')}
        direct = count(release.get('direct'))
        if direct is None and channels['website'] is not None and channels['homebrew'] is not None:
            direct = channels['website'] + channels['homebrew']
        total = count(release.get('total'))
        if direct is not None and channels['github'] is not None:
            expected = direct + channels['github']
            if total is not None and total != expected:
                raise ValueError('Release total must count each channel once')
            total = expected
        if direct is not None and channels['homebrew'] is not None and channels['homebrew'] > direct:
            raise ValueError('Homebrew is a subset of direct downloads')
        releases.append({'version': label(release['version']), **channels, 'direct': direct, 'total': total})
    if len({item['version'] for item in releases}) != len(releases):
        raise ValueError('Duplicate release version')
    health = {}
    for key in ('collector', 'github', 'webhook'):
        item = source.get('health', {}).get(key, {})
        status = item.get('status', 'unknown')
        if status not in ('healthy', 'stale', 'error', 'unknown'):
            raise ValueError('Invalid health status')
        health[key] = {'status': status, 'last_success': iso(timestamp(item['last_success']))
                       if item.get('last_success') else None}
    rate = source.get('rate_limit', {})
    deliveries = []
    for item in source.get('deliveries', [])[:30]:
        status = item.get('status')
        if status not in ('accepted', 'rejected', 'error'):
            raise ValueError('Invalid delivery status')
        # No IDs, payloads, headers, addresses or arbitrary error messages.
        deliveries.append({'at': iso(timestamp(item['at'])), 'status': status})
    daily_direct = {}
    for day, value in sorted(source.get('daily_direct', {}).items()):
        normalized_day = dt.date.fromisoformat(day).isoformat()
        if normalized_day > generated[:10]:
            raise ValueError('Daily count is after snapshot timestamp')
        daily_direct[normalized_day] = count(value)
    return {
        'generated_at': generated, 'metrics': metrics, 'releases': releases,
        'latest_version': label(source['latest_version']) if source.get('latest_version') else None,
        'health': health,
        'rate_limit': {'remaining': count(rate.get('remaining')), 'limit': count(rate.get('limit')),
                       'reset_at': iso(timestamp(rate['reset_at'])) if rate.get('reset_at') else None,
                       'observed_at': iso(timestamp(rate['observed_at'])) if rate.get('observed_at') else None},
        'deliveries': deliveries, 'daily_direct': daily_direct,
    }


class Store:
    def __init__(self, path):
        self.path = str(path)

    @contextmanager
    def connect(self):
        connection = sqlite3.connect(self.path, timeout=10)
        try:
            connection.execute('PRAGMA busy_timeout=10000')
            with connection:
                yield connection
        finally:
            connection.close()

    def initialize(self):
        with self.connect() as connection:
            connection.execute('''CREATE TABLE IF NOT EXISTS admin_snapshots (
                generated_at TEXT PRIMARY KEY, payload TEXT NOT NULL)''')

    def append(self, source, now=None):
        snapshot = normalize(source)
        if timestamp(snapshot['generated_at']) > (now or dt.datetime.now(UTC)) + dt.timedelta(minutes=5):
            raise ValueError('Snapshot timestamp is in the future')
        with self.connect() as connection:
            existing = connection.execute('SELECT payload FROM admin_snapshots WHERE generated_at=?',
                                          (snapshot['generated_at'],)).fetchone()
            payload = json.dumps(snapshot, sort_keys=True, allow_nan=False)
            if existing and existing[0] != payload:
                raise ValueError('A different snapshot already exists at this timestamp')
            connection.execute('INSERT OR IGNORE INTO admin_snapshots VALUES (?, ?)',
                               (snapshot['generated_at'], payload))

    def report(self, now=None):
        now = now or dt.datetime.now(UTC)
        with self.connect() as connection:
            connection.execute('BEGIN')
            row = connection.execute('SELECT payload FROM admin_snapshots ORDER BY generated_at DESC LIMIT 1').fetchone()
            latest = json.loads(row[0]) if row else None
            baselines = {}
            if latest:
                for days in (1, 7, 30):
                    target = iso(timestamp(latest['generated_at']) - dt.timedelta(days=days))
                    baseline = connection.execute('SELECT payload FROM admin_snapshots WHERE generated_at <= ? ORDER BY generated_at DESC LIMIT 1', (target,)).fetchone()
                    baselines[days] = json.loads(baseline[0]) if baseline else None
            rows = connection.execute('''SELECT payload FROM admin_snapshots WHERE generated_at IN
                (SELECT MAX(generated_at) FROM admin_snapshots GROUP BY substr(generated_at, 1, 10))
                ORDER BY generated_at''').fetchall()
        if not latest:
            return {'snapshot': None, 'history': [], 'growth': {}, 'stale': True,
                    'served_at': iso(now), 'age_seconds': None}
        age = max(0, int((now - timestamp(latest['generated_at'])).total_seconds()))
        growth = {}
        for days in (1, 7, 30):
            target = timestamp(latest['generated_at']) - dt.timedelta(days=days)
            # Require a baseline within two five-minute collection intervals.
            baseline = baselines[days]
            valid = baseline and (target - timestamp(baseline['generated_at'])).total_seconds() <= 600
            current = latest['metrics']['downloads_total']
            previous = baseline['metrics']['downloads_total'] if valid else None
            delta = current - previous if current is not None and previous is not None else None
            # Counter resets are unavailable growth, never negative adoption.
            if delta is not None and delta < 0:
                delta = None
            growth[str(days)] = {'count': delta,
                                 'percent': round(delta / previous * 100, 2)
                                 if delta is not None and previous else None,
                                 'baseline_at': baseline['generated_at'] if valid else None}
        history = []
        for row in rows:
            item = json.loads(row[0])
            history.append({'at': item['generated_at'], **item['metrics']})
        stale = (age > 900 or latest['health']['collector']['status'] != 'healthy'
                 or latest['health']['github']['status'] in ('stale', 'error'))
        return {'snapshot': latest, 'history': history, 'growth': growth, 'stale': stale,
                'served_at': iso(now), 'age_seconds': age}
