# Moth Admin

A Python 3.10+ and SQLite dashboard with a vanilla JavaScript frontend. It serves
stored aggregate statistics without making network requests to GitHub. Fonts
and scripts are hosted locally. No Node.js runtime is required in production.

## Local preview

From the repository root, create a disposable synthetic database and start the
loopback server:

```sh
preview_dir=$(mktemp -d)
python3 admin/demo.py --database "$preview_dir/demo.sqlite3"
python3 admin/server.py --database "$preview_dir/demo.sqlite3" --demo
```

Open `http://127.0.0.1:8097`. Demo figures are synthetic. Stop the server before
deleting the temporary directory. For the empty state, start the server with a
new database path without running `demo.py`.

Run checks with:

```sh
python3 -m unittest discover -s admin/tests -v
node admin/tests/test-charts.mjs
```

## Aggregate snapshot interface

`import_snapshot.py` accepts an explicit aggregate format. It does not read raw
access logs, collect IP addresses, fetch GitHub data or modify the existing
collector database. `sync.py` maps the collector's report to this format, reads
only aggregate attribution counts and delivery timestamps/statuses from the
existing database, and takes the latest version from the installed release feed.
It does not request GitHub data or read access logs.

```json
{
  "generated_at": "2026-12-01T12:00:00Z",
  "latest_version": "0.1.0",
  "metrics": {
    "downloads_total": 10,
    "downloads_github": 6,
    "downloads_direct": 4,
    "downloads_homebrew": 0,
    "stars": 2,
    "forks": 1,
    "issues_open": 0,
    "issues_closed": 1,
    "prs_open": 0,
    "prs_merged": 3,
    "prs_closed": 1,
    "sparkle_checks": 5,
    "release_requests": 8
  },
  "releases": [{"version": "0.1.0", "github": 6, "direct": 4, "homebrew": 0, "total": 10}],
  "health": {
    "collector": {"status": "healthy", "last_success": "2026-12-01T12:00:00Z"},
    "github": {"status": "healthy", "last_success": "2026-12-01T12:00:00Z"},
    "webhook": {"status": "unknown", "last_success": null}
  },
  "rate_limit": {"remaining": null, "limit": null, "reset_at": null},
  "deliveries": []
}
```

Counters are nonnegative integers or `null`. Omitted counters remain unknown.
GitHub and direct downloads add to the total; tagged Homebrew is a subset of
direct downloads and must not be added again. The legacy collector's `website`
field represents all direct requests. Unknown historical Homebrew attribution is
not reclassified. A zero tagged counter means no explicitly tagged events were
recorded; it does not mean no Homebrew installations occurred. `prs_closed`
means closed without merge; it excludes merged PRs.

`collector.py` preserves the collector's five-minute event scan, hourly release
refresh, daily reconciliation, pagination, monotonic asset counters and webhook
replay. It classifies only an unambiguous `?source=homebrew` query as
`homebrew_tagged`, keeping legacy user-agent attribution separate. Event cursors
still deduplicate requests and partial responses remain separate from downloads.
Rate limits are recorded from the headers of existing requests, including HTTP
error responses; no additional requests are made to obtain them.

The cask's download URL must carry `?source=homebrew`. Release automation must
preserve that query on every new cask version. Verify the tagged URL serves the
same installer bytes before enabling attribution. Download events do not
establish unique installations.

Only aggregate delivery timestamps and accepted/rejected/error statuses are
retained in dashboard snapshots. `webhook.py` preserves signature validation,
repository checks and delivery deduplication. It adds a bounded table of the
latest 1,000 request timestamps and accepted/rejected/error states, without
request bodies, addresses, headers or delivery IDs. Database failures cannot be
recorded while the database itself is unavailable. The original accepted-event
history remains intact. Extra snapshot input fields are discarded, including arbitrary error text,
delivery payloads and request metadata. Timestamps require an explicit timezone
and are normalized to UTC. Repeat imports are idempotent. Conflicting snapshots
at the same timestamp are rejected; existing history is never overwritten.

```sh
python3 admin/import_snapshot.py --database /path/to/dashboard.sqlite3 --snapshot /path/to/aggregate.json
```

Use a dedicated dashboard database. Persistent history begins when collection
integration starts; older daily all-channel totals cannot be reconstructed from a
single current cumulative count. Growth requires an actual baseline at or up to
ten minutes before the target time. Resets and missing baselines show as unavailable.
Daily charts show differences between consecutive daily closing snapshots, not
exact midnight-to-midnight event totals. Missing days remain gaps. JSON exports
include freshness, health, release totals, daily closing history, stored direct
daily event counts and growth;
CSV exports contain daily closing counters, with blanks for missing values.

## Service and authentication templates

`deploy/moth-admin.service` runs as the existing statistics service account without
journal access, binds only to
`127.0.0.1:8097` and owns a separate state directory. The example Caddy site
authenticates the entire origin, including assets, JSON and CSV. Supply the user
and a generated password hash through the Caddy service's environment, outside
the repository. Caddy requires a hashed password; use its interactive
`caddy hash-password` command. See the [Caddy authentication documentation](https://caddyserver.com/docs/caddyfile/directives/basic_auth).

Store `MOTH_ADMIN_USER` and `MOTH_ADMIN_PASSWORD_HASH` in a root-owned mode-0600
`/etc/moth-admin.env`. Install `deploy/caddy-admin.conf` as
`/etc/systemd/system/caddy.service.d/moth-admin.conf`. It loads the file and
replaces the standard startup command with the same command without `--environ`,
preventing credential hashes from being printed at startup. Review existing
Caddy service overrides before installing it. Reloading the systemd unit and
restarting Caddy activates the new startup environment; perform this only after
configuration validation and deployment review.

The Python server intentionally has no independent authentication. Do not expose
its loopback port through an unauthenticated proxy or port-forward it publicly.
Browser refreshes read SQLite every 60 seconds. They never trigger collection.
The default collector stale threshold is 15 minutes; an unhealthy or unknown collector also
marks the report stale. The frontend retains the previous view with a warning
when refreshing fails.

## Deployment and recovery

Preserve the existing collector and webhook units. Install the reviewed
`collector.py` and `webhook.py` at their existing service paths after backup.
`deploy/moth-admin-sync.service` reads stored results once per minute through
`moth-admin-sync.timer`, using the statistics service identity. Each collector
timestamp is imported once into the separate dashboard database. Syncs never
trigger collection. New webhooks appear with the next collector snapshot.
When the bounded health table is absent or empty, the adapter falls back to accepted
delivery timestamps from the existing event table. Before rate headers are
recorded, the dashboard reports rate limits as unavailable.

Prepare a deterministic archive locally with:

```sh
python3 admin/prepare_release.py --output /path/to/moth-admin.tar
```

The archive contains an allowlisted runtime, deployment templates, licences and a
SHA-256 manifest. It excludes databases, demo fixtures, caches and tests. Files
are normalized to mode 0644 for the service identity. Existing output archives
are never overwritten. This command does not connect to a server or deploy.

Before migration, take a transactionally consistent SQLite backup using SQLite's
backup API, and preserve the existing service definitions, collector/webhook
source and Caddy configuration in a restricted server backup directory. Check
that a backup opens and passes `PRAGMA integrity_check`. Never copy a live SQLite
database file alone while WAL transactions may be active.

Install reviewed dashboard source into a versioned directory under
`/opt/moth-admin/releases`, then atomically switch `/opt/moth-admin/current` to
that directory. Keep the previous release for rollback. The dashboard's
`admin_snapshots` table belongs to its separate database; `admin_webhook_health`
is an additive table in the collector database. Repeating the same import and
schema initialization is safe. Do not replace the collector database.

Confirm `admin.getmoth.dev` resolves to the intended server, supply authentication
outside Git, and validate the complete Caddy configuration before reloading it.
Test unauthenticated requests to `/`, `/api/stats`, `/export.json` and
`/export.csv`: all must return 401 over HTTPS. Authenticated requests must succeed.
Compare displayed aggregates with the collector report and database before
relying on them. Verify refreshes do not increase GitHub requests. Test both
appearance modes, mobile layouts, exports, stale data and collector failure.

Rollback switches the dashboard symlink to the previous release, restores the
backed-up collector and webhook source and the previous validated Caddy
configuration and service definitions, then restarts the webhook/dashboard and
reloads Caddy. Stop the sync timer when rolling back to a release without sync.
Keep both history databases intact; the added health table can remain unused.
The collector's original tables are not changed by rollback. Do not remove
existing statistics endpoints or scheduled monitoring until the replacement has
been validated and that retirement has been separately requested.

## Licences

Dashboard code is GPL-3.0-or-later, as is the repository. IBM Plex Sans is bundled
under the SIL Open Font License in `static/IBM-Plex-Sans-OFL.txt`.
