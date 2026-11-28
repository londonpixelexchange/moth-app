#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Alternate the real app's native/Metal setting across identical legacy trials."""
import argparse
import datetime
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('feature_benchmarks', Path(__file__).with_name('run-feature-benchmarks.py'))
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=ROOT/'Build/Moth.app')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--runs', type=int, default=3)
    parser.add_argument('--quick', action='store_true', help='Same PTY loads, without idle sampling; compare only to other quick trials')
    parser.add_argument('--allow-dirty', action='store_true')
    parser.add_argument('--resume', action='store_true')
    args = parser.parse_args()
    if args.runs < 1:
        parser.error('--runs must be positive')
    app, output = args.app.resolve(), args.output.resolve()
    identity = json.loads((app/'Contents/Resources/BuildIdentity.json').read_text())
    if identity.get('dirty') is not False and not args.allow_dirty:
        parser.error('Use --allow-dirty to identify this development measurement explicitly')
    binary = app/'Contents/MacOS/Moth'
    sha = hashlib.sha256(binary.read_bytes()).hexdigest()
    manifest = {'releaseIdentity': identity, 'executableSHA256': sha, 'runs': args.runs,
                'quick': args.quick, 'hardware': bench.hardware(),
                'scope': 'Same app executable and PTY loads; alternate native/Metal terminal setting; background configuration retained'}
    output.mkdir(parents=True, exist_ok=True)
    if any(output.iterdir()) and not args.resume:
        parser.error('Use an empty output directory or --resume')
    saved = output/'run-manifest.json'
    if saved.exists() and json.loads(saved.read_text()) != manifest:
        parser.error('Resume requires the same build, machine and protocol')
    bench.write_json(saved, manifest)
    reports = {'native': [], 'metal': []}
    sequence = []
    for run in range(1, args.runs+1):
        for renderer in (['native', 'metal'] if run % 2 else ['metal', 'native']):
            folder = output/f'{renderer}-{run}'
            command = [sys.executable, str(ROOT/'scripts/run-benchmarks.py'), '--app', str(app),
                       '--runs', '1', '--terminal-renderer', renderer, '--output', str(folder)]
            if args.quick:
                command.append('--quick')
            if args.allow_dirty:
                command.append('--allow-dirty')
            if args.resume and (folder/'run-manifest.json').exists():
                command.append('--resume')
            print(f'{renderer}, paired repetition {run}', flush=True)
            subprocess.run(command, check=True)
            report = json.loads((folder/'results.json').read_text())
            if report['executableSHA256'] != sha:
                raise RuntimeError('Trial measured a different executable')
            for trial in report['trials']:
                trial['pairedRepetition'] = run
                trial['sourceReport'] = str(folder/'results.json')
            reports[renderer].append(report)
            sequence.append({'renderer': renderer, 'pairedRepetition': run, 'report': str(folder/'results.json')})
    combined = {}
    for renderer, group in reports.items():
        combined[renderer] = {**group[0], 'trials': [t for r in group for t in r['trials']]}
        bench.write_json(output/f'{renderer}-results.json', combined[renderer])
    comparison = bench.compare_legacy(combined['native'], combined['metal'])
    if hashlib.sha256(binary.read_bytes()).hexdigest() != sha:
        raise RuntimeError('App changed during measurement')
    bench.write_json(output/'comparison.json', comparison)
    bench.write_csv(output/'comparison.csv', [{**r, 'caveats': '; '.join(r['caveats'])} for r in comparison['rows']])
    bench.write_json(output/'results.json', {**manifest, 'measuredAtUTC': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                                           'sequence': sequence, 'native': combined['native'], 'metal': combined['metal'],
                                           'comparison': comparison})
    for row in comparison['rows']:
        if row['metric'] in ('mibPerSecond', 'cpuPercentOneCore', 'physicalFootprintMedianBytes', 'processToReadySeconds'):
            print(f"{row['mode']} {row['workload']} {row['metric']}: native {row['baselineMedian']:.3f}, Metal {row['currentMedian']:.3f} {row['unit']}")
    print('Results: '+str(output/'results.json'))


if __name__ == '__main__':
    main()
