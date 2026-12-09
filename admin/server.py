#!/usr/bin/env python3
# Copyright (C) 2026 T E Vaughan and Moth contributors.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Loopback-only, read-only dashboard HTTP service. Authentication belongs to Caddy."""
import argparse
import csv
import io
import json
import sqlite3
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

from store import METRICS, Store

STATIC = Path(__file__).resolve().parent / 'static'
ASSETS = {'/': ('index.html', 'text/html; charset=utf-8'),
          '/app.js': ('app.js', 'text/javascript; charset=utf-8'),
          '/style.css': ('style.css', 'text/css; charset=utf-8'),
          '/IBMPlexSans-Variable.woff2': ('IBMPlexSans-Variable.woff2', 'font/woff2'),
          '/IBM-Plex-Sans-OFL.txt': ('IBM-Plex-Sans-OFL.txt', 'text/plain; charset=utf-8')}


def handler(store, demo=False):
    class Handler(BaseHTTPRequestHandler):
        server_version = 'MothAdmin'
        sys_version = ''

        def log_message(self, *_):
            pass

        def do_HEAD(self):
            self.respond(head=True)

        def do_GET(self):
            self.respond()

        def respond(self, head=False):
            route = urlsplit(self.path).path
            disposition = None
            try:
                if route in ('/api/stats', '/export.json', '/export.csv'):
                    report = store.report()
                    report['demo'] = demo
                    if route == '/export.csv':
                        stream = io.StringIO(newline='')
                        writer = csv.writer(stream)
                        writer.writerow(['at', *METRICS])
                        for row in report['history']:
                            writer.writerow([row.get(key) for key in ('at', *METRICS)])
                        data = stream.getvalue().encode()
                        content_type = 'text/csv; charset=utf-8'
                    else:
                        data = json.dumps(report, allow_nan=False).encode()
                        content_type = 'application/json; charset=utf-8'
                    if route.startswith('/export.'):
                        disposition = 'attachment; filename="moth-stats.' + route.rsplit('.', 1)[1] + '"'
                elif route in ASSETS:
                    filename, content_type = ASSETS[route]
                    data = (STATIC / filename).read_bytes()
                else:
                    self.send_error(404)
                    return
            except (OSError, ValueError, sqlite3.Error):
                self.send_error(503, 'Statistics unavailable')
                return
            self.send_response(200)
            self.send_header('Content-Type', content_type)
            self.send_header('Content-Length', str(len(data)))
            self.send_header('Cache-Control', 'no-store')
            self.send_header('X-Content-Type-Options', 'nosniff')
            self.send_header('Referrer-Policy', 'no-referrer')
            self.send_header('X-Robots-Tag', 'noindex, nofollow, noarchive')
            self.send_header('Content-Security-Policy', "default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; connect-src 'self'; img-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
            if disposition:
                self.send_header('Content-Disposition', disposition)
            self.end_headers()
            if not head:
                self.wfile.write(data)
    return Handler


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--database', type=Path, required=True)
    parser.add_argument('--port', type=int, default=8097)
    parser.add_argument('--demo', action='store_true', help='Label this server as a synthetic-data preview')
    args = parser.parse_args()
    store = Store(args.database)
    store.initialize()
    server = ThreadingHTTPServer(('127.0.0.1', args.port), handler(store, demo=args.demo))
    print(f'Local: http://127.0.0.1:{server.server_port}', flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
