#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
import copy
import importlib.util
import json
import os
from pathlib import Path
import pty
import select
import socket
import tempfile
import threading
import tty
import unittest
from unittest import mock
import uuid


def module(name,file):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(file));value=importlib.util.module_from_spec(spec);spec.loader.exec_module(value);return value
worker=module('worker','terminal-comparison-worker.py')
controller=module('controller','run-terminal-comparison.py')


class CheckpointTests(unittest.TestCase):
    def test_only_matching_completed_checkpoint_is_removed(self):
        with tempfile.TemporaryDirectory() as folder:
            out=Path(folder)
            partial=out/'partial-results.json'
            controller.save(partial,[1])
            controller.finish_results(out,{'trials':[2]})
            self.assertTrue(partial.exists())
            with mock.patch.object(controller,'save',side_effect=OSError):
                with self.assertRaises(OSError):
                    controller.finish_results(out,{'trials':[1]})
            self.assertTrue(partial.exists())
            controller.finish_results(out,{'trials':[1]})
            self.assertFalse(partial.exists())
            self.assertEqual(json.loads((out/'results.json').read_text()),{'trials':[1]})


class ResponseBarrierTests(unittest.TestCase):
    def setUp(self):
        self.master,self.slave=pty.openpty();tty.setraw(self.slave)
        self.addCleanup(os.close,self.master);self.addCleanup(os.close,self.slave)
    def test_waits_for_actual_terminal_response(self):
        result=[];done=threading.Event()
        def wait():
            result.append(worker.barrier(self.slave,timeout=2));done.set()
        thread=threading.Thread(target=wait);thread.start()
        try:
            self.assertTrue(select.select([self.master],[],[],1)[0])
            self.assertEqual(os.read(self.master,100),b'\x1b[3;7H\x1b[6n')
            self.assertFalse(done.is_set())
            os.write(self.master,b'\x1b[3;');self.assertFalse(done.is_set())
            os.write(self.master,b'7R');self.assertTrue(done.wait(1))
            self.assertEqual(result,['\x1b[3;7R'])
        finally:thread.join(3)
    def test_rejects_wrong_cursor_position(self):
        os.write(self.master,b'\x1b[4;7R')
        with self.assertRaisesRegex(RuntimeError,'Incorrect cursor'):worker.barrier(self.slave,timeout=.1)
    def test_rejects_unexpected_user_input(self):
        os.write(self.master,b'x\x1b[3;7R')
        with self.assertRaisesRegex(RuntimeError,'Unexpected input'):worker.barrier(self.slave,timeout=.1)
    def test_rejects_unacknowledged_output(self):
        with self.assertRaisesRegex(RuntimeError,'No terminal response'):worker.barrier(self.slave,timeout=.01)
    def test_all_apps_receive_deterministic_payloads(self):
        a=worker.payloads(128);b=worker.payloads(128)
        self.assertEqual(a,b);self.assertEqual(a['plain_scrollback'],a['plain_alternate'])
        self.assertEqual(a['ansi_scrollback'],a['ansi_alternate'])
        self.assertIn('界'.encode(),a['unicode_alternate'])


class TrialValidationTests(unittest.TestCase):
    def fixture(self):
        return {'complete':True,'adapter':'test','round':1,'appIdentity':{'version':'1'},'rows':30,'cols':100,
            'payloads':{'plain':{'bytes':100,'sha256':'a'*64}},
            'stages':[{'name':'plain','bytes':100,'sha256':'a'*64,'mibPerSecond':1.0,'response':'\x1b[3;7R'},
                *[{'name':name,'samples':[.1]*100,'p50Milliseconds':.1} for name in ['idle_response','response_after_8k_output']]],
            'visibility':{'failures':[],'samples':[{'frontPID':1}]}}
    def validate(self,value):controller.validate_trial(value,'test',{'version':'1'},1)
    def test_accepts_complete_verified_trial(self):self.validate(self.fixture())
    def test_rejects_incomplete_or_different_identity(self):
        for changes in [{'complete':False},{'adapter':'other'},{'round':2},{'appIdentity':{'version':'2'}},{'rows':40},{'error':'failure'}]:
            with self.subTest(changes=changes):
                value=self.fixture();value.update(changes)
                with self.assertRaises(ValueError):self.validate(value)
    def test_rejects_missing_duplicated_or_incomplete_payload(self):
        for change in ['missing','duplicate','bytes','hash','response','samples','nan']:
            value=self.fixture()
            if change=='missing':value['stages'].pop()
            elif change=='duplicate':value['stages'].append(copy.deepcopy(value['stages'][0]))
            elif change=='bytes':value['stages'][0]['bytes']=99
            elif change=='hash':value['stages'][0]['sha256']='other'
            elif change=='response':value['stages'][0]['response']='wrong'
            elif change=='samples':value['stages'][1]['samples'].pop()
            else:value['stages'][0]['mibPerSecond']=float('nan')
            with self.subTest(change=change),self.assertRaises(ValueError):self.validate(value)
    def test_rejects_uncovered_or_unobserved_windows(self):
        for visibility in [{'failures':['covered'],'samples':[{}]},{'failures':[],'samples':[]}]:
            value=self.fixture();value['visibility']=visibility
            with self.assertRaises(ValueError):self.validate(value)

class RepeatTests(unittest.TestCase):
    def test_alternating_bursts_reset_and_wait_outside_timing(self):
        data = {'grid_updates': b'grid', 'sparse_updates': b'row'}
        result = {'payloads': {k: {'bytes': len(v), 'sha256': k} for k,v in data.items()}, 'stages': []}
        events = []
        def record(*args):
            events.append(args[-1])
        def reply(fd):
            events.append('reply')
            return '\x1b[3;7R'
        ticks = iter(t for i in range(1, 21) for t in (0, i*1000000))
        with mock.patch.object(worker, 'write_all', record), mock.patch.object(worker, 'barrier', reply), \
                mock.patch.object(worker.time, 'sleep', record), mock.patch.object(worker.time, 'perf_counter_ns', lambda: next(ticks)):
            worker.repeat_bursts(1, data, result, worker.Metrics,
                                 [('repeated_grid_updates','grid_updates'), ('repeated_sparse_after_grid','sparse_updates')])
        reset = b'\x1b[?1049l\x1b[0m\x1b[2J\x1b[H\x1b[?1049h\x1b[?25l'
        self.assertEqual(events, [reset,'reply',.1,b'grid','reply',reset,'reply',.1,b'row','reply'] * 10)
        grid, sparse = result['stages']
        self.assertAlmostEqual(grid['seconds'], .010)
        self.assertAlmostEqual(sparse['seconds'], .011)
        for stage in result['stages']:
            controller.validate_repeats(stage, result['payloads'])

    def test_rejects_invalid_samples_and_aggregates(self):
        name = 'repeated_grid_updates'
        payload = {'bytes': 1048576, 'sha256': 'a'*64}
        payloads = {name: dict(payload), 'grid_updates': payload}
        stage = {'name': name, **payload, 'seconds': .5, 'mibPerSecond': 2,
                 'sampleCount': 10, 'alternateScreen': True,
                 'samples': [{'seconds': .5, 'response': '\x1b[3;7R'} for _ in range(10)]}
        controller.validate_repeats(stage, payloads)
        for changes in [{'seconds':0}, {'seconds':float('inf')}, {'seconds':float('nan')}, {'response':'wrong'}]:
            bad = copy.deepcopy(stage)
            bad['samples'][4].update(changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                controller.validate_repeats(bad, payloads)
        for changes in [{'samples':stage['samples'][:-1]}, {'sampleCount':9}, {'seconds':1},
                        {'mibPerSecond':3}, {'alternateScreen':False}]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                controller.validate_repeats({**stage, **changes}, payloads)
        payloads[name]['sha256'] = 'b'*64
        with self.assertRaises(ValueError):
            controller.validate_repeats(stage, payloads)

    def test_protocol_two_requires_repeats(self):
        trial = TrialValidationTests().fixture()
        trial['protocolVersion'] = 2
        with self.assertRaisesRegex(ValueError, 'Missing repeated'):
            controller.validate_trial(trial, 'test', {'version':'1'}, 1)


class RecoveryCleanupTests(unittest.TestCase):
    def test_stops_only_session_identified_by_owned_trial_record(self):
        identifier=str(uuid.uuid4()).upper()  # Foundation's UUID.uuidString form.
        endpoint=Path('/tmp')/f'moth-sessions-{os.getuid()}'/identifier
        endpoint.parent.mkdir(exist_ok=True)
        self.addCleanup(lambda:endpoint.unlink(missing_ok=True))
        received=[]
        with tempfile.TemporaryDirectory(prefix='moth-cleanup-test-') as temporary:
            folder=Path(temporary);records=folder/'Sessions';records.mkdir()
            (records/(identifier+'.json')).write_text(json.dumps({'id':identifier,'socket':str(endpoint)}))
            with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as server:
                server.settimeout(2);server.bind(str(endpoint));server.listen(1)
                def read_request():
                    connection,_=server.accept()
                    with connection:received.append(connection.recv(64))
                thread=threading.Thread(target=read_request);thread.start()
                try:controller.end_owned_recovery_sessions(folder)
                finally:thread.join(3)
                self.assertFalse(thread.is_alive())
        self.assertEqual(received,[b'T\0\0\0\0'])

    def test_rejects_records_that_do_not_identify_trial_session(self):
        identifier=str(uuid.uuid4())
        with tempfile.TemporaryDirectory(prefix='moth-cleanup-test-') as temporary:
            folder=Path(temporary);records=folder/'Sessions';records.mkdir()
            for filename,record in [
                ('wrong-name',{'id':identifier,'socket':f'/tmp/moth-sessions-{os.getuid()}/{identifier}'}),
                (identifier,{'id':identifier,'socket':'/tmp/unrelated-session'}),
                ('invalid',{'id':'invalid','socket':'/tmp/invalid'})]:
                (records/(filename+'.json')).write_text(json.dumps(record))
            with mock.patch.object(controller.socket,'socket') as connect:
                controller.end_owned_recovery_sessions(folder)
                connect.assert_not_called()


if __name__=='__main__':unittest.main()
