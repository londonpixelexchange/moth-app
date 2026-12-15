#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Local distribution checks with disposable files and no signing credentials."""
import importlib.util
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

spec = importlib.util.spec_from_file_location('artifacts', Path(__file__).with_name('release-artifacts.py'))
artifacts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(artifacts)


class ReleaseArtifactTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.app = self.root/'Moth.app'
        self.exe = self.app/'Contents/MacOS/Moth'
        self.exe.parent.mkdir(parents=True)
        self.exe.write_bytes(b'fixture')
        self.exe.chmod(0o755)
        self.symbols = self.root/'Symbols'
        self.symbols.mkdir(mode=0o700)
        self.archive = self.root/'Moth.zip'
        self.local = str(Path('/', 'Users', 'example', 'source')).encode()

    def test_private_paths_in_resources_and_helpers(self):
        item = self.exe.with_name('Helper')
        for encoding in ('utf8', 'utf-16le', 'utf-16be'):
            for path in (self.local, b'/var/folders/fixture', b'/HOME/example',
                         artifacts.TEMP_ALIAS + b'example', b'/Volumes/build/source', b'/.tool/build',
                         b'/worktrees/fixture', bytes(Path(__file__).resolve())):
                with self.subTest(encoding=encoding):
                    item.write_bytes(path.decode().encode(encoding))
                    with self.assertRaisesRegex(ValueError, 'Local build path'):
                        artifacts.verify_app(self.app)

    def test_identity_without_a_build_path(self):
        with mock.patch.object(artifacts, 'IDENTITY', (b'testaccount@', b'@testhost', b'.testaccount.')):
            for sample in ('testaccount@device', 'other@testhost', 'dev.testaccount.product'):
                for encoding in ('utf8', 'utf-16le', 'utf-16be'):
                    self.exe.write_bytes(sample.swapcase().encode(encoding))
                    with self.assertRaisesRegex(ValueError, 'Local account or host'):
                        artifacts.verify_app(self.app)
            self.exe.write_bytes(b'user@example')
            artifacts.verify_app(self.app)

    def test_private_symbols_and_linked_staging(self):
        link = self.root/'Link'
        link.symlink_to(self.symbols)
        nested = self.app/'Symbols'
        nested.mkdir(mode=0o700)
        public = self.root/'Public'
        public.mkdir()
        public.chmod(0o755)
        for directory in (link, nested, public):
            with self.assertRaisesRegex(ValueError, 'symbol directory'):
                artifacts.prepare(self.app, directory)
        self.exe.parent.rename(self.root/'external')
        self.exe.parent.symlink_to(self.root/'external')
        with self.assertRaisesRegex(ValueError, 'linked host'):
            artifacts.prepare(self.app, self.symbols)

    def test_diagnostics_omit_paths(self):
        for args in ([self.root/'missing'], [self.app, '--prepare', self.symbols]):
            result = subprocess.run([sys.executable, '-B', artifacts.__file__, *args], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(bytes(self.root) in result.stderr + result.stdout)
            self.assertFalse(b'Traceback' in result.stderr)

    def test_external_link_and_debug_bundle(self):
        link = self.exe.with_name('Link')
        link.symlink_to('Moth')
        artifacts.verify_app(self.app)
        link.unlink()
        link.symlink_to('/Applications')
        with self.assertRaises(ValueError):
            artifacts.verify_app(self.app)
        link.unlink()
        (self.app/'Moth.app.dSYM').mkdir()
        with self.assertRaises(ValueError):
            artifacts.verify_app(self.app)

    def test_archive_matches_bundle(self):
        expected = artifacts.verify_app(self.app)
        name = self.exe.relative_to(self.root).as_posix()
        with zipfile.ZipFile(self.archive, 'w') as z:
            z.write(self.exe, name)
        artifacts.verify_zip(self.archive, self.app, expected)
        for bad in ('missing', 'different', 'extra', 'metadata'):
            with self.subTest(case=bad):
                with zipfile.ZipFile(self.archive, 'w') as z:
                    if bad == 'different':
                        z.writestr(name, b'other')
                    elif bad != 'missing':
                        z.write(self.exe, name)
                    if bad == 'extra':
                        z.writestr('Moth.app/file', b'extra')
                    if bad == 'metadata':
                        z.comment = self.local
                with self.assertRaises(ValueError):
                    artifacts.verify_zip(self.archive, self.app, expected)

    def test_volume_matches_bundle_and_checks_finder_metadata(self):
        expected = artifacts.verify_app(self.app)
        volume = self.root/'volume'
        shutil.copytree(self.app, volume/self.app.name)
        (volume/'Applications').symlink_to('/Applications')
        metadata = volume/'.DS_Store'
        alias = b'backgroundImageAlias\x00\x13\x00\x0d/Volumes/Moth\x00\xff\xff'
        metadata.write_bytes(alias)
        (volume/'.background.tiff').write_bytes(b'image')
        (volume/'.VolumeIcon.icns').write_bytes(b'icon')
        artifacts.verify_volume(volume, self.app, expected)
        for private in (self.local, b'/Volumes/other', b'/Volumes/Moth/build'):
            metadata.write_bytes(alias + private)
            with self.assertRaises(ValueError):
                artifacts.verify_volume(volume, self.app, expected)
        metadata.write_bytes(alias)
        extra = volume/'unexpected.txt'
        extra.write_text('extra')
        with self.assertRaises(ValueError):
            artifacts.verify_volume(volume, self.app, expected)
        extra.unlink()
        (volume/self.exe.relative_to(self.root)).write_bytes(b'changed')
        with self.assertRaises(ValueError):
            artifacts.verify_volume(volume, self.app, expected)

    def test_dmg_detaches_after_failed_validation(self):
        expected = artifacts.verify_app(self.app)
        with mock.patch.object(artifacts.subprocess, 'run') as run:
            with self.assertRaises(ValueError):
                artifacts.verify_dmg(self.root/'fixture.dmg', self.app, expected)
        commands = [call.args[0] for call in run.call_args_list]
        self.assertEqual([args[:2] for args in commands],
                         [['hdiutil', 'verify'], ['hdiutil', 'attach'], ['hdiutil', 'detach']])
        self.assertTrue({'-readonly', '-nobrowse', '-noautoopen'}.issubset(commands[1]))
        self.assertEqual(commands[1][-2], commands[2][-1])
        self.assertFalse(commands[2][-1].exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'requires Xcode')
    def test_real_debug_map_and_archive(self):
        source = self.root/'fixture.c'
        source.write_text('int main(void) { return 0; }\n')
        obj = self.root/'fixture.o'
        subprocess.run(['xcrun', 'clang', '-arch', 'arm64', '-g', '-c', source, '-o', obj], check=True)
        subprocess.run(['xcrun', 'clang', '-arch', 'arm64', obj, '-o', self.exe], check=True)
        self.assertTrue(bytes(obj) in self.exe.read_bytes())
        with self.assertRaisesRegex(ValueError, 'debug map'):
            artifacts.check_debug_map(self.exe)
        original = artifacts.uuid(self.exe)
        artifacts.prepare(self.app, self.symbols)
        self.assertFalse(bytes(obj) in self.exe.read_bytes())
        self.assertEqual(original, artifacts.uuid(self.exe))
        self.assertEqual(original, artifacts.uuid(self.symbols/'Moth.app.dSYM'))
        with self.assertRaises(ValueError):
            artifacts.prepare(self.app, self.symbols)
        self.exe.with_name('Link').symlink_to('Moth')
        subprocess.run(['ditto', '-c', '-k', '--keepParent', '--norsrc', '--noextattr',
                        self.app, self.archive], check=True)
        artifacts.verify_zip(self.archive, self.app, artifacts.verify_app(self.app))


if __name__ == '__main__':
    unittest.main()
