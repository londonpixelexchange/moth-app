#!/usr/bin/env python3
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Check native control-socket creation using disposable filesystem fixtures."""
import concurrent.futures
import ctypes
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='moth-socket-', dir='/private/tmp') as tmp:
    root = Path(tmp)
    library = root / 'session.dylib'
    subprocess.run(['xcrun', 'clang', '-dynamiclib', '-Wall', '-Wextra', '-Werror',
                    str(ROOT / 'Moth/Native/MothSession.c'), '-lcompression', '-o', str(library)], check=True)
    native = ctypes.CDLL(str(library), use_errno=True)
    native.moth_control_listen.argtypes = [ctypes.c_char_p]
    native.moth_control_listen.restype = ctypes.c_int
    folder = root / 'private'
    folder.mkdir(mode=0o700)
    endpoint = folder / 'control.sock'

    def listen(path=endpoint):
        return native.moth_control_listen(os.fsencode(path))

    previous = os.umask(0o022)
    try:
        fd = listen()
        assert fd >= 0
        assert endpoint.stat().st_mode & 0o777 == 0o600
        restored = os.umask(0o022)
        assert restored == 0o022
        inode = endpoint.stat().st_ino
        assert listen() == -1
        assert endpoint.stat().st_ino == inode
        os.close(fd)
        fd = listen()  # Recover the stale entry left by a crashed listener.
        assert fd >= 0
        os.close(fd)
        endpoint.unlink()

        target = folder / 'keep.txt'
        target.write_text('keep')
        endpoint.symlink_to(target)
        assert listen() == -1 and endpoint.is_symlink()
        assert target.read_text() == 'keep'
        endpoint.unlink()
        endpoint.write_text('keep')
        assert listen() == -1 and endpoint.read_text() == 'keep'
        endpoint.unlink()

        alias = root / 'alias'
        alias.symlink_to(folder, target_is_directory=True)
        assert listen(alias / 'control.sock') == -1
        folder.chmod(0o755)
        assert listen() == -1
        folder.chmod(0o700)

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as workers:
            descriptors = list(workers.map(lambda _: listen(), range(8)))
        winners = [value for value in descriptors if value >= 0]
        assert len(winners) == 1
        os.close(winners[0])
    finally:
        os.umask(previous)
print('Control sockets: private creation, stale recovery, concurrent startup and file preservation passed.')
