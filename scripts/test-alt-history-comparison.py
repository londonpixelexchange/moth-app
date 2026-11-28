#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import shlex
import sys
import tempfile
import unittest
from unittest import mock
import uuid


def module(name,file):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(file))
    value=importlib.util.module_from_spec(spec);spec.loader.exec_module(value);return value


controller=module('alt_history_controller','run-terminal-comparison.py')
gate=module('alt_history_gate','check-performance-gate.py')
DIAGNOSTIC='moth-recovery-no-alt-history'


class AlternateHistoryAdapterTests(unittest.TestCase):
    def test_two_adapter_rounds_alternate_order_without_mutating_input(self):
        adapters=['moth-recovery',DIAGNOSTIC]
        orders=[controller.trial_order(adapters,number) for number in range(1,7)]
        self.assertEqual(orders,[adapters,adapters[::-1],adapters,adapters[::-1],adapters,adapters[::-1]])
        self.assertEqual(adapters,['moth-recovery',DIAGNOSTIC])

    def test_general_order_preserves_rotation_and_each_round_is_a_permutation(self):
        self.assertEqual([controller.trial_order(['A','B','C'],number) for number in range(1,7)],
                         [['A','B','C'],['A','C','B'],['C','A','B'],['C','B','A'],['B','C','A'],['B','A','C']])
        for size in [1,3,4,5,6]:
            adapters=[str(index) for index in range(size)]
            for number in range(1,size*4+1):
                self.assertCountEqual(controller.trial_order(adapters,number),adapters)
        self.assertEqual(controller.trial_order(['A','B','C','D'],2),['A','D','C','B'])

    def app(self,folder,recovery_marker=True):
        app=folder/'Moth.app';contents=app/'Contents';(contents/'MacOS').mkdir(parents=True)
        (contents/'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable':'Moth','CFBundleIdentifier':'test.moth','CFBundleShortVersionString':'1','CFBundleVersion':'1'}))
        (contents/'MacOS/Moth').write_bytes(b'--external-benchmark'+(b' --benchmark-session-recovery' if recovery_marker else b''))
        return app

    def test_default_and_diagnostic_config_differ_only_in_root_history_override(self):
        wrapper=Path('/private/tmp/owned-comparison/worker.sh')
        normal=controller.moth_configuration('moth-recovery',wrapper)
        diagnostic=controller.moth_configuration(DIAGNOSTIC,wrapper)
        normal_lines=normal.splitlines();diagnostic_lines=diagnostic.splitlines()
        history=[line for line in diagnostic_lines if line.startswith('alternateScreenScrollback')]
        self.assertEqual(history,['alternateScreenScrollback = false'])
        self.assertFalse(any(line.startswith('alternateScreenScrollback') for line in normal_lines))
        self.assertEqual([line for line in diagnostic_lines if line not in history],normal_lines)
        self.assertLess(diagnostic_lines.index(history[0]),next(i for i,line in enumerate(diagnostic_lines) if line.startswith('[')))
        for config in [normal,diagnostic]:
            self.assertIn('sessionRecovery = true',config)
            self.assertIn('gpuAcceleration = true',config)

    def test_alias_uses_the_same_app_and_manifest_distinguishes_diagnostic(self):
        selected=Path('/private/tmp/comparison-candidate.app')
        paths=controller.application_paths(selected)
        self.assertEqual(paths[DIAGNOSTIC],paths['moth-recovery'])
        fields=controller.moth_manifest_fields(['moth-recovery',DIAGNOSTIC,'ghostty'])
        self.assertEqual(fields['mothTransport']['moth-recovery'],'session broker (default application transport)')
        self.assertIn('session broker',fields['mothTransport'][DIAGNOSTIC])
        self.assertIn('diagnostic',fields['mothTransport'][DIAGNOSTIC])
        normal=fields['mothAdapterSettings']['moth-recovery'];diagnostic=fields['mothAdapterSettings'][DIAGNOSTIC]
        self.assertIsNone(normal['alternateScreenScrollback']);self.assertFalse(normal['diagnostic'])
        self.assertIn('application-default',normal['role'])
        self.assertIs(diagnostic['alternateScreenScrollback'],False);self.assertTrue(diagnostic['diagnostic'])
        self.assertIn('diagnostic only',diagnostic['role'])
        for settings in [normal,diagnostic]:
            self.assertTrue(settings['sessionRecovery']);self.assertTrue(settings['gpuAcceleration'])
        self.assertIn('retains alternate-screen history by default',controller.HISTORY_LIMITATION)

    def test_actual_launch_keeps_recovery_control_and_worker_arguments(self):
        with tempfile.TemporaryDirectory(prefix='moth-alt-history-test-') as temporary:
            root=Path(temporary);app=self.app(root);folder=root/'trial';folder.mkdir()
            current={'apps':[{'pid':101,'path':str(app)},{'pid':202,'path':str(app)}],'frontPID':202,'windows':[{'pid':202,'id':303}]}
            def state(*arguments):
                return current if arguments or launched[0] else {'apps':[{'pid':101,'path':str(app)}]}
            captures=[]
            for adapter in ['moth-recovery',DIAGNOSTIC]:
                launched=[False]
                def opened(*arguments,**keywords):launched[0]=True
                with mock.patch.object(controller,'state',side_effect=state),mock.patch.object(controller,'wait_file',return_value={'workerPID':404}),mock.patch.object(controller,'run',return_value=str(app/'Contents/MacOS/Moth')),mock.patch.object(controller.subprocess,'run',side_effect=opened) as launch,mock.patch.object(controller.time,'sleep'):
                    self.assertEqual(controller.launch(adapter,app,folder,1,128),(202,None,True))
                arguments=launch.call_args.args[0]
                self.assertIn('--external-benchmark',arguments);self.assertIn('--benchmark-session-recovery',arguments)
                captures.append((arguments,(folder/'config.toml').read_text(),shlex.split((folder/'worker.sh').read_text().splitlines()[1])))
            self.assertEqual(captures[0][0],captures[1][0])
            first,second=captures[0][2],captures[1][2]
            self.assertEqual(first[0],'exec');self.assertEqual(first[1],sys.executable);self.assertEqual(first[2],str(controller.WORKER))
            self.assertEqual(first[first.index('--adapter')+1],'moth-recovery')
            self.assertEqual(second[second.index('--adapter')+1],DIAGNOSTIC)
            normalized=second.copy();normalized[normalized.index('--adapter')+1]='moth-recovery'
            self.assertEqual(first,normalized)

    def test_diagnostic_requires_the_recovery_marker_before_any_launch(self):
        with tempfile.TemporaryDirectory(prefix='moth-alt-marker-test-') as temporary:
            root=Path(temporary);app=self.app(root,recovery_marker=False)
            arguments=['comparison','--output',str(root/'output'),'--moth-app',str(app),'--apps',DIAGNOSTIC,'--runs','1','--lines','128','--allow-dirty']
            with mock.patch.object(sys,'argv',arguments),mock.patch.object(controller,'prepare_metrics') as metrics,contextlib.redirect_stderr(io.StringIO()) as error:
                with self.assertRaises(SystemExit) as exited:controller.main()
                self.assertEqual(exited.exception.code,2)
                self.assertIn('isolated recovery benchmark launch mode',error.getvalue())
                metrics.assert_not_called()

    def test_actual_trial_failure_cleans_up_owned_recovery_for_both_aliases(self):
        for adapter in ['moth-recovery',DIAGNOSTIC]:
            with self.subTest(adapter=adapter),tempfile.TemporaryDirectory(prefix='moth-alt-cleanup-test-') as temporary:
                folder=Path(temporary)/'trial';identifier=str(uuid.uuid4()).upper()
                endpoint=Path('/tmp')/f'moth-sessions-{os.getuid()}'/identifier
                def launch(*arguments):
                    records=folder/'Sessions';records.mkdir()
                    (records/(identifier+'.json')).write_text(json.dumps({'id':identifier,'socket':str(endpoint)}))
                    raise RuntimeError('fixture launch failure')
                with mock.patch.object(controller,'launch',side_effect=launch),mock.patch.object(controller.time,'sleep'),mock.patch.object(controller.socket,'socket') as socket_client,mock.patch.object(controller.os,'kill') as kill:
                    with self.assertRaisesRegex(RuntimeError,'fixture launch failure'):
                        controller.trial(adapter,Path('/private/tmp/owned-Moth.app'),folder,1,128,False)
                    connection=socket_client.return_value.__enter__.return_value
                    connection.connect.assert_called_once_with(str(endpoint))
                    connection.sendall.assert_called_once_with(b'T\0\0\0\0')
                    kill.assert_not_called()
                self.assertTrue((folder/'release').exists())

    def test_diagnostic_cannot_satisfy_release_app_gate_even_if_mislabeled(self):
        report={'protocolVersion':1,'runs':5,'apps':{DIAGNOSTIC:{},'ghostty':{},'alacritty':{}},'mothTransport':{DIAGNOSTIC:'session broker (default application transport)'}}
        with self.assertRaisesRegex(ValueError,'default session-broker'):
            gate.evaluate(report,candidate=DIAGNOSTIC,app=Path('/not-read-for-diagnostic'))


if __name__=='__main__':unittest.main()
