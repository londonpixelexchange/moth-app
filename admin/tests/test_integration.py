# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
import ast
import datetime as dt
import io
import json
import os
from pathlib import Path
import runpy
import sqlite3
import sys
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from store import Store, normalize
from sync import adapt, read_webhooks_and_attribution, sync


def legacy_report():
    return {'generated_at': dt.datetime.now(dt.timezone.utc).isoformat(),
            'github_updated_at': dt.datetime.now(dt.timezone.utc).isoformat(),
            'github_stale': False,
            'downloads': {'total': 15, 'github': 5, 'website': 10, 'homebrew_identified': 4},
            'versions': {'0.1.0': {'github': 5, 'website': 10, 'total': 15}},
            'daily_website_downloads': {'2026-12-01': 10},
            'github_community': {'stars': 2, 'forks': 1, 'closed_prs': 5, 'merged_prs': 3,
                                 'closed_unmerged_prs': 2, 'stale': False}}


class AdapterTests(unittest.TestCase):
    def test_legacy_attribution_is_not_reclassified(self):
        result = normalize(adapt(legacy_report(), '0.1.0'))
        self.assertEqual(result['metrics']['downloads_total'], 15)
        self.assertEqual(result['metrics']['downloads_direct'], 10)
        self.assertIsNone(result['metrics']['downloads_homebrew'])
        self.assertEqual(result['metrics']['prs_closed'], 2)
        self.assertEqual(result['releases'][0]['total'], 15)
        self.assertIsNone(result['releases'][0]['homebrew'])

    def test_tagged_downloads_are_a_subset(self):
        report = legacy_report()
        report['homebrew_tagged_by_version'] = {'0.1.0': 2}
        result = normalize(adapt(report, '0.1.0', tagged={'0.1.0': 9}))
        self.assertEqual(result['metrics']['downloads_total'], 15)
        self.assertEqual(result['metrics']['downloads_direct'], 10)
        self.assertEqual(result['metrics']['downloads_homebrew'], 2)
        self.assertEqual(result['releases'][0]['total'], 15)

    def test_uncollected_github_and_source_staleness(self):
        report = legacy_report()
        report['downloads']['github'] = None
        report['downloads']['total'] = None
        report['github_updated_at'] = None
        result = normalize(adapt(report))
        self.assertIsNone(result['releases'][0]['github'])
        self.assertIsNone(result['releases'][0]['total'])
        self.assertEqual(result['health']['github']['status'], 'unknown')
        report['github_updated_at'] = '2020-01-01T00:00:00Z'
        self.assertEqual(adapt(report)['health']['github']['status'], 'stale')

    def test_readonly_aggregate_queries_and_idempotent_sync(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'collector.sqlite3'
            db = sqlite3.connect(source)
            db.executescript('CREATE TABLE events (version TEXT, kind TEXT, source TEXT); CREATE TABLE webhook_events (seq INTEGER, received_at TEXT, payload TEXT, delivery TEXT);')
            db.execute('CREATE TABLE admin_webhook_health (seq INTEGER, received_at TEXT, status TEXT)')
            db.execute("INSERT INTO events VALUES ('0.1.0', 'download', 'homebrew_tagged')")
            db.execute("INSERT INTO webhook_events VALUES (1, '2026-12-01T12:00:00Z', 'private', 'private')")
            db.commit()
            db.close()
            before = source.read_bytes()
            deliveries, tagged = read_webhooks_and_attribution(source)
            self.assertEqual(tagged, {'0.1.0': 1})
            self.assertEqual(deliveries, [{'at': '2026-12-01T12:00:00Z', 'status': 'accepted'}])
            self.assertNotIn('private', json.dumps(deliveries))
            report_path = root / 'report.json'
            report_path.write_text(json.dumps(legacy_report()))
            database = root / 'dashboard.sqlite3'
            self.assertTrue(sync(database, report_path, collector_database=source))
            self.assertFalse(sync(database, report_path, collector_database=source))
            self.assertEqual(source.read_bytes(), before)
            self.assertEqual(Store(database).report()['snapshot']['metrics']['downloads_homebrew'], 1)


class CollectorTests(unittest.TestCase):
    def run_collector(self, root, entries):
        database = sqlite3.connect(root / 'stats.sqlite3')
        database.executescript('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); CREATE TABLE webhook_events (seq INTEGER, received_at TEXT, event TEXT, payload TEXT);')
        now = dt.datetime.now(dt.timezone.utc).timestamp()
        for key, value in {'github_release_attempt': now, 'github_reconcile_attempt': now,
                           'github_updated': dt.datetime.now(dt.timezone.utc).isoformat(),
                           'github_assets': {'1': {'version': '0.1.0', 'downloads': 3}}}.items():
            database.execute('INSERT INTO meta VALUES (?, ?)', (key, json.dumps(value)))
        database.commit()
        database.close()
        with patch.dict(os.environ, {'MOTH_STATS_PATH': str(root)}), patch('subprocess.check_output', return_value='\n'.join(entries)), patch('urllib.request.urlopen', side_effect=AssertionError('Unexpected GitHub request')), patch('sys.stdout', new=io.StringIO()):
            return runpy.run_path(str(Path(__file__).resolve().parents[1] / 'collector.py'))

    def test_tagging_deduplication_and_no_extra_github_requests(self):
        def entry(cursor, uri, ua, status=200, method='GET'):
            return json.dumps({'__CURSOR': cursor, '__REALTIME_TIMESTAMP': '1796817600000000',
                               'MESSAGE': json.dumps({'status': status, 'request': {'host': 'getmoth.dev', 'uri': uri, 'method': method, 'headers': {'User-Agent': [ua]}}})})
        entries = [entry('one', '/downloads/Moth-0.1.0.dmg?source=homebrew', 'curl'),
                   entry('two', '/downloads/Moth-0.1.0.dmg', 'Homebrew/1'),
                   entry('three', '/downloads/Moth-0.1.0.dmg?source=homebrew&source=other', 'curl'),
                   entry('four', '/downloads/Moth-0.1.0.dmg?source=homebrew', 'curl', 206),
                   entry('five', '/downloads/Moth-0.1.0.dmg?source=homebrew', 'curl', 200, 'HEAD')]
        entries.append(entries[0])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.run_collector(root, entries)
            report = json.loads((root / 'report.json').read_text())
            self.assertEqual(report['downloads']['website'], 3)
            self.assertEqual(report['downloads']['total'], 6)
            self.assertEqual(report['homebrew_tagged_by_version'], {'0.1.0': 1})
            self.assertEqual(report['downloads']['homebrew_identified'], 1)
            self.assertEqual(report['downloads']['partial_http_responses'], 1)

    def test_rate_header_capture_is_allowlisted(self):
        # Extract only the pure header adapter; never initialize the live collector.
        tree = ast.parse((Path(__file__).resolve().parents[1] / 'collector.py').read_text())
        function = next(item for item in tree.body if isinstance(item, ast.FunctionDef) and item.name == 'record_rate_limit')
        recorded = {}
        class Transaction:
            def __enter__(self): return self
            def __exit__(self, *_): pass
        namespace = {'db': Transaction(), 'put': lambda key, value: recorded.update({key: value}),
                     'datetime': dt.datetime, 'timezone': dt.timezone, 'now': lambda: '2026-12-01T12:00:00Z'}
        exec(compile(ast.Module(body=[function], type_ignores=[]), '<rate adapter>', 'exec'), namespace)
        namespace['record_rate_limit']({'X-RateLimit-Remaining': '23', 'X-RateLimit-Limit': '60', 'X-RateLimit-Reset': '1796817600', 'Authorization': 'private'})
        self.assertEqual(recorded['github_rate_limit']['remaining'], 23)
        self.assertNotIn('private', json.dumps(recorded))
        namespace['record_rate_limit']({'X-RateLimit-Remaining': 'invalid'})
        self.assertEqual(recorded['github_rate_limit']['remaining'], 23)


if __name__ == '__main__':
    unittest.main()
