#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.
"""Restore a Moth layout and run one remote task per pane using mosh."""
import argparse
import json
import math
import os
import shlex
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--moth', default=os.environ.get('MOTH_CLI', '/Applications/Moth.app/Contents/MacOS/Moth'))
    parser.add_argument('--socket', default=os.environ.get('MOTH_SOCKET'))
    parser.add_argument('--layout', required=True, help='Saved Moth layout name')
    parser.add_argument('--host', required=True, help='Mosh host or SSH host alias')
    parser.add_argument('--task', action='append', required=True, help='Remote shell command; repeat once per pane, in tab/layout order')
    parser.add_argument('--ready-text', help='Wait for this local prompt text instead of shell integration')
    parser.add_argument('--timeout', type=float, default=30, help='Seconds to wait for local shells (default: 30)')
    args = parser.parse_args()
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be a positive, finite number")

    def moth(*command):
        boundary = command.index('--') if '--' in command else len(command)
        invocation = [args.moth, *command[:boundary], *(['--socket', args.socket] if args.socket else []), *command[boundary:]]
        result = subprocess.run(invocation, check=True, capture_output=True, text=True, timeout=10)
        return json.loads(result.stdout)

    layouts = moth('list-layouts')['layouts']
    layout = next((item for item in layouts if item['name'] == args.layout), None)
    if layout is None:
        parser.error(f'No saved layout named {args.layout!r}')
    if layout['panes'] != len(args.task):
        parser.error(f'Layout has {layout["panes"]} panes; provide exactly that many --task arguments')
    panes = moth('restore-layout', '--name', args.layout)['panes']
    ids = [pane['id'] for pane in panes]
    deadline = time.monotonic() + args.timeout
    while True:
        current = {pane['id']: pane for pane in moth('list-panes')['panes']}
        if not all(pane in current for pane in ids):
            raise RuntimeError('A restored pane closed before its task could start')
        ready = all(current[pane]['available'] and (args.ready_text in moth('get-text', '--pane', pane)['text'] if args.ready_text else current[pane]['atPrompt']) for pane in ids)
        if ready:
            break
        if time.monotonic() >= deadline:
            raise TimeoutError('Local shells did not reach their prompts. Enable shell integration, or provide --ready-text for your prompt.')
        time.sleep(.1)
    # Pass each task to mosh as the remote startup command. Authentication happens
    # before it runs; no guessed sleeps or typing into a possible password prompt.
    for pane, task in zip(ids, args.task):
        command = shlex.join(['mosh', args.host, '--', 'sh', '-lc', task])
        moth('send-text', '--pane', pane, '--submit', '--', command)
        print(f'{pane}: {task}')


if __name__ == '__main__':
    main()
