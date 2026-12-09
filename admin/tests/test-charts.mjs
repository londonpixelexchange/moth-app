// Copyright (C) 2026 T E Vaughan and Moth contributors.
// SPDX-License-Identifier: GPL-3.0-or-later
import assert from 'node:assert/strict';
import {dailyChanges, directHistory, format, total} from '../static/app.js';
assert.equal(format(null), 'Unavailable');
assert.equal(format(0), '0');
assert.equal(total([1, null, 2]), null);
assert.equal(total([1, 0, 2]), 3);
const rows = dailyChanges([
  {at: '2026-12-01T12:00:00Z', downloads_total: 10},
  {at: '2026-12-02T12:00:00Z', downloads_total: 12},
  {at: '2026-12-04T12:00:00Z', downloads_total: 20},
  {at: '2026-12-05T12:00:00Z', downloads_total: 2},
  {at: '2026-12-06T12:00:00Z', downloads_total: null},
  {at: '2026-12-07T12:00:00Z', downloads_total: 4},
  {at: '2026-12-08T12:00:00Z', downloads_total: 4},
]);
assert.deepEqual(rows.map(row => row.downloads_total), [null, 2, null, null, null, null, 0]);
const snapshot = {generated_at:'2026-12-04T12:00:00Z', daily_direct:{'2026-12-01':2,'2026-12-03':3}};
assert.deepEqual(directHistory(snapshot, 'daily').map(row => row.downloads_total), [2,0,3,0]);
assert.deepEqual(directHistory(snapshot, 'cumulative').map(row => row.downloads_total), [2,2,5,5]);
console.log('Chart missing-data, gap, reset and zero checks passed');
