#!/usr/bin/env python3
"""Check the source and built catalogues and exercise each language in isolation."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TOKENS = re.compile(r'\{\d+\}|%%|%(?:\d+\$)?[-+#0\x27]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfFeEgGcCsSpaA]')


def catalogue(path):
    return plistlib.loads(subprocess.check_output(['plutil', '-convert', 'xml1', '-o', '-', path]))


def verify(source, candidate):
    if candidate.keys() != source.keys():
        raise ValueError(f'Missing or extra keys: {candidate.keys() ^ source.keys()}')
    for key, text in candidate.items():
        original = source[key]
        if not text.strip() or '⁇' in text or '\ufffd' in text:
            raise ValueError(f'Empty or damaged translation for {key!r}')
        tokens = TOKENS.findall(original)
        actual = TOKENS.findall(text)
        if (Counter(tokens) != Counter(actual) or
                [t for t in tokens if t.startswith('%')] != [t for t in actual if t.startswith('%')]):
            raise ValueError(f'Invalid placeholders for {key!r}')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--app', type=Path, default=ROOT/'Build/Moth.app')
    parser.add_argument('--gui', action='store_true')
    parser.add_argument('--capture', type=Path)
    parser.add_argument('locales', nargs='*')
    args = parser.parse_args()
    source = ROOT/'Moth/Resources'
    built = args.app.resolve()/'Contents/Resources'
    files = {p.parent.stem: p for p in source.glob('*.lproj/Localizable.strings')}
    products = {p.parent.stem for p in built.glob('*.lproj/Localizable.strings')}
    if products != files.keys():
        raise SystemExit(f'Built languages differ from source: {sorted(products ^ files.keys())}')
    reference = catalogue(files['en-GB'])
    failed = []
    cases = [(lang, lang) for lang in args.locales or sorted(files)]
    if (args.gui or args.capture) and (not args.locales or 'es-419' in args.locales):
        cases.append(('es-US', 'es-419'))
    for requested, lang in cases:
        try:
            table = catalogue(files[lang])
            verify(reference, table)
            product = built/files[lang].relative_to(source)
            if catalogue(product) != table:
                raise ValueError('Stale product')
            if args.gui or args.capture:
                with tempfile.TemporaryDirectory() as temp:
                    directory = Path(temp)
                    cmd = [ROOT/'test-app.sh', '--settings-search-only', '--check-language', lang,
                           '-AppleLanguages', f'("{requested}")']
                    if args.capture:
                        directory = args.capture.resolve()/requested
                        directory.mkdir(parents=True, exist_ok=False)
                        cmd.append('--capture-layout')
                    result = directory/'TestResults.json'
                    env = dict(os.environ, MOTH_TEST_APP=str(args.app.resolve()), MOTH_TEST_RESULT=str(result))
                    subprocess.run(cmd, env=env, check=True, cwd=ROOT)
                    checks = json.loads(result.read_text())
                    if not checks.get('preferredLanguage'):
                        raise ValueError('Language did not activate')
                    failures = [key for key, value in checks.items() if value is not True]
                    if failures:
                        raise ValueError(f'Failed checks: {failures}')
            print(requested, len(table), 'entries checked', flush=True)
        except (OSError, ValueError, subprocess.CalledProcessError) as exc:
            print(requested, exc, flush=True)
            failed.append(requested)
    if failed:
        raise SystemExit('Failed languages: '+', '.join(failed))


if __name__ == '__main__':
    main()
