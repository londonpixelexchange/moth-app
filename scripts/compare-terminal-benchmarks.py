#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare saved terminal trials with the previous build and cached competitors."""
import argparse
import csv
import importlib.util
import json
import math
from pathlib import Path
import statistics

spec = importlib.util.spec_from_file_location('terminal_comparison', Path(__file__).with_name('run-terminal-comparison.py'))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
WORKER = 'scripts/terminal-comparison-worker.py'
PROTOCOL_KEYS = ('protocolVersion', 'runs', 'lines', 'font', 'viewport', 'hardware', 'osVersion', 'osBuild')


def compatible(current, other):
    for key in PROTOCOL_KEYS:
        if current.get(key) is None or current[key] != other.get(key):
            raise ValueError('Reports differ or are missing: ' + key)
    worker = current.get('harnessSHA256', {}).get(WORKER)
    if not worker or worker != other.get('harnessSHA256', {}).get(WORKER):
        raise ValueError('Reports use different workers')


def measurements(report, adapter):
    identity = report['apps'][adapter]
    trials = [trial for trial in report['trials'] if trial.get('adapter') == adapter]
    if sorted(trial.get('round', 0) for trial in trials) != list(range(1, report['runs'] + 1)):
        raise ValueError('Missing or duplicate rounds for ' + adapter)
    values, payloads = {}, None
    for trial in trials:
        runner.validate_trial(trial, adapter, identity, trial['round'])
        if payloads is not None and trial['payloads'] != payloads:
            raise ValueError('Payloads differ between rounds')
        payloads = trial['payloads']
        for sample in trial['visibility']['samples']:
            if (sample.get('frontPID') != trial.get('appPID') or sample.get('topWindowPID') != trial.get('appPID')
                    or sample.get('thermalState') != 0 or sample.get('lowPowerMode') is not False):
                raise ValueError('Comparison requires foreground, nominal thermal state and Low Power Mode off')
        for stage in trial['stages']:
            name = stage['name']
            if name in payloads:
                seconds = stage.get('seconds', 0)
                if not isinstance(seconds, (int, float)) or not math.isfinite(seconds) or seconds <= 0:
                    raise ValueError('Invalid elapsed time')
                if not math.isclose(stage['mibPerSecond'], stage['bytes'] / 1048576 / seconds, rel_tol=1e-9):
                    raise ValueError('Throughput arithmetic differs')
                metrics = {'mibPerSecond': stage['mibPerSecond']}
            else:
                samples = stage['samples']
                if any(not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0 for value in samples):
                    raise ValueError('Invalid response sample')
                ordered = sorted(samples)
                metrics = {'p50Milliseconds': statistics.median(samples), 'p95Milliseconds': ordered[min(len(ordered)-1, int(len(ordered)*.95))]}
                if any(not math.isclose(stage.get(key, math.nan), value, rel_tol=1e-9) for key, value in metrics.items()):
                    raise ValueError('Response distribution arithmetic differs')
            for metric, value in metrics.items():
                values.setdefault((name, metric), []).append(value)
    return values, payloads


def compare(current, previous, competitors, candidate='moth-recovery'):
    compatible(current, previous)
    compatible(current, competitors)
    if current.get('runs', 0) < 5:
        raise ValueError('At least five rounds are required')
    transport = current.get('mothTransport', {}).get(candidate)
    if not transport or transport != previous.get('mothTransport', {}).get(candidate):
        raise ValueError('Previous and current Moth transports differ or are missing')
    now, payloads = measurements(current, candidate)
    before, previous_payloads = measurements(previous, candidate)
    if previous_payloads != payloads or now.keys() != before.keys():
        raise ValueError('Previous and current workloads differ')
    rival_values = {}
    for name in competitors['apps']:
        if name.startswith('moth'):
            continue
        values, rival_payloads = measurements(competitors, name)
        if rival_payloads != payloads or now.keys() != values.keys():
            raise ValueError('Competitor workloads differ')
        rival_values[name] = values
    if not rival_values:
        raise ValueError('Competitor report contains no competitor trials')
    rows = []
    for (workload, metric), samples in now.items():
        value, old = statistics.median(samples), statistics.median(before[workload, metric])
        change = (value / old - 1) * 100
        higher = metric == 'mibPerSecond'
        row = {'app': candidate, 'workload': workload, 'metric': metric, 'unit': 'MiB/s' if higher else 'ms',
               'direction': 'higher is better' if higher else 'lower is better', 'runs': len(samples),
               'previousMedian': old, 'currentMedian': value, 'absoluteChange': value-old,
               'changePercent': change, 'improvementPercent': change if higher else -change,
               'minimum': min(samples), 'maximum': max(samples)}
        for name, values in rival_values.items():
            median = statistics.median(values[workload, metric])
            row[name+'Median'] = median
            row[name+'SpeedRatio'] = value/median if higher else median/value
        rows.append(row)
    return {'candidate': candidate, 'currentIdentity': current['apps'][candidate], 'previousIdentity': previous['apps'][candidate],
            'competitorIdentities': {name: competitors['apps'][name] for name in rival_values},
            'currentMeasuredAtUTC': current['measuredAtUTC'], 'previousMeasuredAtUTC': previous['measuredAtUTC'],
            'competitorsMeasuredAtUTC': competitors['measuredAtUTC'], 'transport': transport, 'scope': current['scope'],
            'method': 'Medians recomputed from complete raw trials. Positive improvementPercent is better. Speed ratios above 1 favor Moth. Response percentiles are calculated per trial, then compared by median.',
            'caveats': ['Reports are separate sessions on the same recorded hardware, OS and workload protocol; background activity can still differ.',
                        'CPU and memory diagnostics are excluded from this throughput/response comparison.',
                        'These measurements do not establish presented frame rate or keyboard-to-display latency.'], 'rows': rows}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--previous-report', type=Path, required=True)
    parser.add_argument('--competitor-report', type=Path, required=True)
    parser.add_argument('--candidate', default='moth-recovery')
    parser.add_argument('--output', type=Path, required=True, help='JSON destination; a CSV is written beside it')
    args = parser.parse_args()
    try:
        result = compare(*(json.loads(path.read_text()) for path in (args.report, args.previous_report, args.competitor_report)), candidate=args.candidate)
    except (OSError, KeyError, ValueError, TypeError) as error:
        parser.exit(2, 'Invalid benchmark comparison: '+str(error)+'\n')
    result['sourceReports'] = {key: str(path.resolve()) for key, path in [('current', args.report), ('previous', args.previous_report), ('competitors', args.competitor_report)]}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2)+'\n')
    old, new = result['previousIdentity'], result['currentIdentity']
    identity_fields = {}
    for prefix, value in [('previous', old), ('current', new)]:
        for key in ('version', 'build', 'executableSHA256'):
            identity_fields[prefix+key[0].upper()+key[1:]] = value.get(key)
        identity_fields[prefix+'Commit'] = value.get('sourceIdentity', {}).get('commit')
        identity_fields[prefix+'Dirty'] = value.get('sourceIdentity', {}).get('dirty')
    rows = [{**identity_fields, **row} for row in result['rows']]
    with args.output.with_suffix('.csv').open('w', newline='') as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader(); writer.writerows(rows)
    for row in result['rows']:
        print(f"{row['workload']} {row['metric']}: {row['previousMedian']:.3f} → {row['currentMedian']:.3f}; {row['improvementPercent']:+.1f}% improvement")
    print('Comparison: '+str(args.output))


if __name__ == '__main__':
    main()
