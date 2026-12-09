# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
import hashlib
import hmac
import http.client
from http.server import HTTPServer
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import threading
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from webhook import handler, initialize


class WebhookTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.database = Path(self.temp.name) / 'collector.sqlite3'
        initialize(self.database)
        self.secret = b'disposable-test-secret'
        self.server = HTTPServer(('127.0.0.1', 0), handler(self.database, self.secret))
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.close)

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request(self, data, signature=True, delivery='example-delivery', length=None):
        body = json.dumps(data).encode()
        headers = {'Content-Type': 'application/json', 'X-GitHub-Event': 'issues',
                   'X-GitHub-Delivery': delivery}
        if signature:
            headers['X-Hub-Signature-256'] = 'sha256=' + hmac.new(self.secret, body, hashlib.sha256).hexdigest()
        if length:
            headers['Content-Length'] = str(length)
        connection = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        connection.request('POST', '/_github-webhook/moth', body, headers)
        response = connection.getresponse()
        status = response.status
        response.read()
        connection.close()
        return status

    def rows(self, table):
        connection = sqlite3.connect(self.database)
        try:
            return connection.execute('SELECT * FROM ' + table).fetchall()
        finally:
            connection.close()

    def test_signed_delivery_preserves_deduplication_and_filters_payload(self):
        data = {'repository': {'full_name': 'londonpixelexchange/moth-app', 'stargazers_count': 4},
                'action': 'closed', 'issue': {'number': 1, 'state': 'closed', 'updated_at': '2026-12-01T12:00:00Z', 'body': 'private text'},
                'sender': {'email': 'private@example.invalid'}}
        self.assertEqual(self.request(data), 202)
        self.assertEqual(self.request(data), 202)
        rows = self.rows('webhook_events')
        self.assertEqual(len(rows), 1)
        self.assertNotIn('private', rows[0][-1])
        health = self.rows('admin_webhook_health')
        self.assertEqual([row[-1] for row in health], ['accepted', 'accepted'])
        self.assertNotIn('example-delivery', json.dumps(health))

    def test_rejections_do_not_enter_community_event_queue(self):
        self.assertEqual(self.request({'repository': {'full_name': 'other/repo'}}), 403)
        self.assertEqual(self.request({}, signature=False), 403)
        self.assertEqual(self.request({'repository': {'full_name': 'londonpixelexchange/moth-app'}}, delivery=''), 400)
        self.assertEqual(self.request({}, length=26 * 1024 * 1024), 413)
        self.assertEqual(self.rows('webhook_events'), [])
        self.assertEqual([row[-1] for row in self.rows('admin_webhook_health')], ['rejected'] * 4)


if __name__ == '__main__':
    unittest.main()
