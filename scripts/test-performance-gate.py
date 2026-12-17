#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
from pathlib import Path
import unittest

spec=importlib.util.spec_from_file_location('gate',Path(__file__).with_name('check-performance-gate.py'));gate=importlib.util.module_from_spec(spec);spec.loader.exec_module(gate)

class PerformanceGateTests(unittest.TestCase):
    def report(self,candidate=None):
        names=['moth-metal','ghostty','alacritty'];identities={name:{'version':'1','executableSHA256':name} for name in names}
        payloads={name:{'bytes':1048576,'sha256':name} for name in gate.WORKLOADS}
        trials=[]
        for name in names:
            for round_number in range(1,6):
                rate=(candidate[round_number-1] if candidate else 20) if name=='moth-metal' else 10
                stages=[{'name':workload,'bytes':1048576,'sha256':workload,'seconds':1/rate,'mibPerSecond':rate,'response':'\x1b[3;7R'} for workload in gate.WORKLOADS]
                trials.append({'adapter':name,'appIdentity':identities[name],'complete':True,'round':round_number,'cols':100,'rows':30,'appPID':42,'payloads':payloads,'stages':stages,'visibility':{'failures':[],'samples':[{'frontPID':42,'topWindowPID':42,'thermalState':0,'lowPowerMode':False}]}})
        return {'protocolVersion':1,'runs':5,'apps':identities,'trials':trials}
    def cached_reports(self):
        full=self.report()
        full.update(lines=65536,font='Menlo Regular 14 pt',viewport={'cols':100,'rows':30},hardware={'cpu':'test'},osVersion='test',osBuild='test',harnessSHA256={'scripts/terminal-comparison-worker.py':'worker'})
        baseline={**full,'trials':[t for t in full['trials'] if t['adapter']!='moth-metal'],'apps':{k:v for k,v in full['apps'].items() if k!='moth-metal'}}
        candidate={**full,'trials':[t for t in full['trials'] if t['adapter']=='moth-metal'],'apps':{'moth-metal':full['apps']['moth-metal']}}
        return candidate,baseline
    def test_repeat_protocol_requires_matching_baseline(self):
        candidate,baseline=self.cached_reports()
        candidate['protocolVersion']=2
        with self.assertRaisesRegex(ValueError,'protocolVersion'):
            gate.evaluate(candidate,baseline=baseline)
        baseline['protocolVersion']=2
        self.assertEqual(gate.evaluate(candidate,baseline=baseline)['status'],'MET')

    def test_cached_baseline_is_explicit_and_uses_independent_samples(self):
        candidate,baseline=self.cached_reports();result=gate.evaluate(candidate,baseline=baseline)
        self.assertEqual(result['status'],'MET')
        self.assertIn('independent',result['method']);self.assertIn('cached',result['provenance']['comparisonMode'])
    def test_cached_baseline_requires_matching_method_and_machine(self):
        for key in ['lines','font','viewport','hardware','osVersion','osBuild','harnessSHA256']:
            candidate,baseline=self.cached_reports();baseline[key]='different'
            with self.subTest(key=key),self.assertRaises(ValueError):
                gate.evaluate(candidate,baseline=baseline)
    def test_requires_candidate_to_beat_both_in_every_workload(self):
        report=self.report();self.assertEqual(gate.evaluate(report)['status'],'MET')
        for workload in gate.WORKLOADS:
            for trial in report['trials']:
                if trial['adapter']=='alacritty':
                    stage=next(s for s in trial['stages'] if s['name']==workload);stage.update(mibPerSecond=25,seconds=1/25)
            self.assertEqual(gate.evaluate(report)['status'],'NOT MET')
    def test_release_cannot_use_direct_transport_in_place_of_default_broker(self):
        with self.assertRaisesRegex(ValueError,'default session-broker'):
            gate.evaluate(self.report(),app=Path('/not-read-for-invalid-transport'))
    def test_median_win_with_uncertain_rounds_does_not_pass(self):
        result=gate.evaluate(self.report(candidate=[9,11,11,11,11]));self.assertEqual(result['status'],'NOT MET')
        self.assertTrue(all(r['ratio']>1 for r in result['rows']))
    def test_rejects_insufficient_or_missing_rounds(self):
        report=self.report();report['runs']=4
        with self.assertRaisesRegex(ValueError,'five'):gate.evaluate(report)
        report=self.report();report['trials'].pop()
        with self.assertRaisesRegex(ValueError,'round'):gate.evaluate(report)
    def test_rejects_mixed_identity(self):
        report=self.report();report['trials'][0]['appIdentity']={'version':'other'}
        with self.assertRaisesRegex(ValueError,'identit'):gate.evaluate(report)
    def test_rejects_covered_throttled_or_power_saving_trials(self):
        for changes in [{'frontPID':99},{'thermalState':2},{'lowPowerMode':True}]:
            report=self.report();report['trials'][0]['visibility']['samples'][0].update(changes)
            with self.assertRaises(ValueError):gate.evaluate(report)
    def test_rejects_false_arithmetic_or_incomplete_acknowledgement(self):
        for changes in [{'mibPerSecond':999},{'seconds':float('nan')},{'response':''},{'sha256':'wrong'},{'bytes':9}]:
            report=self.report();report['trials'][0]['stages'][0].update(changes)
            with self.assertRaises(ValueError):gate.evaluate(report)

if __name__=='__main__':unittest.main()
