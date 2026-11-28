#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.
"""Exercise the public CLI across processes, through the GUI and real PTYs."""
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time

APP = Path(os.environ.get('MOTH_TEST_APP', Path(__file__).resolve().parents[1] / 'Build/Moth.app')).resolve()

with tempfile.TemporaryDirectory(prefix='moth-control-test-', dir='/private/tmp') as tmp:
    root = Path(tmp)
    fixture = root / 'Moth Control Test.app'
    subprocess.run(['ditto', str(APP), str(fixture)], check=True)
    subprocess.run(['/usr/libexec/PlistBuddy', '-c', f'Set CFBundleIdentifier dev.getmoth.control-test.{os.getpid()}', str(fixture / 'Contents/Info.plist')], check=True)
    subprocess.run(['codesign', '--force', '--deep', '--sign', '-', str(fixture)], check=True, stdout=subprocess.DEVNULL)
    executable = root / 'moth'
    executable.symlink_to(fixture / 'Contents/MacOS/Moth')
    endpoint = root / 'control.sock'
    (root / 'bin').mkdir()
    mock_mosh = root / 'bin/mosh'
    mock_mosh.write_text("#!/bin/sh\nprintf '\\nMOCK_TASK:%s\\n' \"$5\"\n")
    mock_mosh.chmod(0o700)
    (root / 'config.toml').write_text("""shell = '/bin/sh'
closeOnExit = false
showLayoutsOnLaunch = false
[advanced]
loginShell = false
shellIntegration = false
sessionRecovery = false
[updates]
checkAtLaunch = false
[advanced.environment]
PS1 = 'control$ '
""")
    with (root / 'config.toml').open('a') as config:
        config.write('PATH = ' + json.dumps(str(root / 'bin') + ':' + os.environ.get('PATH', '/usr/bin:/bin')) + '\n')
    launch = subprocess.Popen(['/usr/bin/open', '-n', '-W', str(fixture), '--stdout', str(root / 'stdout.log'), '--stderr', str(root / 'stderr.log'), '--env', f'MOTH_CONFIG_PATH={root / "config.toml"}', '--env', f'MOTH_TEST_CONTROL_SOCKET={endpoint}', '--args', '--self-test', '--pane-control-host'])
    pid = None
    cold_pid = None
    cold_socket = None
    def wait(predicate, message, timeout=20):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            result = predicate()
            if result:
                return result
            time.sleep(.05)
        raise AssertionError(message)
    def cli(*args, success=True):
        result = subprocess.run([str(executable), *args, '--socket', str(endpoint)] if '--' not in args else [str(executable), *args[:args.index('--')], '--socket', str(endpoint), *args[args.index('--'):]], capture_output=True, text=True, timeout=8)
        if success:
            assert result.returncode == 0, result.stderr
            return json.loads(result.stdout)
        assert result.returncode != 0 and result.stderr, result.stdout
    def output(pane):
        return cli('get-text', '--pane', pane)['text']
    def send(pane, text):
        cli('send-text', '--pane', pane, '--submit', '--', text)
    try:
        wait(lambda: (root / 'host.json').exists(), 'Host did not start')
        pid = json.loads((root / 'host.json').read_text())['pid']
        help_result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=8)
        assert help_result.returncode == 0 and 'equal-panes' in help_result.stdout
        cli('--unknown-option', success=False)
        panes = cli('list-panes')['panes']
        assert len(panes) == 3 and len({p['id'] for p in panes}) == 3
        assert endpoint.stat().st_mode & 0o777 == 0o600
        ids = [p['id'] for p in panes]
        tab = panes[0]['tab']
        # Typed shell commands travel through independent PTYs. The split starts its
        # own shell, not another view onto the same process.
        for i, pane in enumerate(ids):
            send(pane, f"stty -echo; printf '\\nPANE_READY_{i}\\n'")
            wait(lambda p=pane, i=i: f'PANE_READY_{i}' in output(p).splitlines(), 'Shell not ready')
        send(ids[1], "printf '\\nTARGET_%s\\n' ONLY")
        wait(lambda: 'TARGET_ONLY' in output(ids[1]).splitlines(), 'Targeted send failed')
        assert 'TARGET_ONLY' not in output(ids[0]) and 'TARGET_ONLY' not in output(ids[2])
        # An explicit targeted send stays isolated even while broadcasting is enabled.
        cli('broadcast', '--tab', tab, '--on')
        send(ids[1], "printf '\\nISOLATED_%s\\n' SEND")
        wait(lambda: 'ISOLATED_SEND' in output(ids[1]).splitlines(), 'Isolated send failed')
        assert 'ISOLATED_SEND' not in output(ids[0]) and 'ISOLATED_SEND' not in output(ids[2])
        cli('broadcast', '--tab', tab, '--off')
        cli('resize-pane', '--pane', ids[0], '--width-percent', '65')
        resized = cli('list-panes')['panes']
        assert resized[0]['columns'] > resized[1]['columns']
        cli('equal-panes', '--tab', tab, '--axis', 'both')
        equal = cli('list-panes')['panes']
        assert abs(equal[0]['columns'] - equal[1]['columns']) <= 1
        assert abs(equal[1]['rows'] - equal[2]['rows']) <= 1
        cli('resize-pane', '--pane', ids[2], '--height-percent', '65')
        resized = cli('list-panes')['panes']
        assert resized[2]['rows'] > resized[1]['rows']
        cli('equal-panes', '--pane', ids[2], '--axis', 'height')
        cli('focus-pane', '--pane', ids[0])
        assert next(p for p in cli('list-panes')['panes'] if p['id'] == ids[0])['active']
        cli('send-text', '--pane', 'missing', '--', 'never', success=False)
        cli('resize-pane', '--pane', ids[0], '--width-percent', 'nan', success=False)
        cli('equal-panes', '--tab', tab, '--axis', 'diagonal', success=False)
        # One slow, incomplete request must not block another client or the UI.
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stalled:
            stalled.connect(str(endpoint)); stalled.sendall(b'Q')
            assert len(cli('list-panes')['panes']) == 3
        assert cli('list-layouts')['layouts'][0]['name'] == 'Control Fixture'
        restored = cli('restore-layout', '--name', 'Control Fixture')['panes']
        assert len(restored) == 3 and not set(ids).intersection(p['id'] for p in restored)
        env_pane = restored[0]['id']
        send(env_pane, "printf '\\nENV_PANE:%s\\n' \"$MOTH_PANE_ID\"")
        wait(lambda: f'ENV_PANE:{env_pane}' in output(env_pane).splitlines(), 'Pane environment ID mismatch')
        # Verify send-keys actually delivers Return to a shell.
        cli('send-text', '--pane', env_pane, '--', "printf '\\nKEY_%s\\n' ENTER")
        cli('send-keys', '--pane', env_pane, '--', 'Enter')
        wait(lambda: 'KEY_ENTER' in output(env_pane).splitlines(), 'Named key send failed')
        target_directory = root / "work with spaces and 'quotes"
        target_directory.mkdir()
        opened = cli(str(target_directory))
        directory_pane = opened['panes'][0]['id']
        assert len(opened['panes']) == 1 and os.path.samefile(opened['directory'], target_directory), opened
        send(directory_pane, "printf '\\nDIRECTORY:%s\\n' \"$PWD\"")
        def directory_matches(text, marker):
            for line in text.splitlines():
                if line.startswith(marker):
                    path = line[len(marker):]
                    if os.path.isdir(path) and os.path.samefile(path, target_directory):
                        return True
            return False
        wait(lambda: directory_matches(output(directory_pane), 'DIRECTORY:'), 'New window did not start in requested directory')
        cli(str(root / 'config.toml'), success=False)
        cli(str(root / 'missing-directory'), success=False)
        # Cold-launch a separate configuration through the actual moth symlink.
        cold_root = root / 'cold'
        cold_root.mkdir()
        cold_config = cold_root / 'config.toml'
        cold_config.write_text((root / 'config.toml').read_text())
        cold_env = dict(os.environ, MOTH_CONFIG_PATH=str(cold_config), MOTH_PANE_CONTROL_COLD_TEST='1')
        cold_env.pop('MOTH_SOCKET', None)
        result = subprocess.run([str(executable), '.'], cwd=target_directory, env=cold_env, capture_output=True, text=True, timeout=25)
        assert result.returncode == 0, result.stderr
        cold = json.loads(result.stdout)
        cold_pid, cold_socket = cold['appPID'], cold['socket']
        assert cold_pid != pid and len(cold['panes']) == 1 and os.path.samefile(cold['directory'], target_directory)
        cold_list = subprocess.run([str(executable), 'list-panes'], env=cold_env, capture_output=True, text=True, check=True, timeout=8)
        assert len(json.loads(cold_list.stdout)['panes']) == 1, 'Cold launch opened an extra default window'
        cold_pane = cold['panes'][0]['id']
        command = "printf '\\nCOLD_DIRECTORY:%s\\n' \"$PWD\""
        subprocess.run([str(executable), 'send-text', '--pane', cold_pane, '--submit', '--', command], env=cold_env, capture_output=True, text=True, check=True, timeout=8)
        def cold_output():
            reply = subprocess.run([str(executable), 'get-text', '--pane', cold_pane], env=cold_env, capture_output=True, text=True, check=True, timeout=8)
            return json.loads(reply.stdout)['text']
        wait(lambda: directory_matches(cold_output(), 'COLD_DIRECTORY:'), 'Cold-launched window did not start in caller directory')
        # Exercise the documented mosh workflow with a local mock executable.
        # No remote hosts or credentials are touched by this test.
        tasks = ['echo task-one', "echo '$HOME'; echo '$(false)'", 'echo task-three']
        example = Path(__file__).resolve().parent / 'examples/launch-mosh-layout.py'
        recipe = subprocess.run([sys.executable, '-B', str(example), '--moth', str(executable), '--socket', str(endpoint), '--layout', 'Control Fixture', '--ready-text', 'control$ ', '--host', 'fixture-host', *[value for task in tasks for value in ('--task', task)]], capture_output=True, text=True, timeout=45)
        assert recipe.returncode == 0, recipe.stderr
        launched = [line.split(': ', 1)[0] for line in recipe.stdout.splitlines()]
        assert len(launched) == len(tasks)
        for pane, task in zip(launched, tasks):
            wait(lambda p=pane, t=task: ('MOCK_TASK:' + t) in output(p).replace('\n', ''), 'Mosh workflow lost or evaluated remote task arguments')
        print('Pane control: cross-process targeting, real PTYs, resize, equal panes, focus, layouts, environment, validation, concurrent clients and mosh workflows passed')
    finally:
        if not cold_pid and (root / 'cold/host.json').exists():
            cold_pid = json.loads((root / 'cold/host.json').read_text())['pid']
        if cold_pid:
            try:
                os.kill(cold_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            if cold_socket:
                Path(cold_socket).unlink(missing_ok=True)
        if pid:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        try:
            launch.wait(timeout=10)
        except subprocess.TimeoutExpired:
            launch.terminate()
        if not pid:
            for log in ('stdout.log', 'stderr.log'):
                if (root / log).exists():
                    print((root / log).read_text())
