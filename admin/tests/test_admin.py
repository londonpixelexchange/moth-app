# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
import datetime as dt
import http.client
import json
import sqlite3
import sys
import tempfile
import tarfile
import threading
import unittest
from pathlib import Path
from http.server import ThreadingHTTPServer

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from store import Store, normalize, UTC
from server import handler
from prepare_release import prepare

NOW = dt.datetime(2026, 12, 9, 12, tzinfo=UTC)


def snapshot(at='2026-12-09T12:00:00Z', total=43):
    return {'generated_at': at, 'metrics': {'downloads_total': total, 'stars': 4},
            'health': {'collector': {'status': 'healthy', 'last_success': at}}}


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.store = Store(Path(self.temp.name) / 'dashboard.sqlite3')
        self.store.initialize()

    def test_missing_values_are_not_zero(self):
        self.store.append(snapshot(), now=NOW)
        report = self.store.report(NOW)
        self.assertIsNone(report['snapshot']['metrics']['downloads_homebrew'])
        self.assertIsNone(report['growth']['1']['count'])
        self.assertFalse(report['stale'])

    def test_growth_uses_qualified_baseline_and_rejects_resets(self):
        self.store.append(snapshot('2026-12-08T12:00:00Z', 40), now=NOW)
        self.store.append(snapshot(), now=NOW)
        self.assertEqual(self.store.report(NOW)['growth']['1']['count'], 3)
        self.assertEqual(self.store.report(NOW)['growth']['1']['percent'], 7.5)
        self.assertIsNone(self.store.report(NOW)['growth']['7']['count'])
        self.store.append(snapshot('2026-12-10T12:00:00Z', 1), now=NOW + dt.timedelta(days=1))
        self.assertIsNone(self.store.report(NOW + dt.timedelta(days=1))['growth']['1']['count'])

    def test_old_baseline_and_stale_snapshots(self):
        self.store.append(snapshot('2026-12-07T12:00:00Z', 0), now=NOW)
        self.store.append(snapshot(), now=NOW)
        self.assertIsNone(self.store.report(NOW)['growth']['1']['count'])
        self.assertTrue(self.store.report(NOW + dt.timedelta(hours=3))['stale'])

    def test_idempotent_import_preserves_existing_tables(self):
        with self.store.connect() as connection:
            connection.execute('CREATE TABLE historical_events (value INTEGER)')
            connection.execute('INSERT INTO historical_events VALUES (17)')
        self.store.initialize()
        self.store.append(snapshot(), now=NOW)
        self.store.append(snapshot(), now=NOW)
        with self.store.connect() as connection:
            self.assertEqual(connection.execute('SELECT * FROM historical_events').fetchall(), [(17,)])
            self.assertEqual(connection.execute('SELECT COUNT(*) FROM admin_snapshots').fetchone()[0], 1)
        with self.assertRaises(ValueError):
            self.store.append(snapshot(total=44), now=NOW)

    def test_private_fields_are_discarded(self):
        source = snapshot()
        source.update({'token': 'secret', 'access_logs': ['private'], 'ip': '192.0.2.1'})
        source['deliveries'] = [{'at': source['generated_at'], 'status': 'accepted', 'payload': 'secret', 'ip': '192.0.2.2'}]
        normalized = json.dumps(normalize(source))
        for value in ('secret', '192.0.2.', 'access_logs', 'payload'):
            self.assertNotIn(value, normalized)

    def test_invalid_counters_dates_and_overlapping_channels(self):
        for value in (-1, True, 1.5, '12'):
            source = snapshot(total=value)
            with self.assertRaises(ValueError):
                normalize(source)
        with self.assertRaises(ValueError):
            normalize(snapshot('2026-12-09T12:00:00'))
        with self.assertRaises(ValueError):
            self.store.append(snapshot('2027-01-01T00:00:00Z'), now=NOW)
        source = snapshot()
        source['metrics'].update(downloads_github=24, downloads_website=19, downloads_homebrew=2)
        with self.assertRaises(ValueError):
            normalize(source)

    def test_empty_database(self):
        report = self.store.report(NOW)
        self.assertIsNone(report['snapshot'])
        self.assertTrue(report['stale'])
        self.assertEqual(report['history'], [])

    def test_timezone_sorting_and_daily_closing_snapshot(self):
        self.store.append(snapshot('2026-12-09T12:00:00+01:00', 40), now=NOW)
        self.store.append(snapshot(), now=NOW)
        report = self.store.report(NOW)
        self.assertEqual(len(report['history']), 1)
        self.assertEqual(report['history'][0]['downloads_total'], 43)


class HTTPTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        store = Store(Path(self.temp.name) / 'stats.sqlite3')
        store.initialize()
        store.append(snapshot(), now=NOW)
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), handler(store))
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.close)

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request(self, path, method='GET'):
        connection = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        connection.request(method, path)
        response = connection.getresponse()
        result = response.status, dict(response.getheaders()), response.read()
        connection.close()
        return result

    def test_assets_security_and_export_parity(self):
        for route in ('/', '/app.js', '/style.css', '/IBMPlexSans-Variable.woff2', '/IBM-Plex-Sans-OFL.txt'):
            status, headers, data = self.request(route)
            self.assertEqual(status, 200)
            self.assertTrue(data)
            self.assertEqual(headers['Cache-Control'], 'no-store')
            self.assertIn("frame-ancestors 'none'", headers['Content-Security-Policy'])
        api = json.loads(self.request('/api/stats')[2])
        exported = json.loads(self.request('/export.json')[2])
        self.assertEqual(api['snapshot'], exported['snapshot'])
        status, headers, csv = self.request('/export.csv')
        self.assertEqual(status, 200)
        self.assertIn('attachment;', headers['Content-Disposition'])
        self.assertIn(b'downloads_homebrew', csv)

    def test_arbitrary_files_and_writes_are_unavailable(self):
        for route in ('/../store.py', '/store.py', '/%2e%2e/server.py', '/api/secret', '/stats.sqlite3'):
            self.assertEqual(self.request(route)[0], 404)
        self.assertEqual(self.request('/api/stats', 'POST')[0], 501)
        self.assertEqual(self.request('/', 'HEAD')[2], b'')


class PackageTests(unittest.TestCase):
    def test_reproducible_allowlisted_archive(self):
        with tempfile.TemporaryDirectory() as directory:
            first, second = Path(directory) / 'one.tar', Path(directory) / 'two.tar'
            self.assertEqual(prepare(first), prepare(second))
            with self.assertRaises(FileExistsError):
                prepare(first)
            with tarfile.open(first) as archive:
                names = archive.getnames()
                self.assertIn('manifest.json', names)
                self.assertIn('LICENSE', names)
                self.assertFalse(any(name.endswith('.sqlite3') or 'demo' in name or '__pycache__' in name for name in names))
                self.assertTrue(all(item.mode == 0o644 for item in archive.getmembers()))


if __name__ == '__main__':
    unittest.main()
