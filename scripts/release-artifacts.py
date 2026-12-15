#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Check the staged Moth app and its distribution containers before submission."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import socket
import stat
import subprocess
import tempfile
import zipfile


class ArtifactError(ValueError):
    """A diagnostic safe to display in a release log."""


def require(ok, message):
    if not ok:
        raise ArtifactError(message)


def tool(*args):
    # The command line and even successful tool diagnostics can contain local paths.
    return subprocess.run(list(args), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True).stdout


def uuid(binary):
    output = tool('xcrun', 'dwarfdump', '--uuid', binary).decode()
    matches = re.findall(r'^UUID: ([0-9A-Fa-f-]{36}) \(arm64\)', output, re.MULTILINE)
    require(len(matches) == 1, 'Expected one arm64 UUID')
    return matches[0]


def prepare(app, symbols):
    # Preserve crash symbols outside the app before removing the linker's
    # source and object paths. A stripped executable can still have a UUID.
    exe = app/'Contents/MacOS/Moth'
    bundle = symbols/'Moth.app.dSYM'
    stripped = symbols/'Moth'
    require(app.is_dir() and not app.is_symlink() and exe.is_file()
            and exe.resolve() == app.resolve()/'Contents/MacOS/Moth', 'Missing or linked host executable')
    require(symbols.is_dir() and not symbols.is_symlink() and symbols.stat().st_uid == os.getuid()
            and symbols.stat().st_mode & 0o077 == 0, 'Use a private symbol directory')
    require(app.resolve() not in symbols.resolve().parents and app.resolve() != symbols.resolve(),
            'The symbol directory must be outside the app')
    require(not any(symbols.iterdir()), 'Use an empty symbol directory')
    original = uuid(exe)
    tool('xcrun', 'dsymutil', exe, '-o', bundle)
    stats = json.loads(tool('xcrun', 'dwarfdump', '--statistics', bundle))
    require(stats.get('#functions', 0) > 0 and uuid(bundle) == original, 'Empty or mismatched crash symbols')
    tool('xcrun', 'strip', '-S', '-x', '-o', stripped, exe)
    require(uuid(stripped) == original, 'Stripping changed the executable UUID')
    require(os.access(stripped, os.X_OK), 'Stripped host is not executable')
    check_bytes(stripped.read_bytes(), host=True)
    check_debug_map(stripped)
    os.replace(stripped, exe)


# Match absolute build roots, including build machines using a custom home.
# Never echo a detected path or the surrounding data to the release log.
TEMP_ROOT = b'/tmp/'
TEMP_ALIAS = b'/private' + TEMP_ROOT
MACH_O = {magic.to_bytes(4, order) for magic in (0xfeedface, 0xfeedfacf, 0xcafebabe, 0xcafebabf)
          for order in ('big', 'little')}
ROOTS = (b'/users/', b'/home/', b'/var/folders/', b'/var/root/', b'/volumes/', TEMP_ALIAS,
         b'/worktrees/', b'/deriveddata/', b'/signedderiveddata/', b'/sourcepackages/',
         os.fsencode(Path.home()).lower() + b'/', os.fsencode(Path(__file__).resolve().parents[1]).lower() + b'/')


def identity_markers():
    users = {Path.home().name, pwd.getpwuid(os.getuid()).pw_name}
    names = [os.fsencode(user).lower() for user in users if user]
    host = socket.gethostname().partition('.')[0].encode().lower()
    return tuple([b'.' + user + b'.' for user in names] +
                 [user + b'@' for user in names] + ([b'@' + host] if host else []))


IDENTITY = identity_markers()


def check_debug_map(binary):
    # Ask the linker tools about every architecture, even when all paths are relative.
    output = tool('xcrun', 'dsymutil', '--dump-debug-map', binary)
    require(re.search(rb'^triple:', output, re.M) and not re.search(rb'^objects:', output, re.M),
            'Executable contains a debug map or could not be inspected')


def check_bytes(data, *, host=False):
    # Also check ASCII path components in UTF-16 resources and metadata.
    # Two NUL-terminated runtime socket prefixes occur in the host.
    if host:
        for prefix in (b'moth-control-test-\0', b'moth-recovery-host-\0'):
            data = data.replace(TEMP_ALIAS + prefix, b'\0')
    normalized = data.replace(b'\0', b'').lower()
    private = (any(root in normalized for root in ROOTS)
               or re.search(rb'/\.[a-z][a-z0-9_-]{2,}/', normalized)
               or re.search(TEMP_ROOT + rb'[^/\0\n]+/', data, re.I))
    require(not private, 'Local build path in distribution artifact')
    require(not any(marker in normalized for marker in IDENTITY), 'Local account or host in distribution artifact')


def fingerprint(kind, data, mode, *, finder=False, host=False):
    # Finder's background alias contains a length-prefixed volume record.
    volume = b'\x00\x13\x00\x0d/Volumes/Moth\x00\xff\xff'
    check_bytes(data.replace(volume, b'', 1) if finder else data, host=host)
    return kind, hashlib.sha256(data).digest(), mode & 0o111 if kind == 'file' else 0


def inventory(root, *, installer=False):
    result = {}
    host = ('Moth.app/' if installer else '') + 'Contents/MacOS/Moth'
    def visit(folder):
        for item in folder.iterdir():
            name = item.relative_to(root).as_posix()
            check_bytes(os.fsencode(name))
            require(not item.name.lower().endswith('.dsym'), 'Unexpected debug bundle')
            mode = item.lstat().st_mode
            if stat.S_ISLNK(mode):
                result[name] = fingerprint('link', os.fsencode(os.readlink(item)), mode)
            elif stat.S_ISDIR(mode):
                visit(item)
            else:
                require(stat.S_ISREG(mode), 'Unexpected distribution file type')
                data = item.read_bytes()
                result[name] = fingerprint('file', data, mode, host=name == host,
                                           finder=installer and name == '.DS_Store')
                # Containers must match this app byte for byte, so inspect each Mach-O only once.
                if not installer and data[:4] in MACH_O:
                    check_debug_map(item)
    visit(root)
    return result


def verify_app(app):
    require(not app.is_symlink() and app.is_dir(), 'Missing staged app')
    expected = inventory(app)
    require(expected.get('Contents/MacOS/Moth', (None,))[0] == 'file'
            and os.access(app/'Contents/MacOS/Moth', os.X_OK), 'Missing host executable')
    for name, (kind, _, _) in expected.items():
        if kind == 'link':
            link = app/name
            require(not os.path.isabs(os.readlink(link)) and app.resolve() in link.resolve(strict=True).parents,
                    'App link points outside the bundle')
    return expected


def verify_zip(path, app, expected):
    remaining = dict(expected)
    # Include local headers and extra fields outside the central directory.
    check_bytes(path.read_bytes())
    seen = set()
    with zipfile.ZipFile(path) as archive:
        require(not archive.comment, 'Unexpected archive comment')
        for entry in archive.infolist():
            require(not entry.comment and entry.filename not in seen, 'Unexpected archive metadata')
            seen.add(entry.filename)
            prefix = app.name + '/'
            require(entry.orig_filename == entry.filename and entry.filename.startswith(prefix)
                    and '..' not in Path(entry.filename).parts, 'Unexpected archive path')
            if entry.is_dir():
                relative = entry.filename[len(prefix):]
                require(entry.file_size == 0 and not relative.startswith('/') and (app/relative).is_dir(),
                        'Unexpected archive directory')
                continue
            mode = entry.external_attr >> 16
            kind = 'link' if stat.S_ISLNK(mode) else 'file'
            actual = fingerprint(kind, archive.read(entry), mode,
                                 host=entry.filename == prefix + 'Contents/MacOS/Moth')
            require(remaining.pop(entry.filename[len(prefix):], None) == actual,
                    'Archive does not match the staged app')
    require(not remaining, 'Incomplete app archive')


def verify_volume(volume, app, expected):
    actual = inventory(volume, installer=True)
    prefix = app.name + '/'
    embedded = {key[len(prefix):]: value for key, value in actual.items() if key.startswith(prefix)}
    require(embedded == expected, 'Installer does not match the staged app')
    others = {key for key in actual if not key.startswith(prefix)}
    metadata = {'.DS_Store', '.background.tiff', '.VolumeIcon.icns'}
    require(others == metadata | {'Applications'} and all(actual[key][0] == 'file' for key in metadata),
            'Unexpected installer layout')
    require(actual['Applications'][0] == 'link' and os.readlink(volume/'Applications') == '/Applications',
            'Invalid Applications link')
    require(b'backgroundImageAlias' in (volume/'.DS_Store').read_bytes(), 'Missing installer background')


def verify_dmg(path, app, expected):
    tool('hdiutil', 'verify', path)
    # Do not recursively clean a directory that could still be mounted.
    mount = Path(tempfile.mkdtemp(prefix='moth-verify-'))
    try:
        tool('hdiutil', 'attach', '-readonly', '-noautoopen', '-nobrowse', '-mountpoint', mount, path)
        try:
            verify_volume(mount, app, expected)
            tool('codesign', '--verify', '--deep', '--strict', mount/app.name)
        finally:
            tool('hdiutil', 'detach', mount)
    finally:
        if mount.exists() and not mount.is_mount():
            mount.rmdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    options = parser.add_mutually_exclusive_group()
    options.add_argument('--prepare', type=Path, metavar='SYMBOL_DIRECTORY')
    options.add_argument('--zip', type=Path)
    options.add_argument('--volume', type=Path)
    options.add_argument('--dmg', type=Path)
    args = parser.parse_args()
    if args.prepare:
        prepare(args.app, args.prepare)
    expected = verify_app(args.app)
    if args.zip:
        verify_zip(args.zip, args.app, expected)
    if args.volume:
        verify_volume(args.volume, args.app, expected)
    if args.dmg:
        verify_dmg(args.dmg, args.app, expected)


if __name__ == '__main__':
    try:
        main()
    except ArtifactError as error:
        raise SystemExit(str(error)) from None
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile):
        raise SystemExit('Could not inspect the release artifact') from None
