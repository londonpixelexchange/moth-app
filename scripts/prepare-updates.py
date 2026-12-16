#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Configure public update signing, and prepare/verify signed Sparkle appcasts."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
ACCOUNT = 'dev.getmoth.Moth'
FEED = 'https://getmoth.dev/updates/appcast.xml'
DOWNLOADS = 'https://getmoth.dev/downloads/macos/'
NS = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def public_key(value):
    require(isinstance(value, str), 'Missing public update key')
    try:
        decoded = base64.b64decode(value, validate=True)
    except ValueError as error:
        raise ValueError('Invalid public update key') from error
    require(len(decoded) == 32 and any(decoded), 'Public update key must contain a nonzero 32-byte Ed25519 key')
    return value


def validate_info(info):
    require(info.get('SUFeedURL') == FEED, 'Update feed must use the first-party HTTPS endpoint')
    require(info.get('SUVerifyUpdateBeforeExtraction') is True, 'Update archives must be verified before extraction')
    require(info.get('SURequireSignedFeed') is True, 'The update feed must be signed')
    require(info.get('SUAllowsPackageUpdates') is False, 'Package updates must be disabled')
    require(info.get('SUAutomaticallyUpdate') is False, 'Automatic installation must be opt-in')
    require(info.get('SUEnableSystemProfiling') is False, 'Update system profiling must remain opt-in')
    return public_key(info.get('SUPublicEDKey'))


def tools():
    candidates = [ROOT/'Build'/name/'SourcePackages/artifacts/sparkle/Sparkle/bin'
                  for name in ('SignedDerivedData', 'DerivedData')]
    candidates.insert(0, ROOT/'Build/SourcePackages/artifacts/sparkle/Sparkle/bin')
    for folder in candidates:
        if all((folder/name).is_file() for name in ('generate_keys', 'generate_appcast', 'sign_update')):
            return folder
    raise ValueError('Resolve the pinned Sparkle package by building Moth first')


def run(*arguments, capture=False):
    return subprocess.run(list(map(str, arguments)), check=True, text=True,
                          stdout=subprocess.PIPE if capture else None).stdout


def local_public_key(folder):
    return public_key(run(folder/'generate_keys', '--account', ACCOUNT, '-p', capture=True).strip())


def setup(create):
    folder = tools()
    if create:
        # The official tool preserves an existing key. No private key is ever
        # exported to this repository, environment variables, or tool output.
        run(folder/'generate_keys', '--account', ACCOUNT, capture=True)
    key = local_public_key(folder)
    source = ROOT/'Moth/Info.plist'
    info = plistlib.loads(source.read_bytes())
    require(not info.get('SUPublicEDKey') or info['SUPublicEDKey'] == key,
            'The configured public key differs from this Keychain account; do not replace a release key implicitly')
    info['SUPublicEDKey'] = key
    validate_info(info)
    source.write_bytes(plistlib.dumps(info, sort_keys=False))
    print('Configured public update key: '+key)
    print('Private key remains in the macOS Keychain under account '+ACCOUNT)


def verify_signature(key, *arguments):
    environment = dict(os.environ)
    environment.setdefault('DEVELOPER_DIR', '/Applications/Xcode.app/Contents/Developer')
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], env=environment, text=True).strip()
    cache = ROOT/'Build/UpdateTools/ModuleCache'
    cache.mkdir(parents=True, exist_ok=True)
    subprocess.run(['xcrun', '--sdk', 'macosx', 'swift', '-sdk', sdk, '-module-cache-path', str(cache),
                    str(ROOT/'scripts/verify-update-signatures.swift'), '--public-key', key, *map(str, arguments)],
                   env=environment, check=True)


def validate_item(feed, archive, info):
    document = ET.fromstring(feed.read_bytes())
    items = document.findall('channel/item')
    require(document.tag == 'rss' and len(document.findall('channel')) == 1
            and len(items) == len(document.findall('.//{*}item')) == 1
            and len(items[0].findall('enclosure')) == len(document.findall('.//{*}enclosure')) == 1,
            'Appcast must contain exactly one update and one installer')
    item = items[0]
    require(item.findtext(NS+'version') == str(info['CFBundleVersion']), 'Appcast build differs from the app')
    require(item.findtext(NS+'shortVersionString') == info['CFBundleShortVersionString'], 'Appcast version differs from the app')
    enclosure = item.find('enclosure')
    require(enclosure is not None and enclosure.get('url') == DOWNLOADS+archive.name, 'Unexpected update archive URL')
    require(archive.suffix.lower() not in ('.pkg', '.mpkg') and
            enclosure.get(NS+'installationType', 'application') == 'application',
            'Only application updates are supported')
    require(enclosure.get('length') == str(archive.stat().st_size), 'Update archive length differs')
    signature = enclosure.get(NS+'edSignature')
    require(signature and len(base64.b64decode(signature, validate=True)) == 64, 'Update archive signature is missing or invalid')
    return signature


def appcast(app, archive, output):
    # Sparkle discovers every installer in the input directory. Give it only
    # the verified copy of this release, even if the output retains old files.
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as folder:
        stage = Path(folder)
        target = stage/archive.name
        shutil.copyfile(archive, target)
        verify_installer(app, target)
        generate_feed(app, target, stage)
        require(target.read_bytes() == archive.read_bytes(), 'Installer changed during feed generation')
        for artifact in (target, target.with_suffix('.md'), stage/'appcast.xml', stage/'manifest.json'):
            artifact.replace(output/artifact.name)
    print('Prepared signed update feed')


def verify_installer(app, archive):
    run(sys.executable, '-B', ROOT/'scripts/release-artifacts.py', app, '--dmg', archive)


def generate_feed(app, target, output):
    info = plistlib.loads((app/'Contents/Info.plist').read_bytes())
    key = validate_info(info)
    identity = json.loads((app/'Contents/Resources/BuildIdentity.json').read_text())
    require(identity.get('dirty') is False, 'Only clean release builds can become update archives')
    require(info['CFBundleIdentifier'] == 'dev.getmoth.Moth', 'Unexpected app bundle identifier')
    folder = tools()
    require(local_public_key(folder) == key, 'Local signing key differs from the released public key')
    run('codesign', '--verify', '--deep', '--strict', app)
    notes = json.loads((app/'Contents/Resources/ReleaseNotes.json').read_text())
    note = next((n for n in notes if n.get('version') == info['CFBundleShortVersionString'] and n.get('status') == 'released' and n.get('build') == int(info['CFBundleVersion'])), None)
    require(note is not None, 'Released update notes are required')
    body = '\n\n'.join('## '+section['title']+'\n\n'+'\n'.join('- '+item for item in section['items']) for section in note['sections'])
    target.with_suffix('.md').write_text(body+'\n')
    feed = output/'appcast.xml'
    run(folder/'generate_appcast', '--account', ACCOUNT, '--download-url-prefix', DOWNLOADS,
        '--embed-release-notes', '--disable-signing-warning', '--maximum-deltas', '0', '-o', feed, output)
    signature = validate_item(feed, target, info)
    verify_signature(key, '--feed', feed)
    verify_signature(key, '--archive', target, '--signature', signature, '--length', target.stat().st_size)
    manifest = {'version': info['CFBundleShortVersionString'], 'build': str(info['CFBundleVersion']),
                'commit': identity['commit'], 'publicKey': key, 'feedURL': FEED, 'archive': target.name,
                'archiveSHA256': hashlib.sha256(target.read_bytes()).hexdigest(),
                'appcastSHA256': hashlib.sha256(feed.read_bytes()).hexdigest()}
    (output/'manifest.json').write_text(json.dumps(manifest, indent=2)+'\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    configure = commands.add_parser('setup')
    configure.add_argument('--create', action='store_true', help='Create a dedicated Keychain key if one does not already exist')
    validate = commands.add_parser('validate')
    validate.add_argument('--app', type=Path)
    generate = commands.add_parser('appcast')
    generate.add_argument('--app', type=Path, required=True)
    generate.add_argument('--archive', type=Path, required=True)
    generate.add_argument('--output', type=Path, required=True)
    verify = commands.add_parser('verify')
    verify.add_argument('--feed', type=Path, required=True)
    verify.add_argument('--public-key', required=True)
    verify.add_argument('--app', type=Path)
    verify.add_argument('--archive', type=Path)
    args = parser.parse_args()
    if args.command == 'setup':
        setup(args.create)
    elif args.command == 'validate':
        path = args.app/'Contents/Info.plist' if args.app else ROOT/'Moth/Info.plist'
        validate_info(plistlib.loads(path.read_bytes()))
        print('Update configuration verified')
    elif args.command == 'verify':
        key = public_key(args.public_key)
        verify_signature(key, '--feed', args.feed)
        require(bool(args.app) == bool(args.archive), '--app and --archive must be supplied together')
        if args.app:
            info = plistlib.loads((args.app/'Contents/Info.plist').read_bytes())
            require(validate_info(info) == key, 'App and feed public keys differ')
            signature = validate_item(args.feed, args.archive, info)
            verify_signature(key, '--archive', args.archive, '--signature', signature, '--length', args.archive.stat().st_size)
            verify_installer(args.app, args.archive)
    else:
        appcast(args.app.resolve(), args.archive.resolve(), args.output.resolve())


if __name__ == '__main__':
    try:
        main()
    except (ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
