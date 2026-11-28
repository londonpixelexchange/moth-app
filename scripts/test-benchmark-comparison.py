#!/usr/bin/env python3
"""Regression checks for benchmark identity, comparison arithmetic and comparability."""
import importlib.util
from pathlib import Path
import unittest

spec=importlib.util.spec_from_file_location('feature_benchmarks',Path(__file__).with_name('run-feature-benchmarks.py'))
bench=importlib.util.module_from_spec(spec);spec.loader.exec_module(bench)

class ComparisonTests(unittest.TestCase):
    def report(self, values):
        return {'releaseIdentity':{'commit':'abc','dirty':False},'hardware':{'model':'same'},
                'method':{'quickWorkloadValidation':False,'payloads':{'plain.txt':100}},
                'trials':[{'complete':True,'mode':'minimal','stages':[{'name':'output_plain','mibPerSecond':value}]} for value in values]}
    def test_uses_trial_medians_and_correct_percentage(self):
        result=bench.compare_legacy(self.report([10,20,1000]),self.report([20,30,40]))
        row=result['rows'][0]
        self.assertEqual((row['baselineMedian'],row['currentMedian'],row['absoluteChange'],row['percentChange'],row['improvementPercent']),(20,30,10,50,50))
        self.assertTrue(row['strictlyComparable'])
    def test_comparison_keeps_versions_and_commits_in_csv_rows(self):
        old,new=self.report([10]),self.report([20])
        old['trials'][0].update(version='0.27.4',build='64')
        new['trials'][0].update(version='0.28.3',build='72')
        new['releaseIdentity']['commit']='new'
        row=bench.compare_legacy(old,new)['rows'][0]
        self.assertEqual((row['baselineVersion'],row['baselineBuild'],row['baselineCommit']),('0.27.4','64','abc'))
        self.assertEqual((row['currentVersion'],row['currentBuild'],row['currentCommit']),('0.28.3','72','new'))
    def test_lower_latency_has_positive_improvement(self):
        self.assertEqual(bench.delta(10,8,False)['improvementPercent'],20)
    def test_zero_baseline_does_not_invent_a_percentage(self):
        self.assertIsNone(bench.delta(0,1,False)['percentChange'])
    def test_quick_and_full_runs_are_not_strictly_comparable(self):
        old,new=self.report([10]),self.report([20]);new['method']['quickWorkloadValidation']=True
        row=bench.compare_legacy(old,new)['rows'][0]
        self.assertFalse(row['strictlyComparable']);self.assertEqual(row['percentChange'],100)
    def test_geometry_and_hardware_differences_are_flagged(self):
        old,new=self.report([10]),self.report([20]);new['hardware']['model']='different';new['trials'][0]['backingScale']=2
        row=bench.compare_legacy(old,new)['rows'][0]
        self.assertFalse(row['strictlyComparable']);self.assertEqual(len(row['caveats']),2)
    def test_incomplete_trials_are_rejected(self):
        new=self.report([20]);new['trials'][0]['complete']=False
        with self.assertRaises(ValueError):bench.compare_legacy(self.report([10]),new)
    def test_missing_metrics_are_not_filled_with_zero(self):
        new=self.report([20]);new['trials'][0]['stages']=[]
        self.assertEqual(bench.compare_legacy(self.report([10]),new)['rows'],[])
    def test_identity_mismatch_is_rejected_before_accepting_measurements(self):
        with self.assertRaisesRegex(ValueError,'identity'):
            bench.validate_feature({'complete':True,'phase':'complete','version':'1','build':'2','commit':'wrong','dirty':False},
                                   {'commit':'correct','dirty':False},{'CFBundleShortVersionString':'1','CFBundleVersion':'2'},'metal',True,60,10)
    def test_feature_comparison_rejects_different_finished_content(self):
        trials=[{'renderTarget':'offscreen','renderer':renderer,'shellIntegration':True,
                 'stages':[{'name':'render_unique_text','contentSHA256':content,'viewportRow':0,'renderWall':{'p50Milliseconds':1}}]}
                for renderer,content in [('native','aaa'),('metal','bbb')]]
        with self.assertRaisesRegex(ValueError,'content'):
            bench.compare_features(trials)
    def test_legacy_renderer_setting_remains_visible_in_comparison(self):
        old,new=self.report([10]),self.report([20])
        old['trials'][0]['terminalRenderer']='native'
        row=bench.compare_legacy(old,new)['rows'][0]
        self.assertEqual(row['baselineTerminalRenderer'],'native')
        self.assertEqual(row['currentTerminalRenderer'],'metal')
    def test_feature_comparison_rejects_mixed_presentation_scope(self):
        trials=[{'renderTarget':'drawable'},{'renderTarget':'offscreen'}]
        with self.assertRaisesRegex(ValueError,'mixed'):
            bench.compare_features(trials)
    def test_feature_comparison_includes_new_workloads_and_scope(self):
        trials=[{'renderTarget':'offscreen','renderer':renderer,'shellIntegration':True,
                 'stages':[{'name':'render_unique_text','renderWall':{'p50Milliseconds':value}}]}
                for renderer,value in [('native',10),('metal',4)]]
        row=bench.compare_features(trials)[0]
        self.assertEqual(row['workload'],'render_unique_text')
        self.assertEqual(row['improvementPercent'],60)
        self.assertEqual(row['renderTarget'],'offscreen')
    def test_feature_comparison_rejects_different_surface_sizes(self):
        trials=[{'renderer':renderer,'shellIntegration':True,'pixelsWide':size,'stages':[]}
                for renderer,size in [('native',900),('metal',1800)]]
        with self.assertRaisesRegex(ValueError,'pixelsWide'):
            bench.compare_features(trials)
    def test_matching_identity_does_not_allow_a_missing_workload(self):
        trial={'complete':True,'phase':'complete','version':'1','build':'2','commit':'correct','dirty':False,'suite':'features','protocolVersion':1,
               'renderer':'metal','shellIntegration':True,'framesPerWorkload':60,'warmupFrames':10,'stages':[]}
        with self.assertRaisesRegex(ValueError,'workload'):
            bench.validate_feature(trial,{'commit':'correct','dirty':False},{'CFBundleShortVersionString':'1','CFBundleVersion':'2'},'metal',True,60,10)

if __name__=='__main__':unittest.main()
