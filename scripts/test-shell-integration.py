#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later

"""Exercise the actual zsh startup wrappers without touching user configuration."""

from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
import unittest


SOURCE = Path(__file__).resolve().parents[1] / 'Moth/TerminalWorkspace.swift'


def wrappers():
    source = SOURCE.read_text().split('if name == "zsh" {', 1)[1].split('if name == "fish" {', 1)[0]
    extracted = {
        name: textwrap.dedent(content).strip() + '\n'
        for name, content in re.findall(r'try write\("(\.(?:zshenv|zprofile|zshrc))",#"""\n(.*?)\n\s*"""#\)', source, re.S)
    }
    assert set(extracted) == {'.zshenv', '.zprofile', '.zshrc'}, extracted.keys()
    return extracted


class ShellHistoryIntegrationTests(unittest.TestCase):
    def run_case(self, *, login, custom_dotdir=False, override=False, reentry=False, unset_dotdir=False):
        with tempfile.TemporaryDirectory(prefix='moth-shell-history-', dir='/private/tmp') as tmp:
            root = Path(tmp)
            home = root / 'home with spaces'
            home.mkdir()
            user = root / 'custom dotdir with spaces' if custom_dotdir else home
            user.mkdir(exist_ok=True)
            integration = root / 'integration with spaces'
            integration.mkdir()
            for name, content in wrappers().items():
                (integration / name).write_text(content)

            normal_history = user / '.zsh_history'
            custom_history = user / 'custom-history'
            normal_history.write_text(': 1700000000:0;echo moth-existing-history-marker\n')
            custom_history.write_text(': 1700000001:0;echo moth-custom-history-marker\n')
            # No real startup file is sourced: every user path is inside this fixture.
            (user / '.zshenv').write_text('typeset -g MOTH_TEST_ENV_LOADED=1\n' + ('unset ZDOTDIR\n' if unset_dotdir else ''))
            (user / '.zprofile').write_text('typeset -g MOTH_TEST_PROFILE_LOADED=1\n')
            user_rc = 'typeset -g MOTH_TEST_RC_HISTFILE=$HISTFILE\n'
            if override:
                user_rc += 'HISTFILE=$ZDOTDIR/custom-history\n'
            (user / '.zshrc').write_text(user_rc)

            env = {
                'HOME': str(home), 'ZDOTDIR': str(integration),
                'MOTH_USER_ZDOTDIR': str(user), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
                'TERM': 'xterm-256color', 'TERM_PROGRAM': 'Moth', 'LANG': 'C',
                'EXPECTED_HISTORY': str(custom_history if override else normal_history),
                'EXPECTED_DOTDIR': str(user), 'SHELL_SESSION_HISTORY': '0',
                'TEST_INTEGRATION': str(integration),
                'MOTH_TEST_MARKER': 'moth-custom-history-marker' if override else 'moth-existing-history-marker',
            }
            command = r'''
                [[ $ZDOTDIR == $EXPECTED_DOTDIR ]] || exit 20
                [[ $MOTH_TEST_ENV_LOADED == 1 ]] || exit 21
                [[ $MOTH_TEST_RC_HISTFILE == $EXPECTED_DOTDIR/.zsh_history ]] || exit 22
                [[ $HISTFILE == $EXPECTED_HISTORY ]] || exit 23
                [[ $(fc -ln 1) == *$MOTH_TEST_MARKER* ]] || exit 24
            '''
            if login:
                command += '\n[[ $MOTH_TEST_PROFILE_LOADED == 1 ]] || exit 25\n'
            if reentry:
                command += r'''
                    HISTFILE=$EXPECTED_DOTDIR/custom-history
                    MOTH_ORIGINAL_ZDOTDIR=$EXPECTED_DOTDIR
                    MOTH_INTEGRATION_DIR=$TEST_INTEGRATION
                    source "$TEST_INTEGRATION/.zshrc"
                    [[ $HISTFILE == $EXPECTED_DOTDIR/custom-history ]] || exit 26
                '''
            # Suppress exit-time history writes; even failures can only write fixture paths.
            command += '\nSAVEHIST=0\nprint -r -- MOTH_HISTORY_TEST_PASSED\n'
            args = ['/bin/zsh'] + (['-l'] if login else []) + ['-i']
            result = subprocess.run(args, input=command+'\nexit 0\n', env=env, cwd=root, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('MOTH_HISTORY_TEST_PASSED', result.stdout)
            self.assertFalse((integration / '.zsh_history').exists(), 'History escaped into wrapper directory')

    def test_interactive_history(self):
        self.run_case(login=False)

    def test_login_history(self):
        self.run_case(login=True)

    def test_custom_dotdir_interactive(self):
        self.run_case(login=False, custom_dotdir=True)

    def test_custom_dotdir_login(self):
        self.run_case(login=True, custom_dotdir=True)

    def test_user_rc_history_override(self):
        self.run_case(login=False, override=True)

    def test_user_rc_history_override_login(self):
        self.run_case(login=True, custom_dotdir=True, override=True)

    def test_explicit_history_survives_wrapper_reentry(self):
        self.run_case(login=False, reentry=True)

    def test_user_unsets_dotdir_interactive(self):
        self.run_case(login=False, unset_dotdir=True)

    def test_user_unsets_dotdir_login(self):
        self.run_case(login=True, unset_dotdir=True)


if __name__ == '__main__':
    unittest.main(verbosity=2)
