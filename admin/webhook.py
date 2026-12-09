#!/usr/bin/env python3
# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Signed Moth webhook receiver with bounded, aggregate delivery health."""
import datetime as dt
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import sqlite3

REPO = 'londonpixelexchange/moth-app'


def initialize(database):
    connection = sqlite3.connect(database)
    try:
        with connection:
            connection.execute('''CREATE TABLE IF NOT EXISTS webhook_events (
                seq INTEGER PRIMARY KEY AUTOINCREMENT, delivery TEXT UNIQUE NOT NULL,
                received_at TEXT NOT NULL, event TEXT NOT NULL, payload TEXT NOT NULL)''')
            connection.execute('''CREATE TABLE IF NOT EXISTS admin_webhook_health (
                seq INTEGER PRIMARY KEY AUTOINCREMENT, received_at TEXT NOT NULL,
                status TEXT NOT NULL)''')
    finally:
        connection.close()


def handler(database, secret):
    class Handler(BaseHTTPRequestHandler):
        server_version = 'MothWebhook'
        sys_version = ''

        def log_message(self, *_):
            pass

        def reply(self, status):
            if self.path == '/_github-webhook/moth':
                state = 'accepted' if status == 202 else 'error' if status >= 500 else 'rejected'
                connection = None
                try:
                    connection = sqlite3.connect(database, timeout=5)
                    with connection:
                        connection.execute('INSERT INTO admin_webhook_health (received_at, status) VALUES (?, ?)',
                                           (dt.datetime.now(dt.timezone.utc).isoformat(), state))
                        connection.execute('DELETE FROM admin_webhook_health WHERE seq <= (SELECT MAX(seq) - 1000 FROM admin_webhook_health)')
                except sqlite3.Error:
                    status = 503
                finally:
                    if connection:
                        connection.close()
            self.send_response(status)
            self.send_header('Content-Length', '0')
            self.end_headers()

        def do_POST(self):
            if self.path != '/_github-webhook/moth':
                return self.reply(404)
            try:
                length = int(self.headers.get('Content-Length', 0))
            except ValueError:
                return self.reply(400)
            if not 0 < length <= 25 * 1024 * 1024:
                return self.reply(413)
            self.connection.settimeout(10)
            try:
                body = self.rfile.read(length)
            except (TimeoutError, OSError):
                return self.reply(400)
            signature = 'sha256=' + hmac.new(secret, body, hashlib.sha256).hexdigest()
            if not hmac.compare_digest(signature.encode('ascii'), self.headers.get('X-Hub-Signature-256', '').encode('utf-8')):
                return self.reply(403)
            connection = None
            try:
                data = json.loads(body)
                repo = data['repository']
                if repo['full_name'] != REPO:
                    return self.reply(403)
                event = self.headers['X-GitHub-Event']
                delivery = self.headers['X-GitHub-Delivery']
                if not delivery or not event or len(delivery) > 200 or len(event) > 100:
                    return self.reply(400)
                payload = {'action': data.get('action'), 'stars': repo.get('stargazers_count'), 'forks': repo.get('forks_count')}
                obj = data.get('issue') or data.get('pull_request')
                if obj:
                    payload['item'] = {'number': obj['number'], 'state': obj['state'],
                                       'merged': bool(obj.get('merged_at') or obj.get('merged')),
                                       'updated_at': obj.get('updated_at')}
                connection = sqlite3.connect(database, timeout=5)
                with connection:
                    connection.execute('INSERT OR IGNORE INTO webhook_events (delivery, received_at, event, payload) VALUES (?, ?, ?, ?)',
                                       (delivery, dt.datetime.now(dt.timezone.utc).isoformat(), event, json.dumps(payload)))
            except (ValueError, KeyError, TypeError, AttributeError):
                return self.reply(400)
            except sqlite3.Error:
                return self.reply(503)
            finally:
                if connection:
                    connection.close()
            return self.reply(202)
    return Handler


if __name__ == '__main__':
    database = '/var/lib/moth-stats/stats.sqlite3'
    secret = Path('/etc/moth-webhook-secret').read_text().strip().encode()
    if not secret:
        raise SystemExit('Webhook secret must not be empty')
    initialize(database)
    HTTPServer(('127.0.0.1', 9473), handler(database, secret)).serve_forever()
