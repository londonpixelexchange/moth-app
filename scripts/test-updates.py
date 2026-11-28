#!/usr/bin/env python3
"""Update metadata/release preflight checks; no network, installation or Keychain access."""
import base64
import importlib.util
from pathlib import Path
import tempfile
import unittest
import xml.etree.ElementTree as ET

spec = importlib.util.spec_from_file_location('updates', Path(__file__).with_name('prepare-updates.py'))
updates = importlib.util.module_from_spec(spec)
spec.loader.exec_module(updates)


class UpdateMetadataTests(unittest.TestCase):
    def info(self):
        return {'SUFeedURL': updates.FEED, 'SUPublicEDKey': base64.b64encode(bytes(range(32))).decode(),
                'SUVerifyUpdateBeforeExtraction': True, 'SURequireSignedFeed': True,
                'SUAutomaticallyUpdate': False, 'SUEnableSystemProfiling': False,
                'CFBundleVersion': '73', 'CFBundleShortVersionString': '0.29.0'}

    def test_accepts_secure_opt_in_configuration(self):
        self.assertEqual(updates.validate_info(self.info()), self.info()['SUPublicEDKey'])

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


if __name__ == '__main__':
    unittest.main()
