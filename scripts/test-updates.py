#!/usr/bin/env python3
"""Update metadata/release preflight checks; no network, installation or Keychain access."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

spec = importlib.util.spec_from_file_location('updates', Path(__file__).with_name('prepare-updates.py'))
updates = importlib.util.module_from_spec(spec)
spec.loader.exec_module(updates)


class UpdateMetadataTests(unittest.TestCase):
    def info(self):
        return {'SUFeedURL': updates.FEED, 'SUPublicEDKey': base64.b64encode(bytes(range(32))).decode(),
                'SUVerifyUpdateBeforeExtraction': True, 'SURequireSignedFeed': True,
                'SUAllowsPackageUpdates': False,
                'SUAutomaticallyUpdate': False, 'SUEnableSystemProfiling': False,
                'CFBundleVersion': '73', 'CFBundleShortVersionString': '0.29.0'}

    def test_accepts_secure_opt_in_configuration(self):
        self.assertEqual(updates.validate_info(self.info()), self.info()['SUPublicEDKey'])

    def test_package_updates_must_be_explicitly_disabled(self):
        for value in (None, True, 'false'):
            with self.subTest(value=value):
                info = self.info()
                if value is None:
                    del info['SUAllowsPackageUpdates']
                else:
                    info['SUAllowsPackageUpdates'] = value
                with self.assertRaises(ValueError):
                    updates.validate_info(info)

    def test_rejects_unsigned_or_automatic_by_default_configuration(self):
        for key, value in [('SUVerifyUpdateBeforeExtraction', False), ('SURequireSignedFeed', False),
                           ('SUAutomaticallyUpdate', True), ('SUEnableSystemProfiling', True)]:
            with self.subTest(key=key):
                info = self.info(); info[key] = value
                with self.assertRaises(ValueError):
                    updates.validate_info(info)

    def test_rejects_missing_or_placeholder_keys(self):
        for value in [None, '', 'not base64', base64.b64encode(bytes(32)).decode(), base64.b64encode(bytes(31)).decode()]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                updates.public_key(value)

    def test_rejects_other_or_insecure_feeds(self):
        for url in ['http://getmoth.dev/updates/appcast.xml', 'https://example.com/appcast.xml', updates.FEED+'?token=secret']:
            info = self.info(); info['SUFeedURL'] = url
            with self.subTest(url=url), self.assertRaises(ValueError):
                updates.validate_info(info)

    def fixture(self, folder):
        archive = folder/'Moth-fixture.dmg'; archive.write_bytes(b'fixture archive')
        root = ET.Element('rss'); channel = ET.SubElement(root, 'channel'); item = ET.SubElement(channel, 'item')
        ET.SubElement(item, updates.NS+'version').text = '73'
        ET.SubElement(item, updates.NS+'shortVersionString').text = '0.29.0'
        enclosure = ET.SubElement(item, 'enclosure', {'url': updates.DOWNLOADS+archive.name,
            'length': str(archive.stat().st_size), updates.NS+'edSignature': base64.b64encode(bytes(64)).decode()})
        return archive, root, channel, item, enclosure

    def test_accepts_matching_item_metadata(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp); archive, root, _, _, _ = self.fixture(folder)
            feed = folder/'appcast.xml'; feed.write_bytes(ET.tostring(root))
            # Cryptography is independently tested by verify-update-signatures.swift.
            self.assertEqual(updates.validate_item(feed, archive, self.info()), base64.b64encode(bytes(64)).decode())

    def test_rejects_package_installers(self):
        for suffix, kind in [('.pkg', None), ('.mpkg', None), ('.dmg', 'package'),
                             ('.dmg', 'interactive-package')]:
            with self.subTest(suffix=suffix, kind=kind), tempfile.TemporaryDirectory() as temp:
                folder = Path(temp)
                archive, root, _, _, enclosure = self.fixture(folder)
                if kind:
                    enclosure.set(updates.NS+'installationType', kind)
                else:
                    archive = archive.rename(archive.with_suffix(suffix))
                    enclosure.set('url', updates.DOWNLOADS+archive.name)
                feed = folder/'appcast.xml'
                feed.write_bytes(ET.tostring(root))
                with self.assertRaisesRegex(ValueError, 'Only application updates'):
                    updates.validate_item(feed, archive, self.info())

    def test_rejects_wrong_archive_version_length_or_signature(self):
        mutations = [('url', 'https://elsewhere.example/malware.dmg'), ('length', '999'),
                     (updates.NS+'edSignature', ''), (updates.NS+'edSignature', base64.b64encode(bytes(12)).decode())]
        for key, value in mutations:
            with self.subTest(key=key), tempfile.TemporaryDirectory() as temp:
                folder = Path(temp); archive, root, _, _, enclosure = self.fixture(folder)
                enclosure.set(key, value); feed = folder/'appcast.xml'; feed.write_bytes(ET.tostring(root))
                with self.assertRaises(ValueError):
                    updates.validate_item(feed, archive, self.info())

    def test_rejects_missing_or_duplicate_build(self):
        for duplicate in [False, True]:
            with self.subTest(duplicate=duplicate), tempfile.TemporaryDirectory() as temp:
                folder = Path(temp); archive, root, channel, item, _ = self.fixture(folder)
                if duplicate:
                    channel.append(ET.fromstring(ET.tostring(item)))
                else:
                    item.find(updates.NS+'version').text = '72'
                feed = folder/'appcast.xml'; feed.write_bytes(ET.tostring(root))
                with self.assertRaises(ValueError):
                    updates.validate_item(feed, archive, self.info())

    def test_rejects_additional_updates_and_installers_anywhere_in_feed(self):
        for extra in ('old build', 'nested item', 'second channel', 'second enclosure',
                      'nested enclosure', 'namespaced enclosure'):
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as temp:
                folder = Path(temp)
                archive, root, channel, item, enclosure = self.fixture(folder)
                if extra == 'old build':
                    old = ET.fromstring(ET.tostring(item))
                    old.find(updates.NS+'version').text = '72'
                    channel.append(old)
                elif extra == 'nested item':
                    ET.SubElement(ET.SubElement(item, 'description'), updates.NS+'item')
                elif extra == 'second channel':
                    ET.SubElement(root, 'channel')
                else:
                    parent = item if extra == 'second enclosure' else ET.SubElement(item, updates.NS+'deltas')
                    name = updates.NS+'enclosure' if extra == 'namespaced enclosure' else 'enclosure'
                    ET.SubElement(parent, name, dict(enclosure.attrib, url=updates.DOWNLOADS+'old.dmg'))
                feed = folder/'appcast.xml'
                feed.write_bytes(ET.tostring(root))
                with self.assertRaises(ValueError):
                    updates.validate_item(feed, archive, self.info())

    def generation_fixture(self, folder):
        archive, root, _, _, _ = self.fixture(folder)
        app = folder/'Moth.app'
        resources = app/'Contents/Resources'
        resources.mkdir(parents=True)
        info = dict(self.info(), CFBundleIdentifier='dev.getmoth.Moth')
        (app/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        (resources/'BuildIdentity.json').write_text(json.dumps({'dirty': False, 'commit': 'a'*40}))
        notes = [{'version': '0.29.0', 'build': 73, 'status': 'released',
                  'sections': [{'title': 'Changes', 'items': ['Current release']}]}]
        (resources/'ReleaseNotes.json').write_text(json.dumps(notes))
        output = folder/'updates'
        output.mkdir()
        for name in ('old.dmg', 'old.md', archive.name, archive.stem+'.md', 'appcast.xml', 'manifest.json'):
            (output/name).write_bytes(b'previous '+name.encode())
        return app, archive, output, root

    def test_generates_only_from_verified_copy_and_preserves_previous_files_on_failure(self):
        for failure in (None, 'installer', 'generator', 'stale feed', 'signature', 'changed installer'):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as temp:
                folder = Path(temp)
                app, archive, output, root = self.generation_fixture(folder)
                snapshot = lambda: {p.name: p.read_bytes() for p in output.iterdir()}
                previous = snapshot()
                verified = []

                def run(command, *args):
                    if command == sys.executable:
                        self.assertEqual(args[:-1], ('-B', updates.ROOT/'scripts/release-artifacts.py', app, '--dmg'))
                        target = args[-1]
                        self.assertNotIn(target.parent, (output, folder))
                        self.assertEqual(list(target.parent.iterdir()), [target])
                        self.assertEqual(target.read_bytes(), archive.read_bytes())
                        if failure == 'installer':
                            raise ValueError('invalid installer')
                        verified.append(target)
                    elif command == 'codesign':
                        self.assertEqual(args[-1], app)
                    else:
                        self.assertEqual(command, folder/'generate_appcast')
                        feed, stage = args[-2:]
                        self.assertEqual(verified, [stage/archive.name])
                        self.assertEqual(set(stage.iterdir()), {verified[0], verified[0].with_suffix('.md')})
                        if failure == 'stale feed':
                            ET.SubElement(root.find('channel'), 'item')
                        feed.write_bytes(ET.tostring(root))
                        if failure == 'generator':
                            raise ValueError('generation failed')
                        if failure == 'changed installer':
                            verified[0].write_bytes(b'changed archive')

                with patch.object(updates, 'run', side_effect=run) as commands, \
                     patch.object(updates, 'tools', return_value=folder), \
                     patch.object(updates, 'local_public_key', return_value=self.info()['SUPublicEDKey']), \
                     patch.object(updates, 'verify_signature') as signatures:
                    if failure == 'signature':
                        signatures.side_effect = [None, ValueError('invalid signature')]
                    if failure:
                        with self.assertRaises(ValueError):
                            updates.appcast(app, archive, output)
                        self.assertEqual(snapshot(), previous)
                        if failure == 'installer':
                            self.assertEqual(commands.call_count, 1)
                            signatures.assert_not_called()
                    else:
                        updates.appcast(app, archive, output)
                        self.assertEqual(signatures.call_count, 2)
                        self.assertEqual(set(snapshot()), set(previous))
                        for name in ('old.dmg', 'old.md'):
                            self.assertEqual((output/name).read_bytes(), previous[name])
                        self.assertEqual((output/archive.name).read_bytes(), archive.read_bytes())
                        self.assertIn('Current release', (output/archive.with_suffix('.md').name).read_text())
                        feed = (output/'appcast.xml').read_bytes()
                        self.assertEqual(feed, ET.tostring(root))
                        manifest = json.loads((output/'manifest.json').read_text())
                        self.assertEqual(manifest['appcastSHA256'], hashlib.sha256(feed).hexdigest())
                        self.assertEqual(manifest['archiveSHA256'], hashlib.sha256(archive.read_bytes()).hexdigest())
                self.assertEqual(archive.read_bytes(), b'fixture archive')
                self.assertEqual(set(folder.iterdir()), {app, archive, output})

    def test_verify_command_propagates_installer_failure_after_signature_checks(self):
        with tempfile.TemporaryDirectory() as temp:
            app, archive, output, root = self.generation_fixture(Path(temp))
            feed = output/'appcast.xml'
            feed.write_bytes(ET.tostring(root))
            argv = ['prepare-updates.py', 'verify', '--feed', str(feed), '--app', str(app),
                    '--archive', str(archive), '--public-key', self.info()['SUPublicEDKey']]
            with patch.object(sys, 'argv', argv), patch.object(updates, 'verify_signature') as signatures, \
                 patch.object(updates, 'run', side_effect=ValueError('invalid installer')) as command:
                with self.assertRaisesRegex(ValueError, 'invalid installer'):
                    updates.main()
                self.assertEqual(signatures.call_count, 2)
                command.assert_called_once_with(sys.executable, '-B', updates.ROOT/'scripts/release-artifacts.py',
                                                app, '--dmg', archive)


if __name__ == '__main__':
    unittest.main()
