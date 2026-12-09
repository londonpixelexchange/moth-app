#!/usr/bin/env python3
# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
import json
import os
import re
import sqlite3
import subprocess
import urllib.request
import urllib.error
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
BASE = Path(os.environ.get('MOTH_STATS_PATH', '/var/lib/moth-stats'))
REPO = 'londonpixelexchange/moth-app'
os.umask(63)
db = sqlite3.connect(BASE / 'stats.sqlite3')
db.executescript('\nCREATE TABLE IF NOT EXISTS events (\n    cursor TEXT PRIMARY KEY,\n    day TEXT NOT NULL,\n    version TEXT NOT NULL,\n    kind TEXT NOT NULL,\n    source TEXT NOT NULL\n);\nCREATE TABLE IF NOT EXISTS meta (\n    key TEXT PRIMARY KEY,\n    value TEXT NOT NULL\n);\n')

def get(key, default=None):
    row = db.execute('SELECT value FROM meta WHERE key=?', (key,)).fetchone()
    return json.loads(row[0]) if row else default

def put(key, value):
    db.execute('INSERT OR REPLACE INTO meta VALUES (?, ?)', (key, json.dumps(value)))

def now():
    return datetime.now(timezone.utc).isoformat()

def record_rate_limit(headers):
    try:
        remaining = int(headers['X-RateLimit-Remaining'])
        limit = int(headers['X-RateLimit-Limit'])
        reset = int(headers['X-RateLimit-Reset'])
        if remaining < 0 or limit < 0 or reset < 0:
            return
    except (KeyError, TypeError, ValueError):
        return
    with db:
        put('github_rate_limit', {'remaining': remaining, 'limit': limit,
                                 'reset_at': datetime.fromtimestamp(reset, timezone.utc).isoformat(),
                                 'observed_at': now()})

def github_request(request):
    try:
        response = urllib.request.urlopen(request, timeout=15)
    except urllib.error.HTTPError as error:
        record_rate_limit(error.headers)
        raise
    record_rate_limit(response.headers)
    return response

def version(name):
    m = re.search('Moth-(\\d+\\.\\d+\\.\\d+)', name, re.I)
    return m.group(1) if m else 'unknown'
cmd = ['journalctl', '-u', 'caddy', '-o', 'json', '--no-pager']
cursor = get('cursor')
try:
    logs = subprocess.check_output(cmd + (['--after-cursor=' + cursor] if cursor else []), text=True)
except subprocess.CalledProcessError:
    logs = subprocess.check_output(cmd, text=True)
with db:
    for line in logs.splitlines():
        try:
            entry = json.loads(line)
            cursor = entry['__CURSOR']
            d = json.loads(entry.get('MESSAGE', ''))
            r = d.get('request', {})
            if r.get('host', '').split(':')[0] != 'getmoth.dev':
                continue
            requested = urlsplit(r.get('uri', ''))
            uri = requested.path
            status = d.get('status')
            ua = ' '.join(r.get('headers', {}).get('User-Agent', [])).lower()
            day = datetime.fromtimestamp(int(entry['__REALTIME_TIMESTAMP']) / 1000000.0, timezone.utc).date().isoformat()
            tagged = parse_qs(requested.query).get('source') == ['homebrew']
            source = 'homebrew_tagged' if tagged else 'homebrew' if 'homebrew' in ua else 'other'
            if uri.lower().endswith('.dmg') and r.get('method') == 'GET':
                if status == 200:
                    kind = 'download'
                elif status == 206:
                    kind = 'partial'
                else:
                    continue
            elif 'appcast' in uri.lower() and status in (200, 304):
                kind = 'sparkle'
            elif uri == '/api/mac-release' and status in (200, 304):
                kind = 'release_api'
            else:
                continue
            db.execute('INSERT OR IGNORE INTO events VALUES (?, ?, ?, ?, ?)', (cursor, day, version(uri), kind, source))
        except (ValueError, KeyError, TypeError, AttributeError):
            continue
    if cursor:
        put('cursor', cursor)
assets = get('github_assets', {})
github_updated = get('github_updated')
github_stale = False
release_attempt = get('github_release_attempt', 0)
release_timestamp = datetime.now(timezone.utc).timestamp()
github_stale = get('github_release_stale', False)
if release_timestamp - release_attempt >= 3600:
    with db:
        put('github_release_attempt', release_timestamp)
    github_stale = False
    try:
        page = 1
        fresh = {}
        while True:
            url = f'https://api.github.com/repos/{REPO}/releases?per_page=100&page={page}'
            req = urllib.request.Request(url, headers={'User-Agent': 'Moth-Statistics/1.0', 'Accept': 'application/vnd.github+json'})
            with github_request(req) as response:
                releases = json.load(response)
            for release in releases:
                for asset in release.get('assets', []):
                    if not asset['name'].lower().endswith('.dmg'):
                        continue
                    key = str(asset['id'])
                    fresh[key] = {'version': version(asset['name']), 'downloads': max(asset['download_count'], assets.get(key, {}).get('downloads', 0))}
            if len(releases) < 100:
                break
            page += 1
        assets.update(fresh)
        github_updated = now()
        with db:
            put('github_assets', assets)
            put('github_updated', github_updated)
    except Exception as e:
        github_stale = True
        print('GitHub release refresh failed')
    with db:
        put('github_release_stale', github_stale)
kinds = dict(db.execute('SELECT kind, COUNT(*) FROM events GROUP BY kind').fetchall())
direct = kinds.get('download', 0)
github = sum((a['downloads'] for a in assets.values()))
direct_versions = dict(db.execute("\n    SELECT version, COUNT(*) FROM events\n    WHERE kind='download' GROUP BY version\n").fetchall())
github_versions = Counter()
for asset in assets.values():
    github_versions[asset['version']] += asset['downloads']
versions = {}
for v in set(direct_versions) | set(github_versions):
    g = github_versions[v]
    w = direct_versions.get(v, 0)
    versions[v] = {'github': g, 'website': w, 'total': g + w}
daily = dict(db.execute("\n    SELECT day, COUNT(*) FROM events\n    WHERE kind='download' GROUP BY day ORDER BY day\n").fetchall())
brew = db.execute("\n    SELECT COUNT(*) FROM events\n    WHERE kind='download' AND source='homebrew'\n").fetchone()[0]
report = {'project': 'Moth', 'generated_at': now(), 'github_updated_at': github_updated, 'github_stale': github_stale, 'downloads': {'total': direct + github if github_updated else None, 'github': github if github_updated else None, 'website': direct, 'homebrew_identified': brew, 'partial_http_responses': kinds.get('partial', 0)}, 'sparkle_update_checks': kinds.get('sparkle', 0), 'release_api_requests': kinds.get('release_api', 0), 'versions': versions, 'daily_website_downloads': daily}
community = get('github_community', {})
items = get('github_item_states')
last_seq = get('github_webhook_seq', 0)
timestamp = datetime.now(timezone.utc).timestamp()
last_attempt = get('github_reconcile_attempt', 0)

def github_api(path):
    req = urllib.request.Request('https://api.github.com/' + path, headers={'User-Agent': 'Moth-Statistics/3.0', 'Accept': 'application/vnd.github+json'})
    with github_request(req) as r:
        return json.load(r)

def github_pages(path):
    page = 1
    while True:
        batch = github_api(path + f'&per_page=100&page={page}')
        yield from batch
        if len(batch) < 100:
            break
        page += 1
if timestamp - last_attempt >= 86400:
    with db:
        put('github_reconcile_attempt', timestamp)
    try:
        snapshot_seq = db.execute('SELECT COALESCE(MAX(seq), 0) FROM webhook_events').fetchone()[0]
        repo = github_api('repos/' + REPO)
        fresh_items = {}
        for i in github_pages(f'repos/{REPO}/issues?state=all'):
            if 'pull_request' not in i:
                fresh_items['issue:' + str(i['number'])] = {'state': i['state'], 'updated_at': i.get('updated_at')}
        for pr in github_pages(f'repos/{REPO}/pulls?state=all'):
            fresh_items['pr:' + str(pr['number'])] = {'state': pr['state'], 'merged': bool(pr.get('merged_at')), 'updated_at': pr.get('updated_at')}
        items = fresh_items
        last_seq = snapshot_seq
        community.update({'stars': repo['stargazers_count'], 'forks': repo['forks_count'], 'subscribers': repo['subscribers_count'], 'reconciled_at': now(), 'updated_at': now(), 'stale': False})
        community.pop('error', None)
    except Exception as e:
        community['stale'] = True
        community['error'] = str(e)
if items is not None:
    rows = db.execute('\n        SELECT seq, received_at, event, payload\n        FROM webhook_events WHERE seq > ? ORDER BY seq\n    ', (last_seq,)).fetchall()
    for seq, received, event, raw in rows:
        payload = json.loads(raw)
        action = payload.get('action')
        for key in ('stars', 'forks'):
            if payload.get(key) is not None:
                community[key] = payload[key]
        obj = payload.get('item')
        if obj and event in ('issues', 'pull_request'):
            prefix = 'issue:' if event == 'issues' else 'pr:'
            key = prefix + str(obj['number'])
            old = items.get(key, {})
            old_time = old.get('updated_at') or ''
            new_time = obj.get('updated_at') or ''
            if new_time >= old_time:
                if action in ('deleted', 'transferred'):
                    items.pop(key, None)
                else:
                    items[key] = obj
        community['last_webhook_at'] = received
        community['updated_at'] = now()
        last_seq = seq
    issues = [v for k, v in items.items() if k.startswith('issue:')]
    prs = [v for k, v in items.items() if k.startswith('pr:')]
    community.update({'open_issues': sum((i['state'] == 'open' for i in issues)), 'closed_issues': sum((i['state'] == 'closed' for i in issues)), 'open_prs': sum((i['state'] == 'open' for i in prs)), 'closed_prs': sum((i['state'] == 'closed' for i in prs)), 'merged_prs': sum((bool(i.get('merged')) for i in prs)), 'closed_unmerged_prs': sum((i['state'] == 'closed' and (not i.get('merged')) for i in prs))})
community['collection_method'] = 'webhooks + daily reconciliation'
with db:
    put('github_community', community)
    put('github_item_states', items)
    put('github_webhook_seq', last_seq)
report['github_community'] = community
report['github_rate_limit'] = get('github_rate_limit', {})
report['homebrew_tagged_by_version'] = dict(db.execute("SELECT version, COUNT(*) FROM events WHERE kind='download' AND source='homebrew_tagged' GROUP BY version").fetchall())
report['generated_at'] = now()
tmp = BASE / 'report.json.tmp'
tmp.write_text(json.dumps(report, indent=2) + '\n')
tmp.chmod(420)
tmp.replace(BASE / 'report.json')
print(json.dumps(report['downloads'], indent=2))
db.close()
