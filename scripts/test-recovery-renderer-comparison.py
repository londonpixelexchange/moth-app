#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify that the broker/native adapter changes only the renderer setting."""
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
import tomllib
import unittest
from unittest import mock
import uuid


def module(name,file):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(file))
    value=importlib.util.module_from_spec(spec);spec.loader.exec_module(value);return value


controller=module('recovery_renderer_controller','run-terminal-comparison.py')
gate=module('recovery_renderer_gate','check-performance-gate.py')
GPU='moth-recovery'
NATIVE='moth-recovery-native'


class RecoveryRendererAdapterTests(unittest.TestCase):
    def app(self,folder,recovery_marker=True):
        app=folder/'Moth.app';contents=app/'Contents';(contents/'MacOS').mkdir(parents=True)
        (contents/'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable':'Moth','CFBundleIdentifier':'test.moth','CFBundleShortVersionString':'1','CFBundleVersion':'1'}))
        (contents/'MacOS/Moth').write_bytes(b'--external-benchmark'+(b' --benchmark-session-recovery' if recovery_marker else b''))
        return app

    def test_config_diff_is_only_gpu_setting_and_preserves_default_history(self):
        wrapper=Path('/private/tmp/owned comparison/worker.sh')
        gpu=controller.moth_configuration(GPU,wrapper)
        native=controller.moth_configuration(NATIVE,wrapper)
        self.assertEqual(native.replace('gpuAcceleration = false\n','gpuAcceleration = true\n'),gpu)
        expected=tomllib.loads(gpu);actual=tomllib.loads(native)
        self.assertTrue(expected['advanced']['gpuAcceleration'])
        self.assertFalse(actual['advanced']['gpuAcceleration'])
        actual['advanced']['gpuAcceleration']=True
        self.assertEqual(actual,expected)
        for config in [expected,actual]:
            self.assertNotIn('alternateScreenScrollback',config)
            self.assertEqual(config['scrollback'],10000)
            self.assertEqual((config['fontName'],config['fontSize']),('Menlo-Regular',14.0))
            self.assertEqual(config['shell'],str(wrapper))
            self.assertTrue(config['advanced']['sessionRecovery'])

    def test_manifest_labels_renderer_control_without_claiming_history_override(self):
        selected=Path('/private/tmp/comparison-candidate.app')
        paths=controller.application_paths(selected)
        self.assertEqual(paths[NATIVE],paths[GPU])
        fields=controller.moth_manifest_fields([GPU,NATIVE,'moth-recovery-no-alt-history','ghostty'])
        self.assertEqual(fields['mothAdapterSettings'][GPU],{
            'sessionRecovery':True,'gpuAcceleration':True,
            'alternateScreenScrollback':None,
            'alternateScreenScrollbackSource':'application default; configuration key omitted',
            'diagnostic':False,'role':'actual application-default broker/GPU/history policy'})
        self.assertEqual(fields['mothTransport'][GPU],'session broker (default application transport)')
        native=fields['mothAdapterSettings'][NATIVE]
        self.assertTrue(native['sessionRecovery']);self.assertFalse(native['gpuAcceleration'])
        self.assertTrue(native['diagnostic']);self.assertIsNone(native['alternateScreenScrollback'])
        self.assertEqual(native['alternateScreenScrollbackSource'],fields['mothAdapterSettings'][GPU]['alternateScreenScrollbackSource'])
        self.assertIn('native renderer',native['role']);self.assertIn('broker/history',native['role'])
        self.assertIn('renderer control',fields['mothTransport'][NATIVE])
        self.assertNotIn('disabled',fields['mothTransport'][NATIVE])
        history=fields['mothAdapterSettings']['moth-recovery-no-alt-history']
        self.assertIs(history['alternateScreenScrollback'],False)
        self.assertTrue(history['gpuAcceleration'])

    def test_existing_direct_controls_still_select_direct_transport_and_renderer(self):
        for adapter,gpu in [('moth-metal',True),('moth-native',False)]:
            with self.subTest(adapter=adapter):
                config=tomllib.loads(controller.moth_configuration(adapter,Path('/tmp/worker.sh')))
                self.assertIs(config['advanced']['sessionRecovery'],False)
                self.assertIs(config['advanced']['gpuAcceleration'],gpu)
                self.assertNotIn('alternateScreenScrollback',config)
                fields=controller.moth_manifest_fields([adapter])
                self.assertEqual(fields['mothTransport'][adapter],'direct PTY; recovery disabled')

    def test_pair_order_alternates_without_mutating_requested_adapters(self):
        adapters=[GPU,NATIVE]
        self.assertEqual([controller.trial_order(adapters,n) for n in range(1,7)],
                         [adapters,adapters[::-1],adapters,adapters[::-1],adapters,adapters[::-1]])
        self.assertEqual(adapters,[GPU,NATIVE])

    def test_launch_uses_identical_broker_flags_and_worker_arguments(self):
        with tempfile.TemporaryDirectory(prefix='moth-broker-renderer-test-') as temporary:
            root=Path(temporary);app=self.app(root);folder=root/'trial';folder.mkdir()
            current={'apps':[{'pid':101,'path':str(app)},{'pid':202,'path':str(app)}],
                     'frontPID':202,'windows':[{'pid':202,'id':303}]}
            captures=[]
            for adapter in [GPU,NATIVE]:
                launched=[False]
                def state(*arguments):
                    return current if arguments or launched[0] else {'apps':[{'pid':101,'path':str(app)}]}
                def opened(*arguments,**keywords):launched[0]=True
                with mock.patch.object(controller,'state',side_effect=state),mock.patch.object(controller,'wait_file',return_value={'workerPID':404}),mock.patch.object(controller,'run',return_value=str(app/'Contents/MacOS/Moth')),mock.patch.object(controller.subprocess,'run',side_effect=opened) as opened_process,mock.patch.object(controller.time,'sleep'):
                    self.assertEqual(controller.launch(adapter,app,folder,2,128),(202,None,True))
                captures.append((opened_process.call_args.args[0],shlex.split((folder/'worker.sh').read_text().splitlines()[1])))
            gpu_args,gpu_worker=captures[0];native_args,native_worker=captures[1]
            self.assertEqual(native_args,gpu_args)
            self.assertIn('--external-benchmark',native_args)
            self.assertIn('--benchmark-session-recovery',native_args)
            self.assertEqual(gpu_worker[:3],['exec',sys.executable,str(controller.WORKER)])
            self.assertEqual(gpu_worker[gpu_worker.index('--adapter')+1],GPU)
            self.assertEqual(native_worker[native_worker.index('--adapter')+1],NATIVE)
            native_worker[native_worker.index('--adapter')+1]=GPU
            self.assertEqual(native_worker,gpu_worker)

    def test_native_requires_recovery_launch_support_before_preparing_helpers(self):
        with tempfile.TemporaryDirectory(prefix='moth-broker-renderer-marker-test-') as temporary:
            root=Path(temporary);app=self.app(root,recovery_marker=False)
            arguments=['comparison','--output',str(root/'output'),'--moth-app',str(app),'--apps',NATIVE,'--runs','1','--lines','128','--allow-dirty']
            with mock.patch.object(sys,'argv',arguments),mock.patch.object(controller,'prepare_metrics') as metrics,contextlib.redirect_stderr(io.StringIO()) as error:
                with self.assertRaises(SystemExit) as exited:controller.main()
                self.assertEqual(exited.exception.code,2)
                self.assertIn('isolated recovery benchmark launch mode',error.getvalue())
                metrics.assert_not_called()

    def test_failed_launch_ends_owned_broker_session_for_either_renderer(self):
        for adapter in [GPU,NATIVE]:
            with self.subTest(adapter=adapter),tempfile.TemporaryDirectory(prefix='moth-broker-renderer-cleanup-test-') as temporary:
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

    def test_native_control_cannot_substitute_for_release_candidate_even_if_mislabeled(self):
        report={'protocolVersion':1,'runs':5,'apps':{NATIVE:{},'ghostty':{},'alacritty':{}},
                'mothTransport':{NATIVE:'session broker (default application transport)'}}
        with self.assertRaisesRegex(ValueError,'default session-broker'):
            gate.evaluate(report,candidate=NATIVE,app=Path('/not-read-for-diagnostic'))


if __name__=='__main__':unittest.main()
