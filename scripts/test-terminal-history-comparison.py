#!/usr/bin/env python3
"""Reject misleading historical comparisons and retain their build provenance."""
import copy
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('terminal_history', Path(__file__).with_name('compare-terminal-benchmarks.py'))
history = importlib.util.module_from_spec(spec)
spec.loader.exec_module(history)


class HistoryComparisonTests(unittest.TestCase):
    def report(self, adapter='moth-recovery', rate=10, response=2):
        identity = {'version': '0.28.3', 'build': '72', 'executableSHA256': adapter+'sha',
                    'sourceIdentity': {'commit': 'abc', 'dirty': True}}
        payload = {'plain_alternate': {'bytes': 1048576, 'sha256': 'payload'}}
        trials = []
        for number in range(1, 6):
            stages = [{'name': 'plain_alternate', 'bytes': 1048576, 'sha256': 'payload',
                       'seconds': 1/rate, 'mibPerSecond': rate, 'response': '\x1b[3;7R'}]
            stages += [{'name': name, 'samples': [response]*100, 'p50Milliseconds': response, 'p95Milliseconds': response}
                       for name in ('idle_response', 'response_after_8k_output')]
            trials.append({'adapter': adapter, 'round': number, 'complete': True, 'appIdentity': identity,
                           'cols': 100, 'rows': 30, 'appPID': 42, 'payloads': payload, 'stages': stages,
                           'visibility': {'failures': [], 'samples': [{'frontPID': 42, 'topWindowPID': 42,
                                                                    'thermalState': 0, 'lowPowerMode': False}]}})
        return {'protocolVersion': 1, 'runs': 5, 'lines': 65536, 'font': 'Menlo14', 'viewport': {'cols': 100, 'rows': 30},
                'hardware': {'model': 'same'}, 'osVersion': 'same', 'osBuild': 'same', 'harnessSHA256': {history.WORKER: 'worker'},
                'mothTransport': {'moth-recovery': 'default broker'}, 'apps': {adapter: identity}, 'trials': trials,
                'measuredAtUTC': 'date', 'scope': 'parser completion'}

    def compare(self, current=None, previous=None, rival=None):
        return history.compare(current or self.report(rate=20, response=1), previous or self.report(),
                               rival or self.report('ghostty', rate=40, response=2))

    def test_raw_trials_override_untrusted_summary_and_keep_identity(self):
        current = self.report(rate=20)
        current['summary'] = [{'median': 99999}]
        result = self.compare(current=current)
        row = result['rows'][0]
        self.assertEqual((row['previousMedian'], row['currentMedian'], row['improvementPercent'], row['ghosttySpeedRatio']), (10, 20, 100, .5))
        self.assertEqual(result['currentIdentity']['executableSHA256'], 'moth-recoverysha')
        self.assertEqual(result['competitorIdentities']['ghostty']['version'], '0.28.3')

    def test_lower_response_time_improves_and_tail_regression_remains_visible(self):
        current = self.report(rate=20, response=1)
        for trial in current['trials']:
            stage = trial['stages'][1]
            stage['samples'] = [1]*94+[10]*6
            stage['p95Milliseconds'] = 10
        rows = self.compare(current=current)['rows']
        median = next(row for row in rows if row['workload'] == 'idle_response' and row['metric'] == 'p50Milliseconds')
        tail = next(row for row in rows if row['workload'] == 'idle_response' and row['metric'] == 'p95Milliseconds')
        self.assertEqual(median['improvementPercent'], 50)
        self.assertEqual(tail['improvementPercent'], -400)

    def test_different_transport_cannot_be_presented_as_build_improvement(self):
        old = self.report(); old['mothTransport']['moth-recovery'] = 'direct PTY'
        with self.assertRaisesRegex(ValueError, 'transport'):
            self.compare(previous=old)

    def test_changed_worker_or_machine_is_rejected(self):
        for key, value in [('hardware', {'model': 'other'}), ('harnessSHA256', {history.WORKER: 'changed'})]:
            old = self.report(); old[key] = value
            with self.assertRaises(ValueError):
                self.compare(previous=old)

    def test_incomplete_rounds_and_mixed_binaries_are_rejected(self):
        for mutation in ('missing', 'binary'):
            current = copy.deepcopy(self.report())
            if mutation == 'missing': current['trials'].pop()
            else: current['trials'][0]['appIdentity']['executableSHA256'] = 'other'
            # Fixture identities intentionally share the manifest instance.
            if mutation == 'binary': current['apps']['moth-recovery'] = self.report()['apps']['moth-recovery']
            with self.assertRaises(ValueError):
                self.compare(current=current)

    def test_corrupt_payload_or_arithmetic_cannot_enter_delta(self):
        for key, value in [('sha256', 'other'), ('seconds', .001)]:
            current = self.report(); current['trials'][0]['stages'][0][key] = value
            with self.assertRaises(ValueError):
                self.compare(current=current)

    def test_stale_response_percentiles_are_rejected(self):
        current = self.report(); current['trials'][0]['stages'][1]['samples'][-1] = -1
        with self.assertRaisesRegex(ValueError, 'response sample'):
            self.compare(current=current)
        current = self.report(); current['trials'][0]['stages'][1]['p95Milliseconds'] = 900
        with self.assertRaisesRegex(ValueError, 'distribution arithmetic'):
            self.compare(current=current)

    def test_foreground_and_thermal_failures_are_rejected(self):
        for key, value in [('frontPID', 7), ('thermalState', 1), ('lowPowerMode', True)]:
            current = self.report(); current['trials'][0]['visibility']['samples'][0][key] = value
            with self.assertRaisesRegex(ValueError, 'foreground'):
                self.compare(current=current)


if __name__ == '__main__':
    unittest.main()
