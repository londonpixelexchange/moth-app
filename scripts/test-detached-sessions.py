#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.
"""Explicit detach/reattach, output replay and ordinary quit with real helpers."""
import json
import os
from pathlib import Path
import signal
import socket
import struct
import subprocess
import tempfile
import time
import uuid

APP = Path(os.environ.get('MOTH_TEST_APP', Path(__file__).resolve().parents[1] / 'Build/Moth.app')).resolve()

with tempfile.TemporaryDirectory(prefix='moth-control-test-detached-', dir='/private/tmp') as tmp:
    root = Path(tmp)
    fixture = root / 'Moth Detached Test.app'
    subprocess.run(['ditto', str(APP), str(fixture)], check=True)
    subprocess.run(['/usr/libexec/PlistBuddy', '-c', f'Set CFBundleIdentifier dev.getmoth.detached-test.{os.getpid()}', str(fixture / 'Contents/Info.plist')], check=True)
    subprocess.run(['codesign', '--force', '--deep', '--sign', '-', str(fixture)], check=True, stdout=subprocess.DEVNULL)
    executable = root / 'moth'
    executable.symlink_to(fixture / 'Contents/MacOS/Moth')
    endpoint = root / 'control.sock'
    (root / 'config.toml').write_text("""shell = '/bin/sh'
closeOnExit = false
showLayoutsOnLaunch = false
[closeConfirmation]
enabled = false
[advanced]
loginShell = false
shellIntegration = false
sessionRecovery = true
[advanced.environment]
PS1 = 'detached$ '
""")
    environment = dict(os.environ, MOTH_SOCKET=str(endpoint))
    launches = []
    pid = None
    def wait(predicate, message, timeout=20):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(.05)
        raise AssertionError(message)
    def cli(*args, success=True):
        result = subprocess.run([str(executable), *args], env=environment, capture_output=True, text=True, timeout=10)
        if success:
            assert result.returncode == 0, result.stderr
            return json.loads(result.stdout)
        assert result.returncode != 0 and result.stderr
    def output(pane):
        return cli('get-text', '--pane', pane)['text']
    def send(pane, command):
        cli('send-text', '--pane', pane, '--submit', '--', command)
    def running(process_id):
        try:
            os.kill(process_id, 0)
            return True
        except ProcessLookupError:
            return False
    def launch():
        global pid
        (root / 'host.json').unlink(missing_ok=True)
        process = subprocess.Popen(['/usr/bin/open', '-n', '-W', str(fixture), '--stdout', str(root / 'stdout.log'), '--stderr', str(root / 'stderr.log'), '--env', f'MOTH_CONFIG_PATH={root / "config.toml"}', '--env', 'MOTH_PANE_CONTROL_COLD_TEST=1', '--env', f'MOTH_TEST_CONTROL_SOCKET={endpoint}', '--args', '--self-test', '--cli-launch', '--detached-session-host'])
        launches.append(process)
        wait(lambda: (root / 'host.json').exists(), 'Session fixture did not start')
        pid = json.loads((root / 'host.json').read_text())['pid']
    def quit_host():
        body = json.dumps({'command': 'test-quit'}).encode()
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(5)
            client.connect(str(endpoint))
            client.sendall(b'Q' + struct.pack('!I', len(body)) + body)
            assert client.recv(1) == b'R'
        launches[-1].wait(timeout=10)
    try:
        launch()
        pane = cli(str(root))['panes'][0]['id']
        wait(lambda: next(p for p in cli('list-panes')['panes'] if p['id'] == pane)['available'], 'Session not ready')
        send(pane, "stty -echo; printf '\\nSESSION_PID:%s\\n' $$")
        lines = wait(lambda: [line for line in output(pane).splitlines() if line.startswith('SESSION_PID:')], 'Shell PID not printed')
        shell = int(lines[-1].split(':')[1])
        send(pane, "sleep 2; printf '\\nDETACHED_JOB_DONE\\n'")
        detached = cli('detach-pane', '--pane', pane, '--name', 'background worker')
        assert detached['session'] == pane and running(shell)
        assert cli('list-panes')['panes'] == []
        sessions = cli('list-sessions')
        assert len(sessions['sessions']) == 1 and sessions['sessions'][0]['name'] == 'background worker'
        assert pane not in sessions['testRecoveryIDs'], 'Detached session leaked into crash recovery'
        cli('send-text', '--pane', pane, '--', 'must not send', success=False)
        # Ordinary Quit must leave explicitly detached sessions running.
        quit_host()
        assert running(shell)
        launch()
        assert cli('list-panes')['panes'] == []
        assert cli('list-sessions')['sessions'][0]['id'] == pane
        attached = cli('attach-session', '--session', pane)['panes'][0]['id']
        assert attached == pane
        wait(lambda: 'DETACHED_JOB_DONE' in output(attached).splitlines(), 'Detached output was not replayed')
        send(attached, "printf '\\nREATTACHED_PID:%s\\n' $$")
        wait(lambda: f'REATTACHED_PID:{shell}' in output(attached).splitlines(), 'Reattach started a replacement shell')
        assert cli('list-sessions')['sessions'] == []
        cli('attach-session', '--session', pane, success=False)
        cli('detach-pane', '--pane', pane)
        cli('end-session', '--session', pane)
        wait(lambda: not running(shell), 'Ending a detached session did not end the shell')
        assert cli('list-sessions')['sessions'] == []
        quit_host(); pid = None
        print('Detached sessions: original shell and jobs survive detach and ordinary quit; names persist; reattach replays output; explicit end terminates the shell')
    finally:
        if pid and running(pid):
            try:
                quit_host()
            except (OSError, subprocess.TimeoutExpired):
                os.kill(pid, signal.SIGTERM)
        # Stop only helper IDs recorded inside this disposable fixture.
        for record in (root / 'Sessions').glob('*.json'):
            try:
                uuid.UUID(record.stem)
                data = json.loads(record.read_text())
                if data.get('id') != record.stem or Path(data['socket']).name != record.stem:
                    continue
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                    client.settimeout(2); client.connect(data['socket']); client.sendall(b'T\0\0\0\0')
            except (ValueError, KeyError, OSError):
                pass
        for process in launches:
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.terminate()
