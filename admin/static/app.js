// Copyright (C) 2026 T E Vaughan and Moth contributors.
// SPDX-License-Identifier: GPL-3.0-or-later
const number = new Intl.NumberFormat();
const unavailable = 'Unavailable';
export const format = value => value == null ? unavailable : number.format(value);
export const total = values => values.every(value => value != null) ? values.reduce((a, b) => a + b, 0) : null;
export function dailyChanges(history) {
  return history.map((row, index) => {
    const previous = history[index - 1];
    const adjacent = previous && (Date.parse(row.at.slice(0, 10)) - Date.parse(previous.at.slice(0, 10))) === 86400000;
    const current = row.downloads_total, before = previous?.downloads_total;
    return {...row, downloads_total: adjacent && current != null && before != null && current >= before ? current - before : null};
  });
}
export function directHistory(snapshot, mode) {
  const entries = Object.entries(snapshot?.daily_direct || {}).sort(([a], [b]) => a.localeCompare(b));
  if (!entries.length) return [];
  const counts = new Map(entries), rows = [];
  let cumulative = 0, known = true;
  const end = Date.parse(snapshot.generated_at.slice(0, 10));
  for (let at = Date.parse(entries[0][0]); at <= end; at += 86400000) {
    const day = new Date(at).toISOString().slice(0, 10), value = counts.has(day) ? counts.get(day) : 0;
    if (value == null) known = false; else cumulative += value;
    rows.push({at: `${day}T00:00:00Z`, downloads_total: mode === 'daily' ? value : known ? cumulative : null});
  }
  return rows;
}
const date = value => value ? new Date(value).toLocaleString(undefined, {dateStyle: 'medium', timeStyle: 'short'}) : unavailable;
const shortDate = value => new Date(value).toLocaleDateString(undefined, {month: 'short', day: 'numeric', timeZone: 'UTC'});
const element = (tag, text, className) => {
  const node = document.createElement(tag);
  if (text != null) node.textContent = text;
  if (className) node.className = className;
  return node;
};
function table(target, headings, rows) {
  const node = element('table'), head = element('thead'), body = element('tbody'), tr = element('tr');
  for (const text of headings) { const th = element('th', text); th.scope = 'col'; tr.append(th); }
  head.append(tr);
  for (const row of rows) { const tr = element('tr'); for (const value of row) tr.append(element('td', value)); body.append(tr); }
  node.append(head, body);
  target.replaceChildren(rows.length ? node : element('p', 'No records available.', 'empty'));
}
function metric(target, title, value, description, suffix = '') {
  const node = element('article', null, 'metric');
  node.append(element('h3', title), element('p', format(value) + (value == null ? '' : suffix), value == null ? 'value unavailable' : 'value'), element('p', description));
  target.append(node);
}
function definitions(target, rows) {
  target.replaceChildren(...rows.map(([title, value]) => { const row = element('div'); row.append(element('dt', title), element('dd', value)); return row; }));
}
function svgNode(tag, attributes = {}, text) {
  const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [key, value] of Object.entries(attributes)) node.setAttribute(key, value);
  if (text != null) node.textContent = text;
  return node;
}
function chart(target, rows, series, bars = false, title = null) {
  const values = rows.flatMap(row => series.map(item => row[item.key])).filter(value => value != null);
  if (!values.length) { target.replaceChildren(element('p', 'Not enough recorded history for this view.', 'empty')); return; }
  const width = Math.max(280, target.clientWidth), height = 260, left = 55, right = 30, top = 20, bottom = 42;
  const maximum = Math.max(1, Math.ceil(Math.max(...values) / 4)) * 4, plotWidth = width - left - right, plotHeight = height - top - bottom;
  const x = index => left + (index + .5) * plotWidth / rows.length;
  const y = value => top + plotHeight * (1 - value / maximum);
  const svg = svgNode('svg', {viewBox: `0 0 ${width} ${height}`, role: 'img'});
  svg.append(svgNode('title', {}, title || (bars ? 'Download changes between daily closing snapshots. Missing intervals are gaps.' : series.map(item => item.name).join(' and ') + ' over time. Missing intervals are gaps.')));
  for (let i = 0; i <= 4; i++) {
    const value = maximum * i / 4, at = y(value);
    svg.append(svgNode('line', {x1: left, y1: at, x2: width - right, y2: at, class: 'grid'}));
    svg.append(svgNode('text', {x: left - 10, y: at + 4, 'text-anchor': 'end'}, number.format(Math.round(value))));
  }
  const indices = [...new Set([0, Math.floor((rows.length - 1) / 2), rows.length - 1])];
  for (const index of indices) svg.append(svgNode('text', {x: x(index), y: height - 12, 'text-anchor': 'middle'}, shortDate(rows[index].at)));
  for (const [seriesIndex, item] of series.entries()) {
    if (bars) {
      rows.forEach((row, index) => {
        if (row[item.key] == null) return;
        const barWidth = Math.max(1, Math.min(42, plotWidth / rows.length * .65));
        const bar = svgNode('rect', {x: x(index) - barWidth / 2, y: y(row[item.key]), width: barWidth,
          height: Math.max(row[item.key] === 0 ? 1 : 0, top + plotHeight - y(row[item.key])), class: 'primary', rx: 1});
        bar.append(svgNode('title', {}, `${shortDate(row.at)}: ${format(row[item.key])}`)); svg.append(bar);
      });
    } else {
      let path = '', previousDay = null;
      rows.forEach((row, index) => {
        const currentDay = Date.parse(row.at.slice(0, 10));
        if (row[item.key] == null) { previousDay = null; return; }
        path += `${previousDay != null && currentDay - previousDay === 86400000 ? 'L' : 'M'}${x(index)},${y(row[item.key])} `;
        previousDay = currentDay;
        const point = svgNode('circle', {cx: x(index), cy: y(row[item.key]), r: 3, class: seriesIndex ? 'point-secondary' : 'point'});
        point.append(svgNode('title', {}, `${shortDate(row.at)} · ${item.name}: ${format(row[item.key])}`)); svg.append(point);
      });
      svg.append(svgNode('path', {d: path, class: seriesIndex ? 'line-secondary' : 'line-primary'}));
    }
  }
  target.replaceChildren(svg);
}

function start() {
  const $ = id => document.getElementById(id);
  let report = null, loading = false;
  function renderCharts() {
    if (!report) return;
    const days = $('period').value, mode = $('chart-mode').value;
    const cutoff = days === 'all' ? -Infinity : Date.parse(report.snapshot?.generated_at || report.served_at) - Number(days) * 86400000;
    const direct = $('channel').value === 'direct';
    const source = direct ? directHistory(report.snapshot, mode) : mode === 'daily' ? dailyChanges(report.history) : report.history;
    const rows = source.filter(row => Date.parse(row.at) >= (direct ? Math.floor(cutoff / 86400000) * 86400000 : cutoff));
    chart($('downloads-chart'), rows, [{key: 'downloads_total', name: 'Downloads'}], mode === 'daily', direct ? `Recorded direct downloads by UTC date, ${mode}.` : null);
    table($('chart-table'), [direct ? 'UTC date' : 'Snapshot', mode === 'daily' ? direct ? 'Downloads' : 'Change' : 'Cumulative downloads'], rows.map(row => [direct ? row.at.slice(0,10) : date(row.at), format(row.downloads_total)]));
    $('chart-description').textContent = direct ? 'Recorded direct downloads by UTC date. The current day is partial.' : mode === 'daily' ? 'Changes between daily closing snapshots. Incomplete intervals remain unavailable.' : 'Total recorded download events at each daily closing snapshot.';
    const communityRows = report.history.filter(row => Date.parse(row.at) >= cutoff);
    chart($('community-chart'), communityRows, [{key: 'stars', name: 'Stars (solid)'}, {key: 'forks', name: 'Forks (dashed)'}]);
    table($('community-table'), ['Snapshot', 'Stars (solid)', 'Forks (dashed)'], communityRows.map(row => [date(row.at), format(row.stars), format(row.forks)]));
  }
  function render() {
    const snapshot = report.snapshot, metrics = snapshot?.metrics || {};
    const freshness = $('status').parentElement;
    freshness.dataset.state = report.stale ? 'warning' : 'healthy';
    $('status').textContent = report.demo ? 'Demo preview · Synthetic data' : !snapshot ? 'No statistics collected yet' : report.stale ? 'Statistics are stale or collection is unhealthy' : 'Statistics are current';
    $('updated').textContent = snapshot ? `Collected ${date(snapshot.generated_at)} · Refreshes every 60 seconds` : 'Waiting for the first collector snapshot';
    $('adoption-metrics').replaceChildren();
    metric($('adoption-metrics'), 'Total recorded downloads', metrics.downloads_total, 'All recorded distribution channels');
    for (const [days, title] of [['1', 'Past 24 hours'], ['7', 'Past 7 days'], ['30', 'Past 30 days']]) {
      const growth = report.growth[days];
      metric($('adoption-metrics'), title, growth?.count, growth?.percent != null ? `${format(growth.percent)}% growth` : 'Growth percentage unavailable');
    }
    const distribution = element('div', null, 'metrics');
    metric(distribution, 'GitHub', metrics.downloads_github, 'Recorded download events');
    metric(distribution, 'Direct downloads', metrics.downloads_direct ?? total([metrics.downloads_website, metrics.downloads_homebrew]), 'Includes tagged Homebrew downloads');
    metric(distribution, 'Tagged Homebrew', metrics.downloads_homebrew, 'Subset of direct downloads');
    const latest = snapshot?.releases.find(row => row.version === snapshot.latest_version);
    const latestTotal = latest?.total ?? (latest ? total([latest.github, latest.website, latest.homebrew]) : null);
    metric(distribution, 'Latest release adoption', latestTotal != null && metrics.downloads_total > 0 ? Math.round(latestTotal / metrics.downloads_total * 1000) / 10 : null, 'Share of all recorded downloads', '%');
    const old = document.querySelector('#channel-metrics');
    distribution.id = 'channel-metrics';
    if (old) old.replaceWith(distribution); else $('adoption-metrics').after(distribution);
    $('latest-release').textContent = snapshot?.latest_version ? `Latest release · ${snapshot.latest_version}` : 'Latest release unavailable';
    table($('release-table'), ['Version', 'GitHub', 'Direct', 'Tagged Homebrew', 'Total', 'Share'], (snapshot?.releases || []).map(row => {
      const sum = row.total ?? total([row.github, row.website, row.homebrew]);
      return [row.version, format(row.github), format(row.direct), format(row.homebrew), format(sum), sum != null && metrics.downloads_total > 0 ? `${format(Math.round(sum / metrics.downloads_total * 1000) / 10)}%` : unavailable];
    }));
    $('community-metrics').replaceChildren();
    for (const [title, key] of [['Stars', 'stars'], ['Forks', 'forks'], ['Open issues', 'issues_open'], ['Closed issues', 'issues_closed'], ['Open pull requests', 'prs_open'], ['Merged pull requests', 'prs_merged'], ['Closed without merge', 'prs_closed']]) metric($('community-metrics'), title, metrics[key], 'Latest recorded snapshot');
    $('health').replaceChildren();
    for (const [key, title] of [['collector', 'Collector'], ['github', 'GitHub collection'], ['webhook', 'Webhook']]) {
      const health = snapshot?.health[key], card = element('article', null, 'health-card'), heading = element('div', null, 'health-title');
      const status = report.age_seconds > 900 && health?.status === 'healthy' ? 'stale' : health?.status || 'unknown';
      const badge = element('span', status[0].toUpperCase() + status.slice(1), 'badge');
      badge.dataset.status = status;
      heading.append(element('h3', title), badge); card.append(heading, element('p', `Last success · ${date(health?.last_success)}`)); $('health').append(card);
    }
    definitions($('traffic'), [['Sparkle checks', format(metrics.sparkle_checks)], ['Release API requests', format(metrics.release_requests)]]);
    const rate = snapshot?.rate_limit;
    const rateStatus = rate?.reset_at ? Date.parse(rate.reset_at) < Date.parse(report.served_at) ? 'Expired observation' : 'Current window' : unavailable;
    definitions($('rate-limit'), [['Status', rateStatus], ['Last observed remaining', format(rate?.remaining)], ['Limit', format(rate?.limit)], ['Resets', date(rate?.reset_at)], ['Observed', date(rate?.observed_at)]]);
    table($('deliveries'), ['Time', 'Status'], (snapshot?.deliveries || []).map(row => [date(row.at), row.status]));
    renderCharts();
  }
  async function refresh() {
    if (loading) return;
    loading = true; $('refresh').disabled = true;
    try {
      const response = await fetch('/api/stats', {cache: 'no-store', signal: AbortSignal.timeout(15000)});
      if (!response.ok) throw new Error('Statistics request failed');
      report = await response.json(); render();
    } catch {
      $('status').textContent = report ? 'Refresh failed · Showing the last retrieved statistics' : 'Statistics unavailable · Could not reach the dashboard service';
      $('status').parentElement.dataset.state = 'warning';
    } finally { loading = false; $('refresh').disabled = false; }
  }
  $('appearance').addEventListener('change', event => { const value = event.target.value; if (value === 'system') delete document.documentElement.dataset.theme; else document.documentElement.dataset.theme = value; });
  $('period').addEventListener('change', renderCharts); $('chart-mode').addEventListener('change', renderCharts);
  $('channel').addEventListener('change', renderCharts);
  $('refresh').addEventListener('click', refresh);
  let resize;
  window.addEventListener('resize', () => { clearTimeout(resize); resize = setTimeout(renderCharts, 150); });
  refresh(); setInterval(refresh, 60000);
}
if (typeof document !== 'undefined') start();
